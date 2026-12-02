import 'dart:convert';

import 'package:blood_pressure_app/core/database/backup_reader.dart'
    show BackupQuery, readBackupTable;
import 'package:blood_pressure_app/core/database/health_write.dart';
import 'package:blood_pressure_app/core/repository/medication_occurrence_storage.dart';
import 'package:blood_pressure_app/core/repository/medication_snapshots.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_repository.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:powersync/powersync.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqlite_async/sqlite_async.dart';
import 'package:uuid/uuid.dart';

/// Restores the medication graph in one transaction. Foreign identities are
/// remapped when an equivalent catalog entry already exists at the destination.
/// Re-importing the same backup retains the same schedule/occurrence identities.
Future<int> importMedicationBackup(
  Database source,
  PowerSyncDatabase target,
) async => (await importMedicationBackupQuery(source.rawQuery, target)).count;

Future<({int count, Map<String, String> medicineIds})>
importMedicationBackupQuery(
  BackupQuery query,
  SqliteWriteContext target,
) async {
  final medicines = await readBackupTable(query, 'medicines');
  final schedules = await readBackupTable(query, 'medication_schedules');
  final occurrences = await readBackupTable(query, 'dose_occurrences');
  final intakes = await readBackupTable(query, 'intakes');
  final blacklist = await readBackupTable(query, 'ble_blacklist');
  return writeHealthTransaction(target, (tx) async {
    if (occurrences.isNotEmpty) await repairMedicationDoseIds(tx);
    final medicineIds = <String, String>{};
    final medicineRows = <String, Map<String, Object?>>{};
    for (final row in medicines) {
      final sourceId = row['id'] as String;
      final medicine = medicineFromStorageRow(
        {...row, 'med_id': sourceId},
        unitKey: 'dose_unit',
        validateBackup: true,
      );
      final existing =
          await medicineIdFor(tx, medicine, includeRemoved: true) ??
          await medicineIdFor(
            tx,
            medicine,
            includeRemoved: true,
            matchIdentity: false,
          );
      final values = {
        for (final key in [
          'designation',
          'color',
          'default_dose_mg',
          'dose_unit',
          'removed',
        ])
          key: row[key],
        'removed': row['removed'] == 1 ? 1 : 0,
      };
      final id = existing ?? sourceId;
      if (existing != null) {
        // A stable ID or equivalent foreign medicine keeps its local details.
        // Active backups can revive it, but removed backups cannot hide it.
        if (values['removed'] == 0) {
          await tx.execute('UPDATE medicines SET removed = 0 WHERE id = ?', [
            id,
          ]);
        }
      } else {
        await freezeMedicationHistory(tx, medicineId: id);
        await _upsertRow(tx, 'medicines', id, values);
      }
      medicineIds[sourceId] = id;
      medicineRows[sourceId] = row;
    }
    final scheduleIds = <String, String>{};
    final scheduleRows = <String, Map<String, Object?>>{};
    for (final row in schedules) {
      final medId = medicineIds[row['med_id']];
      if (medId == null) throw StateError('Backup reminder has no medicine');
      final medicine = medicineRows[row['med_id']]!;
      medicationScheduleFromStorageRow({
        ...row,
        'designation': medicine['designation'],
        'color': medicine['color'],
        'default_dose_mg': medicine['default_dose_mg'],
        'medicine_unit': medicine['dose_unit'],
      }, validateBackup: true);
      final values = {
        for (final key in [
          'dose_amount',
          'dose_unit',
          'time_minutes_json',
          'dose_timings_json',
          'weekdays_mask',
          'start_date',
          'end_date',
          'active',
          'ended',
          'shift_missed_doses',
          'due_indicator_divisor',
        ])
          key: row[key],
        'med_id': medId,
      };
      final sourceId = row['id'] as String;
      final id = sourceId;
      await freezeMedicationHistory(tx, scheduleId: id);
      final previous = await tx.getAll(
        'SELECT * FROM medication_schedules WHERE id = ?',
        [id],
      );
      if (previous.isNotEmpty &&
          values.entries.any(
            (value) => previous.single[value.key] != value.value,
          )) {
        // Replacing instructions invalidates open doses generated from the old
        // plan. Completed rows retain their frozen instructions above.
        await tx.execute(
          "DELETE FROM dose_occurrences WHERE schedule_id = ? AND status IN ('pending', 'snoozed')",
          [id],
        );
      }
      await _upsertRow(tx, 'medication_schedules', id, values);
      scheduleIds[sourceId] = id;
      scheduleRows[sourceId] = row;
    }
    final occurrenceIds = <String, String>{};
    final intakeIdsByOccurrence = <String, String>{
      for (final intake in intakes)
        if (intake['occurrence_id'] is String && intake['dosis_mg'] != null)
          intake['occurrence_id'] as String: intake['id'] as String,
    };
    for (final row in occurrences) {
      final oldSchedule = row['schedule_id'] as String;
      final scheduleId = scheduleIds[oldSchedule];
      if (scheduleId == null) throw StateError('Backup dose has no reminder');
      final sourceId = row['id'] as String;
      final storedId = storedMedicationDoseId(
        sourceId,
        oldSchedule,
        row['local_key'],
      );
      final id = scheduleId == oldSchedule
          ? storedId
          : storedId.startsWith('$oldSchedule.')
          ? '$scheduleId${storedId.substring(oldSchedule.length)}'
          : _derivedId('occurrence/$scheduleId/$storedId');
      final plan = scheduleRows[oldSchedule]!;
      final med = medicineRows[plan['med_id']]!;
      final snapshot = row['instruction_snapshot_json'];
      final instruction = snapshot is String
          ? Map<String, dynamic>.from(jsonDecode(snapshot) as Map)
          : {
              ...plan,
              'schedule_id': scheduleId,
              'designation': med['designation'],
              'color': med['color'],
              'default_dose_mg': med['default_dose_mg'],
              'medicine_unit': med['dose_unit'],
            };
      instruction.remove('id');
      instruction['schedule_id'] = scheduleId;
      instruction['med_id'] =
          medicineIds[instruction['med_id']] ?? medicineIds[plan['med_id']];
      var status = row['status'];
      if (!const {
        'pending',
        'unrecorded',
        'snoozed',
        'taken',
        'skipped',
      }.contains(status)) {
        throw const FormatException('Invalid medication dose outcome');
      }
      final sourceIntakeId = intakeIdsByOccurrence[sourceId];
      if (status == 'taken' && sourceIntakeId != null) {
        final local = await tx.getOptional(
          'SELECT occurrence_id FROM intakes WHERE id = ?',
          [sourceIntakeId],
        );
        final assignedDose = local?['occurrence_id'];
        // A stable intake already linked elsewhere cannot prove a second take.
        if (assignedDose != null && assignedDose != id) status = 'pending';
      }
      final incomingCompleted = status == 'taken' || status == 'skipped';
      if (incomingCompleted) {
        medicationScheduleFromStorageRow({
          ...plan,
          'designation': med['designation'],
          'color': med['color'],
          'default_dose_mg': med['default_dose_mg'],
          'medicine_unit': med['dose_unit'],
          ...instruction,
        }, validateBackup: true);
      }
      final values = <String, Object?>{
        for (final key in [
          'local_key',
          'scheduled_unix_s',
          'snooze_until_unix_s',
        ])
          key: row[key],
        'status': status,
        'taken_at_unix_s': status == 'taken' ? row['taken_at_unix_s'] : null,
        'schedule_id': scheduleId,
        'intake_id': null,
        'instruction_snapshot_json': incomingCompleted
            ? encodeInstructionSnapshot(instruction)
            : null,
      };
      if (status == 'pending' || status == 'snoozed') {
        final slot = parseMedicationDoseOccurrenceId(id);
        if (slot != null && slot.scheduleId == scheduleId) {
          values['scheduled_unix_s'] = medicationDoseClockTime(
            slot.day,
            slot.minute,
          ).secondsSinceEpoch;
        }
      }
      if (values['scheduled_unix_s'] is! int) {
        throw const FormatException('Invalid medication dose timestamp');
      }
      final existing = await tx.getAll(
        'SELECT status FROM dose_occurrences WHERE id = ?',
        [id],
      );
      final oldStatus = existing.isEmpty ? null : existing.single['status'];
      final completed = const ['taken', 'skipped'].contains(oldStatus);
      // Completion is stronger evidence than a stale pending backup. Incoming
      // completion can promote an existing pending/snoozed occurrence, while
      // existing completed outcomes remain authoritative on conflicts.
      if (existing.isEmpty ||
          (!completed &&
              (incomingCompleted ||
                  (status == 'snoozed' && oldStatus == 'pending')))) {
        await _upsertRow(tx, 'dose_occurrences', id, values);
      }
      occurrenceIds[sourceId] = id;
    }
    var count = 0;
    for (final row in intakes) {
      if (row['dosis_mg'] == null) continue;
      final medId = medicineIds[row['med_id']];
      if (medId == null) throw StateError('Backup intake has no medicine');
      final oldOccurrence = row['occurrence_id'] as String?;
      var occurrenceId = oldOccurrence == null
          ? null
          : occurrenceIds[oldOccurrence];
      // Older bulk deletions left intake links to removed occurrences.
      // Keep recorded intakes when their dose is absent or its saved outcome
      // differs from the backup. Only a taken outcome may link an intake.
      if (occurrenceId != null) {
        final outcome = await tx.getAll(
          'SELECT status FROM dose_occurrences WHERE id = ?',
          [occurrenceId],
        );
        if (outcome.single['status'] != 'taken') occurrenceId = null;
      }
      final existing = occurrenceId != null
          ? await tx.getAll('SELECT id FROM intakes WHERE occurrence_id = ?', [
              occurrenceId,
            ])
          : const <Map<String, Object?>>[];
      final med = medicineRows[row['med_id']]!;
      final snapshot = row['medicine_snapshot_json'];
      if (snapshot != null && snapshot is! String) {
        throw const FormatException('Invalid intake medicine snapshot');
      }
      final recordedMedicine = decodeMedicineSnapshot(snapshot, {
        ...med,
        'med_id': medId,
        'medicine_unit': med['dose_unit'],
      }, validateBackup: true);
      final values = {
        'timestamp_unix_s': row['timestamp_unix_s'],
        'dosis_mg': row['dosis_mg'],
        'med_id': medId,
        'occurrence_id': occurrenceId,
        'medicine_snapshot_json': encodeMedicineSnapshot(recordedMedicine),
      };
      // The intake UUID survives edits and reminder deletion. Keep the local
      // record, and restore a missing link if the incoming occurrence is known.
      final id = existing.isNotEmpty
          ? existing.first['id'] as String
          : row['id'] as String;
      final local = await tx.getOptional(
        'SELECT occurrence_id, timestamp_unix_s FROM intakes WHERE id = ?',
        [id],
      );
      if (local == null) {
        await _insertMissing(tx, 'intakes', id, values);
      } else if (occurrenceId != null) {
        final localOccurrence = local['occurrence_id'];
        if (localOccurrence != null && localOccurrence != occurrenceId) {
          continue;
        }
        if (localOccurrence == null) {
          await tx.execute(
            'UPDATE intakes SET occurrence_id = ? WHERE id = ?',
            [occurrenceId, id],
          );
        }
      }
      if (occurrenceId != null) {
        await tx.execute(
          'UPDATE dose_occurrences SET intake_id = ?, taken_at_unix_s = ? WHERE id = ?',
          [
            id,
            local?['timestamp_unix_s'] ?? row['timestamp_unix_s'],
            occurrenceId,
          ],
        );
      }
      count++;
    }
    for (final row in blacklist) {
      final exists = await tx.getAll(
        'SELECT id FROM ble_blacklist WHERE kind = ? AND key = ?',
        [row['kind'], row['key']],
      );
      if (exists.isEmpty) {
        final values = {
          for (final key in ['kind', 'key', 'created_unix_s']) key: row[key],
        };
        final id = await _availableId(
          tx,
          'ble_blacklist',
          row['id'] as String,
          values,
        );
        await _insertMissing(tx, 'ble_blacklist', id, values);
      }
    }
    return (count: count, medicineIds: medicineIds);
  });
}

Future<void> _upsertRow(
  SqliteWriteContext tx,
  String table,
  String id,
  Map<String, Object?> values,
) async {
  if ((await tx.getAll('SELECT id FROM $table WHERE id = ?', [id])).isEmpty) {
    await _insertMissing(tx, table, id, values);
  } else {
    await tx.execute(
      'UPDATE $table SET ${values.keys.map((key) => '$key = ?').join(', ')} WHERE id = ?',
      [...values.values, id],
    );
  }
}

String _derivedId(String input) =>
    const Uuid().v5('6ba7b811-9dad-11d1-80b4-00c04fd430c8', input);

/// A conflicting ID in an unrelated destination gets a deterministic identity.
Future<String> _availableId(
  SqliteReadContext tx,
  String table,
  String id,
  Map<String, Object?> values,
) async {
  final existing = await tx.getAll('SELECT * FROM $table WHERE id = ?', [id]);
  if (existing.isEmpty ||
      values.entries.every((e) => existing.single[e.key] == e.value)) {
    return id;
  }
  return _derivedId('$table/$id/${jsonEncode(values)}');
}

Future<void> _insertMissing(
  SqliteWriteContext tx,
  String table,
  String id,
  Map<String, Object?> values,
) async {
  if ((await tx.getAll('SELECT id FROM $table WHERE id = ?', [
    id,
  ])).isNotEmpty) {
    return;
  }
  final columns = ['id', ...values.keys];
  await tx.execute(
    'INSERT INTO $table (${columns.join(', ')}) VALUES (${List.filled(columns.length, '?').join(', ')})',
    [id, ...values.values],
  );
}
