import 'dart:convert';
import 'dart:typed_data';

import 'package:blood_pressure_app/core/database/backup_reader.dart';
import 'package:blood_pressure_app/core/database/health_write.dart';
import 'package:blood_pressure_app/core/database/legacy_bp_db.dart';
import 'package:blood_pressure_app/core/database/medication_backup_import.dart';
import 'package:blood_pressure_app/core/repository/powersync_blood_pressure_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_bodyweight_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_intake_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_note_repository.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/features/health_tools/health_tool_kind.dart';
import 'package:blood_pressure_app/features/health_tools/health_tools_repository.dart';
import 'package:blood_pressure_app/features/nutrition/food_library.dart';
import 'package:blood_pressure_app/logging.dart';
import 'package:powersync/powersync.dart';
import 'package:sqlite_async/sqlite_async.dart';

/// Atomically merge a legacy `bp.db` or a Janan `health.db` backup.
///
/// Measurement callbacks run after commit. Their failures are logged and the
/// returned count still describes the committed restore.
Future<int> importMeasurementDatabase({
  String? path,
  Uint8List? bytes,
  required PowerSyncDatabase targetDatabase,
  void Function(BloodPressureRecord)? onBloodPressureImported,
  void Function(BodyweightRecord)? onWeightImported,
}) async {
  final imported = (
    pressures: <BloodPressureRecord>[],
    weights: <BodyweightRecord>[],
  );
  final sqlite = await openBackupReader(path: path, bytes: bytes);
  var closed = false;
  try {
    final legacy = await LegacyBpDb.looksLikeLegacyQuery(sqlite.rawQuery);
    if (!legacy && !await LegacyBpDb.looksLikeHealthQuery(sqlite.rawQuery)) {
      return 0;
    }
    final count = await writeHealthTransaction(targetDatabase, (tx) async {
      final count = legacy
          ? await _importLegacy(sqlite, tx, imported)
          : await _importHealth(sqlite, targetDatabase, tx, imported);
      closed = true;
      await sqlite.close();
      return count;
    });
    _publishImported(imported.pressures, onBloodPressureImported);
    _publishImported(imported.weights, onWeightImported);
    return count;
  } finally {
    if (!closed) await sqlite.close();
  }
}

/// Isolates post-commit delivery so one observer failure cannot stop the rest.
void _publishImported<T>(List<T> records, void Function(T)? publish) {
  if (publish == null) return;
  for (final record in records) {
    try {
      publish(record);
    } catch (error, stackTrace) {
      Log.warning(
        'Post-import measurement notification failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

typedef _ImportedMeasurements = ({
  List<BloodPressureRecord> pressures,
  List<BodyweightRecord> weights,
});

Future<int> _importLegacy(
  BackupReader sqlite,
  SqliteWriteContext tx,
  _ImportedMeasurements imported,
) async {
  final bpRepo = PowerSyncBloodPressureRepository(tx);
  final noteRepo = PowerSyncNoteRepository(tx);
  final intakeRepo = PowerSyncMedicineIntakeRepository(tx);
  final medRepo = PowerSyncMedicineRepository(tx);
  final weightRepo = PowerSyncBodyweightRepository(tx);
  final source = LegacyBpDb.fromQuery(sqlite.rawQuery);
  var count = 0;
  for (final row in await source.medicineRows()) {
    await medRepo.upsert(row.medicine, removed: row.removed);
  }
  for (final rec in await source.bloodPressure()) {
    await bpRepo.add(rec);
    imported.pressures.add(rec);
    count++;
  }
  for (final note in await source.notes()) {
    await noteRepo.add(note);
    count++;
  }
  final hasImpedance = await source.hasWeightImpedance();
  for (final weight in await source.weights()) {
    await weightRepo.restoreLegacyWeight(weight, hasImpedance: hasImpedance);
    imported.weights.add(weight);
    count++;
  }
  for (final intake in await source.intakes()) {
    await intakeRepo.add(intake);
    count++;
  }
  return count;
}

Future<int> _importHealth(
  BackupReader sqlite,
  PowerSyncDatabase targetDatabase,
  SqliteWriteContext tx,
  _ImportedMeasurements imported,
) async {
  final bpRepo = PowerSyncBloodPressureRepository(tx);
  final noteRepo = PowerSyncNoteRepository(tx);
  final weightRepo = PowerSyncBodyweightRepository(tx);
  final query = sqlite.rawQuery;
  final medication = await importMedicationBackupQuery(query, tx);
  var count = medication.count;
  for (final r in await readBackupTable(query, 'blood_pressure')) {
    final timeS = r['timestamp_unix_s'] as int?;
    if (timeS == null) continue;
    final rec = BloodPressureRecord(
      id: r['id'] as String?,
      time: DateTimeS.fromSecondsSinceEpoch(timeS),
      sys: _decodePressure(r['sys_kpa']),
      dia: _decodePressure(r['dia_kpa']),
      pul: _decodeInt(r['pul']),
      arm: BloodPressureArm.fromStorage(r['arm']),
      source: BloodPressureRecordSource.fromStorage(r['source']),
    );
    if (rec.sys == null && rec.dia == null && rec.pul == null) continue;
    await bpRepo.add(rec);
    imported.pressures.add(rec);
    count++;
  }
  for (final row in await readBackupTable(query, 'notes')) {
    final timeS = row['timestamp_unix_s'] as int?;
    if (timeS == null) continue;
    final note = Note(
      id: row['id'] as String?,
      time: DateTimeS.fromSecondsSinceEpoch(timeS),
      note: row['note'] as String?,
      color: row['color'] as int?,
    );
    if (note.note == null && note.color == null) continue;
    await noteRepo.add(note);
    count++;
  }
  for (final r in await readBackupTable(query, 'weights')) {
    final timeS = r['timestamp_unix_s'] as int?;
    final kg = r['weight_kg'] as num?;
    if (timeS == null || kg == null) continue;
    final weight = BodyweightRecord(
      id: r['id'] as String?,
      time: DateTimeS.fromSecondsSinceEpoch(timeS),
      weight: Weight.kg(kg.toDouble()),
      impedanceOhm: (r['impedance_ohm'] as num?)?.toDouble(),
    );
    await weightRepo.add(weight);
    imported.weights.add(weight);
    count++;
  }
  final library = FoodLibrary(targetDatabase);
  final savedFoods = await readBackupTable(query, 'nutrition_foods');
  final foodIds = await library.restoreFoods(savedFoods, transaction: tx);
  count += savedFoods.length;
  final tools = HealthToolsRepository(targetDatabase);
  final medicineIds = medication.medicineIds;
  for (final kind in HealthToolKind.values) {
    for (final row in await readBackupTable(query, kind.table)) {
      final values = Map<String, Object?>.from(row)..remove('id');
      final baseFood = values[foodDiaryScaledFrom];
      if (kind == HealthToolKind.foodDiary && baseFood is String) {
        values[foodDiaryScaledFrom] = foodIds[baseFood] ?? baseFood;
      }
      if (values['med_id'] is String) {
        values['med_id'] = medicineIds[values['med_id']];
      }
      if (values['medicine_ids_json'] is String) {
        final ids = (jsonDecode(values['medicine_ids_json'] as String) as List)
            .cast<String>();
        values['medicine_ids_json'] = jsonEncode(
          ids.map((id) => medicineIds[id]).whereType<String>().toList(),
        );
      }
      await tools.save(kind, values, id: row['id'] as String, transaction: tx);
      count++;
    }
  }
  for (final row in await readBackupTable(query, 'nutrition_meals')) {
    await library.restoreMeal(row, transaction: tx);
    count++;
  }
  return count;
}

Pressure? _decodePressure(Object? value) {
  if (value is! num) return null;
  return Pressure.kPa(value.toDouble());
}

int? _decodeInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return null;
}
