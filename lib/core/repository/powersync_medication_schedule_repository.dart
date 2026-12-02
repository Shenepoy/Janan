import 'dart:convert';

import 'package:blood_pressure_app/core/database/health_write.dart';
import 'package:blood_pressure_app/core/repository/medication_occurrence_storage.dart';
import 'package:blood_pressure_app/core/repository/medication_snapshots.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_repository.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:flutter/foundation.dart';
import 'package:powersync/powersync.dart';
import 'package:sqlite_async/sqlite_async.dart';
import 'package:uuid/uuid.dart';

/// PowerSync implementation of [MedicationScheduleRepository].
class PowerSyncMedicationScheduleRepository
    extends MedicationScheduleRepository {
  PowerSyncMedicationScheduleRepository(this._db, this._intakes)
    : _medicines = PowerSyncMedicineRepository(_db);

  final PowerSyncDatabase _db;
  final PowerSyncMedicineRepository _medicines;
  final MedicineIntakeRepository _intakes;
  final _uuid = const Uuid();

  @override
  Future<List<MedicationSchedule>> getAll() => _readSchedules(_db);

  Future<List<MedicationSchedule>> _readSchedules(SqliteReadContext db) async {
    final rows = await db.getAll(
      'SELECT s.id, s.med_id, s.dose_amount, s.dose_unit, '
      's.time_minutes_json, s.dose_timings_json, s.weekdays_mask, '
      's.start_date, s.end_date, '
      's.active, s.ended, s.shift_missed_doses, s.due_indicator_divisor, m.designation, m.color, '
      'm.default_dose_mg, '
      'm.dose_unit AS medicine_unit '
      'FROM medication_schedules s JOIN medicines m ON m.id = s.med_id '
      'ORDER BY s.active DESC, s.ended ASC, m.designation COLLATE NOCASE',
    );
    return [for (final row in rows) medicationScheduleFromStorageRow(row)];
  }

  @override
  Future<MedicationSchedule> save(MedicationSchedule schedule) async {
    final medId = schedule.medicineId.isEmpty
        ? await _medicines.idFor(schedule.medicine)
        : schedule.medicineId;
    if (medId == null) throw StateError('Medicine is not in the catalog');

    final id = schedule.id ?? _uuid.v4();
    final weekdaysMask = schedule.weekdays.fold<int>(
      0,
      (mask, day) => mask | (1 << (day - 1)),
    );
    final doseTimings = List<MedicationDoseTiming>.generate(
      schedule.timeMinutes.length,
      (index) => index < schedule.doseTimings.length
          ? schedule.doseTimings[index]
          : MedicationDoseTiming.anytime,
    );
    final values = [
      medId,
      schedule.doseAmount,
      schedule.doseUnit.name,
      jsonEncode(schedule.timeMinutes),
      jsonEncode([for (final timing in doseTimings) timing.name]),
      weekdaysMask,
      _dateKey(schedule.startDate),
      _dateKey(schedule.endDate),
      if (schedule.active) 1 else 0,
      if (schedule.state == MedicationScheduleState.ended) 1 else 0,
      switch (schedule.shiftMissedDoseTimes) {
        true => 1,
        false => 0,
        null => null,
      },
      schedule.dueIndicatorDivisor,
    ];
    await writeHealthTransaction(_db, (tx) async {
      final existing = await tx.getAll(
        'SELECT id FROM medication_schedules WHERE id = ?',
        [id],
      );
      if (existing.isEmpty) {
        await tx.execute(
          'INSERT INTO medication_schedules '
          '(id, med_id, dose_amount, dose_unit, time_minutes_json, '
          'dose_timings_json, weekdays_mask, '
          'start_date, end_date, active, ended, shift_missed_doses, '
          'due_indicator_divisor) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [id, ...values],
        );
      } else {
        await freezeMedicationHistory(tx, scheduleId: id);
        await tx.execute(
          'UPDATE medication_schedules SET med_id = ?, dose_amount = ?, dose_unit = ?, '
          'time_minutes_json = ?, dose_timings_json = ?, weekdays_mask = ?, '
          'start_date = ?, end_date = ?, '
          'active = ?, ended = ?, shift_missed_doses = ?, '
          'due_indicator_divisor = ? WHERE id = ?',
          [...values, id],
        );
        await tx.execute(
          "DELETE FROM dose_occurrences WHERE schedule_id = ? AND status IN ('pending', 'snoozed')",
          [id],
        );
      }
    });
    return MedicationSchedule(
      id: id,
      medicineId: medId,
      medicine: schedule.medicine,
      doseAmount: schedule.doseAmount,
      doseUnit: schedule.doseUnit,
      timeMinutes: schedule.timeMinutes,
      doseTimings: doseTimings,
      weekdays: schedule.weekdays,
      startDate: schedule.startDate,
      endDate: schedule.endDate,
      state: schedule.state,
      shiftMissedDoseTimes: schedule.shiftMissedDoseTimes,
      dueIndicatorDivisor: schedule.dueIndicatorDivisor,
    );
  }

  @override
  Future<List<DoseOccurrence>> getOccurrences(DateTime date) async {
    final day = DateTime(date.year, date.month, date.day);
    final dayKey = _dateKey(day)!;
    final schedules = await getAll();
    if (schedules.isNotEmpty) {
      final existing = await _db.getAll(
        'SELECT id, schedule_id, local_key, scheduled_unix_s, status FROM dose_occurrences WHERE local_key LIKE ?',
        ['$dayKey/%'],
      );
      final byId = {for (final row in existing) row['id'] as String: row};
      final needsRepair = existing.any((row) {
        final id = row['id'] as String;
        return id !=
            storedMedicationDoseId(
              id,
              row['schedule_id'] as String,
              row['local_key'],
            );
      });
      if (needsRepair ||
          schedules.expand((schedule) => schedule.slotsOn(day)).any((slot) {
            final row = byId[slot.id];
            return row == null ||
                ((row['status'] == 'pending' || row['status'] == 'snoozed') &&
                    row['scheduled_unix_s'] != slot.at.secondsSinceEpoch);
          })) {
        await writeHealthTransaction(_db, (tx) async {
          if (needsRepair) await repairMedicationDoseIds(tx, dayKey: dayKey);
          final current = await _readSchedules(tx);
          for (final schedule in current) {
            for (final slot in schedule.slotsOn(day)) {
              await tx.execute(
                'INSERT INTO dose_occurrences (id, schedule_id, local_key, scheduled_unix_s, status) '
                "SELECT ?, ?, ?, ?, 'pending' WHERE NOT EXISTS "
                '(SELECT 1 FROM dose_occurrences WHERE id = ?)',
                [
                  slot.id,
                  schedule.id,
                  '$dayKey/${slot.minute}',
                  slot.at.secondsSinceEpoch,
                  slot.id,
                ],
              );
              await tx.execute(
                'UPDATE dose_occurrences SET scheduled_unix_s = ? WHERE id = ? '
                "AND status IN ('pending', 'snoozed') AND scheduled_unix_s IS NOT ?",
                [slot.at.secondsSinceEpoch, slot.id, slot.at.secondsSinceEpoch],
              );
            }
          }
        });
      }
    }

    final start = day.millisecondsSinceEpoch ~/ 1000;
    final end =
        DateTime(day.year, day.month, day.day + 1).millisecondsSinceEpoch ~/
        1000;
    final rows = await _db.getAll(
      'SELECT o.id AS occurrence_id, o.instruction_snapshot_json, o.scheduled_unix_s, o.status, '
      'o.snooze_until_unix_s, o.taken_at_unix_s, '
      's.id AS schedule_id, s.med_id, s.dose_amount, s.dose_unit, '
      's.time_minutes_json, s.dose_timings_json, s.weekdays_mask, '
      's.start_date, s.end_date, s.active, s.ended, s.shift_missed_doses, s.due_indicator_divisor, '
      'm.designation, m.color, m.default_dose_mg, m.dose_unit AS medicine_unit '
      'FROM dose_occurrences o '
      'JOIN medication_schedules s ON s.id = o.schedule_id '
      'JOIN medicines m ON m.id = s.med_id '
      "WHERE (o.local_key LIKE ? OR (COALESCE(o.local_key, '') NOT LIKE '____-__-__/%' "
      'AND o.scheduled_unix_s >= ? AND o.scheduled_unix_s < ?)) '
      "AND (s.active = 1 OR o.status IN ('taken', 'skipped')) "
      'ORDER BY o.scheduled_unix_s, length(o.local_key), o.local_key',
      ['$dayKey/%', start, end],
    );
    return [
      for (final row in rows)
        DoseOccurrence(
          id: row['occurrence_id'] as String,
          schedule: medicationScheduleFromStorageRow(row),
          scheduledAt: DateTime.fromMillisecondsSinceEpoch(
            (row['scheduled_unix_s'] as int) * 1000,
          ),
          status: row['status'] as String,
          snoozeUntil: _dateTime(row['snooze_until_unix_s']),
          takenAt: _dateTime(row['taken_at_unix_s']),
        ),
    ];
  }

  @override
  Future<List<DoseOccurrence>> getTakenOccurrences(DateRange range) async {
    final rows = await _db.getAll(
      'SELECT o.id AS occurrence_id, o.instruction_snapshot_json, o.scheduled_unix_s, o.status, '
      'o.snooze_until_unix_s, o.taken_at_unix_s, '
      's.id AS schedule_id, s.med_id, s.dose_amount, s.dose_unit, '
      's.time_minutes_json, s.dose_timings_json, s.weekdays_mask, '
      's.start_date, s.end_date, s.active, s.ended, s.shift_missed_doses, s.due_indicator_divisor, '
      'm.designation, m.color, m.default_dose_mg, m.dose_unit AS medicine_unit '
      'FROM dose_occurrences o '
      'JOIN medication_schedules s ON s.id = o.schedule_id '
      'JOIN medicines m ON m.id = s.med_id '
      "WHERE o.scheduled_unix_s BETWEEN ? AND ? AND o.status = 'taken' "
      'AND o.taken_at_unix_s IS NOT NULL '
      'ORDER BY o.scheduled_unix_s',
      [range.startStamp, range.endStamp],
    );
    return [
      for (final row in rows)
        DoseOccurrence(
          id: row['occurrence_id'] as String,
          schedule: medicationScheduleFromStorageRow(row),
          scheduledAt: DateTime.fromMillisecondsSinceEpoch(
            (row['scheduled_unix_s'] as int) * 1000,
          ),
          status: row['status'] as String,
          snoozeUntil: _dateTime(row['snooze_until_unix_s']),
          takenAt: _dateTime(row['taken_at_unix_s']),
        ),
    ];
  }

  @override
  Future<List<DoseOccurrence>> getExistingOccurrences(DateRange range) =>
      _readExistingOccurrences(_db, 'o.scheduled_unix_s BETWEEN ? AND ?', [
        range.startStamp,
        range.endStamp,
      ]);

  Future<List<DoseOccurrence>> _readExistingOccurrences(
    SqliteReadContext db,
    String predicate,
    List<Object?> arguments,
  ) async {
    final rows = await db.getAll(
      'SELECT o.id AS occurrence_id, o.instruction_snapshot_json, o.scheduled_unix_s, o.status, '
      'o.snooze_until_unix_s, o.taken_at_unix_s, '
      's.id AS schedule_id, s.med_id, s.dose_amount, s.dose_unit, '
      's.time_minutes_json, s.dose_timings_json, s.weekdays_mask, '
      's.start_date, s.end_date, s.active, s.ended, s.shift_missed_doses, s.due_indicator_divisor, '
      'm.designation, m.color, m.default_dose_mg, m.dose_unit AS medicine_unit '
      'FROM dose_occurrences o '
      'JOIN medication_schedules s ON s.id = o.schedule_id '
      'JOIN medicines m ON m.id = s.med_id '
      'WHERE $predicate '
      'ORDER BY o.scheduled_unix_s',
      arguments,
    );
    return [
      for (final row in rows)
        DoseOccurrence(
          id: row['occurrence_id'] as String,
          schedule: medicationScheduleFromStorageRow(row),
          scheduledAt: DateTime.fromMillisecondsSinceEpoch(
            (row['scheduled_unix_s'] as int) * 1000,
          ),
          status: row['status'] as String,
          snoozeUntil: _dateTime(row['snooze_until_unix_s']),
          takenAt: _dateTime(row['taken_at_unix_s']),
        ),
    ];
  }

  @override
  Future<T> withReminderPublication<T>(Future<T> Function() publish) async {
    // Browsers have no platform medication alarms or launcher widget.
    if (kIsWeb) return super.withReminderPublication(publish);
    final lock = SqliteDatabase(
      path: '${_db.database.openFactory.path}.reminders',
      options: const SqliteOptions(maxReaders: 0),
    );
    try {
      // The app and the launcher engine share this lock. Native work never
      // reserves the health database writer, so other diary saves can proceed.
      return await lock.writeTransaction((_) => publish());
    } finally {
      await lock.close();
    }
  }

  @override
  Future<T> publishCurrentReminderPlan<T>(
    DateTime now,
    int days,
    Future<T> Function(List<MedicationSchedule>, List<DoseOccurrence>) publish,
  ) => withReminderPublication(() async {
    final today = DateTime(now.year, now.month, now.day);
    final start = DateTime(now.year, now.month, now.day - 14);
    final end = DateTime(now.year, now.month, now.day + days);
    for (var offset = 0; offset < days; offset++) {
      await getOccurrences(
        DateTime(today.year, today.month, today.day + offset),
      );
    }
    final (schedules, fresh) = await _db.readTransaction((tx) async {
      final schedules = await _readSchedules(tx);
      if (schedules.isEmpty) return (schedules, const <DoseOccurrence>[]);
      final rows = await _readExistingOccurrences(
        tx,
        "(s.active = 1 OR o.status IN ('taken', 'skipped')) "
        'AND ((o.local_key >= ? AND o.local_key < ?) '
        "OR (COALESCE(o.local_key, '') NOT LIKE '____-__-__/%' "
        'AND o.scheduled_unix_s >= ? AND o.scheduled_unix_s < ?) '
        "OR (o.status = 'snoozed' AND o.snooze_until_unix_s > ?))",
        [
          '${_dateKey(start)}/',
          '${_dateKey(end)}/',
          start.secondsSinceEpoch,
          end.secondsSinceEpoch,
          now.secondsSinceEpoch,
        ],
      );
      return (schedules, rows);
    });
    final doses = {for (final dose in fresh) dose.id: dose};
    for (var offset = 0; offset < days; offset++) {
      final day = DateTime(today.year, today.month, today.day + offset);
      for (final schedule in schedules) {
        for (final slot in schedule.slotsOn(day)) {
          // A schedule may have been added during materialization. Existing
          // outcomes always win over synthesized open slots.
          doses.putIfAbsent(
            slot.id,
            () => DoseOccurrence(
              id: slot.id,
              schedule: schedule,
              scheduledAt: slot.at,
              status: 'pending',
            ),
          );
        }
      }
    }
    final ordered = doses.values.toList()
      ..sort((a, b) {
        final order = a.scheduledAt.compareTo(b.scheduledAt);
        return order == 0 ? a.plannedMinute.compareTo(b.plannedMinute) : order;
      });
    return publish(schedules, ordered);
  });

  @override
  Future<void> delete(String id) =>
      withReminderPublication(() => _deleteSchedules(id: id));

  @override
  Future<void> deleteAll() => withReminderPublication(_deleteSchedules);

  /// Makes intakes standalone before deleting their scheduled occurrences.
  Future<void> _deleteSchedules({String? id}) => writeHealthTransaction(_db, (
    tx,
  ) async {
    final args = [?id];
    final occurrences = id == null ? '' : ' WHERE schedule_id = ?';
    final schedules = id == null ? '' : ' WHERE id = ?';
    await tx.execute(
      id == null
          ? 'UPDATE intakes SET occurrence_id = NULL WHERE occurrence_id IS NOT NULL'
          : 'UPDATE intakes SET occurrence_id = NULL WHERE occurrence_id IN '
                '(SELECT id FROM dose_occurrences$occurrences)',
      args,
    );
    await tx.execute('DELETE FROM dose_occurrences$occurrences', args);
    await tx.execute('DELETE FROM medication_schedules$schedules', args);
  });

  @override
  Future<void> setOccurrenceStatus(
    DoseOccurrence occurrence,
    String status, {
    DateTime? snoozeUntil,
    DateTime? takenAt,
  }) async {
    if (status == 'taken') {
      await _intakes.recordScheduledDose(occurrence, takenAt: takenAt);
      return;
    }
    await writeHealthTransaction(_db, (tx) async {
      final current = await storedOccurrence(tx, occurrence.id);
      await tx.execute('DELETE FROM intakes WHERE occurrence_id = ?', [
        occurrence.id,
      ]);
      await tx.execute(
        'UPDATE dose_occurrences SET status = ?, snooze_until_unix_s = ?, '
        'taken_at_unix_s = NULL, intake_id = NULL, instruction_snapshot_json = ? WHERE id = ?',
        [
          status,
          if (snoozeUntil?.millisecondsSinceEpoch == null)
            null
          else
            snoozeUntil!.millisecondsSinceEpoch ~/ 1000,
          if (status == 'skipped') encodeInstructionSnapshot(current) else null,
          occurrence.id,
        ],
      );
    });
  }

  static String? _dateKey(DateTime? value) => value == null
      ? null
      : '${value.year.toString().padLeft(4, '0')}-'
            '${value.month.toString().padLeft(2, '0')}-'
            '${value.day.toString().padLeft(2, '0')}';

  static DateTime? _dateTime(Object? seconds) => seconds is num
      ? DateTime.fromMillisecondsSinceEpoch(seconds.toInt() * 1000)
      : null;
}
