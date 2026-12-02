import 'dart:io';

import 'package:blood_pressure_app/core/database/db_export.dart';
import 'package:blood_pressure_app/core/repository/powersync_bodyweight_repository.dart';
import 'package:blood_pressure_app/core/database/db_import.dart';
import 'package:blood_pressure_app/core/database/health_write.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/core/repository/powersync_blood_pressure_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_intake_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_medication_schedule_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_note_repository.dart';
import 'package:blood_pressure_app/features/health_tools/health_tool_kind.dart';
import 'package:blood_pressure_app/features/health_tools/health_tools_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite_async/sqlite_async.dart';

import 'powersync_probe.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('old weight backup does not erase local impedance', () async {
    final (db, path) = await openTempHealthDb();
    final directory = await Directory.systemTemp.createTemp(
      'janan_audit_legacy',
    );
    addTearDown(() async {
      await db.close();
      await File(path).delete();
      await directory.delete(recursive: true);
    });
    final repo = PowerSyncBodyweightRepository(db);
    final at = DateTimeS.fromSecondsSinceEpoch(100);
    await repo.add(
      BodyweightRecord(time: at, weight: Weight.kg(70), impedanceOhm: 500),
    );
    final backup = '${directory.path}/bp.db';
    final sqlite = await openDatabase(backup);
    try {
      await sqlite.execute(
        'CREATE TABLE Timestamps (entryID INTEGER, timestampUnixS INTEGER)',
      );
      await sqlite.execute('INSERT INTO Timestamps VALUES (1,100)');
      await sqlite.execute(
        'CREATE TABLE Weight (entryID INTEGER, weightKg REAL)',
      );
      await sqlite.execute('INSERT INTO Weight VALUES (1,70)');
    } finally {
      await sqlite.close();
    }
    expect(
      await importMeasurementDatabase(path: backup, targetDatabase: db),
      1,
    );
    expect((await repo.get(DateRange.all())).single.impedanceOhm, 500);
  });

  test(
    'invalid backup end date does not become an indefinite schedule',
    () async {
      final (db, path) = await openTempHealthDb();
      addTearDown(() async {
        await db.close();
        await File(path).delete();
      });
      final bytes = await exportHealthRows({
        'medicines': [
          {
            'id': 'med',
            'designation': 'Fixture',
            'dose_unit': 'mg',
            'removed': 0,
          },
        ],
        'medication_schedules': [
          {
            'id': 'schedule',
            'med_id': 'med',
            'dose_amount': 1.0,
            'dose_unit': 'mg',
            'time_minutes_json': '[480]',
            'weekdays_mask': 127,
            'active': 1,
            'ended': 0,
            'end_date': 'invalid',
          },
        ],
      });
      await expectLater(
        importMeasurementDatabase(bytes: bytes, targetDatabase: db),
        throwsFormatException,
      );
      final repo = PowerSyncMedicationScheduleRepository(
        db,
        PowerSyncMedicineIntakeRepository(db),
      );
      expect(await repo.getAll(), isEmpty);
    },
  );

  test('malformed intake medicine snapshot rolls back the restore', () async {
    final (db, path) = await openTempHealthDb();
    addTearDown(() async {
      await db.close();
      await File(path).delete();
    });
    final bytes = await exportHealthRows({
      'medicines': [
        {
          'id': 'med',
          'designation': 'Fixture',
          'dose_unit': 'mg',
          'removed': 0,
        },
      ],
      'intakes': [
        {
          'id': 'intake',
          'med_id': 'med',
          'timestamp_unix_s': 123,
          'dosis_mg': 1.0,
          'medicine_snapshot_json': '[',
        },
      ],
    });
    await expectLater(
      importMeasurementDatabase(bytes: bytes, targetDatabase: db),
      throwsFormatException,
    );
    expect(
      await PowerSyncMedicineIntakeRepository(db).get(DateRange.all()),
      isEmpty,
    );
    expect(await PowerSyncMedicineRepository(db).getAll(), isEmpty);
  });

  test(
    'a removed backup leaves a renamed active medicine and its links intact',
    () async {
      final (db, path) = await openTempHealthDb();
      addTearDown(() async {
        await db.close();
        await File(path).delete();
      });
      final medicines = PowerSyncMedicineRepository(db);
      final tools = HealthToolsRepository(db);
      const original = Medicine(designation: 'Before rename');
      await medicines.add(original);
      final saved = (await medicines.getAll()).single;
      await tools.save(HealthToolKind.refillAdjustment, {
        'timestamp_unix_s': 123,
        'med_id': saved.id,
        'quantity': 5.0,
        'unit': 'mg',
        'reason': 'Fixture',
      });
      await medicines.remove(saved);
      final bytes = await exportHealthDatabase(db);
      await medicines.add(original);
      final revived = (await medicines.getAll()).single;
      expect(revived.id, saved.id);
      await medicines.update(
        revived,
        const Medicine(designation: 'After rename'),
      );

      await importMeasurementDatabase(bytes: bytes, targetDatabase: db);

      final active = (await medicines.getAll()).single;
      expect(active.id, saved.id);
      expect(active.designation, 'After rename');
      expect(
        (await tools.list(HealthToolKind.refillAdjustment)).single['med_id'],
        active.id,
      );
    },
  );

  test('malformed stored schedule rolls back the whole restore', () async {
    final (db, path) = await openTempHealthDb();
    addTearDown(() async {
      await db.close();
      await File(path).delete();
    });
    final bytes = await exportHealthRows({
      'medicines': [
        {
          'id': 'med',
          'designation': 'Fixture',
          'dose_unit': 'mg',
          'removed': 0,
        },
      ],
      'medication_schedules': [
        {
          'id': 'schedule',
          'med_id': 'med',
          'dose_amount': 1.0,
          'dose_unit': 'mg',
          'time_minutes_json': '[',
          'weekdays_mask': 127,
          'active': 1,
          'ended': 0,
        },
      ],
      'notes': [
        {'id': 'note', 'timestamp_unix_s': 123, 'note': 'A valid note'},
      ],
    });
    await expectLater(
      importMeasurementDatabase(bytes: bytes, targetDatabase: db),
      throwsFormatException,
    );
    expect(await db.getAll('SELECT id FROM medication_schedules'), isEmpty);
    expect(await db.getAll('SELECT id FROM medicines'), isEmpty);
    expect(await PowerSyncNoteRepository(db).get(DateRange.all()), isEmpty);
  });

  test('an orphan legacy intake rolls back the whole restore', () async {
    final (db, path) = await openTempHealthDb();
    final directory = await Directory.systemTemp.createTemp('orphan_intake');
    addTearDown(() async {
      await db.close();
      await File(path).delete();
      await directory.delete(recursive: true);
    });
    final backup = p.join(directory.path, 'bp.db');
    final sqlite = await openDatabase(backup);
    try {
      await sqlite.execute(
        'CREATE TABLE Timestamps (entryID INTEGER, timestampUnixS INTEGER)',
      );
      await sqlite.execute(
        'INSERT INTO Timestamps VALUES (1,1760000000),(2,1760003600)',
      );
      await sqlite.execute(
        'CREATE TABLE Medicine (medID INTEGER, designation TEXT, defaultDose REAL, color INTEGER)',
      );
      await sqlite.execute("INSERT INTO Medicine VALUES (1,'Fixture',5,0)");
      await sqlite.execute(
        'CREATE TABLE Intake (entryID INTEGER, medID INTEGER, dosis REAL)',
      );
      await sqlite.execute('INSERT INTO Intake VALUES (1,1,5),(2,99,7)');
    } finally {
      await sqlite.close();
    }
    await expectLater(
      importMeasurementDatabase(path: backup, targetDatabase: db),
      throwsFormatException,
    );
    expect(
      await PowerSyncMedicineIntakeRepository(db).get(DateRange.all()),
      isEmpty,
    );
    expect(await PowerSyncMedicineRepository(db).getAll(), isEmpty);
  });

  for (final (description, amount, unit, includeInvalidOutcome) in [
    ('negative medication dose', -5.0, 'mg', false),
    ('an unsupported dose unit', 500.0, 'µg', false),
    ('a missing dose outcome', 5.0, 'mg', true),
  ]) {
    test('$description rolls back the whole restore', () async {
      final (db, path) = await openTempHealthDb();
      addTearDown(() async {
        await db.close();
        await File(path).delete();
      });
      final bytes = await exportHealthRows({
        'medicines': [
          {
            'id': 'med',
            'designation': 'Fixture',
            'dose_unit': 'mg',
            'removed': 0,
          },
        ],
        'medication_schedules': [
          {
            'id': 'schedule',
            'med_id': 'med',
            'dose_amount': amount,
            'dose_unit': unit,
            'time_minutes_json': '[480]',
            'weekdays_mask': 127,
            'active': 1,
            'ended': 0,
          },
        ],
        if (includeInvalidOutcome)
          'dose_occurrences': [
            {
              'id': 'schedule.2026-12-01.480',
              'schedule_id': 'schedule',
              'local_key': '2026-12-01/480',
              'scheduled_unix_s': DateTime(2026, 12, 1, 8).secondsSinceEpoch,
              'status': null,
            },
          ],
        'notes': [
          {'id': 'note', 'timestamp_unix_s': 123, 'note': 'A valid note'},
        ],
      });
      await expectLater(
        importMeasurementDatabase(bytes: bytes, targetDatabase: db),
        throwsFormatException,
      );
      expect(await db.getAll('SELECT id FROM medication_schedules'), isEmpty);
      expect(await db.getAll('SELECT id FROM medicines'), isEmpty);
      expect(await db.getAll('SELECT id FROM dose_occurrences'), isEmpty);
      expect(await PowerSyncNoteRepository(db).get(DateRange.all()), isEmpty);
    });
  }

  test(
    'a legacy weight without a timestamp rolls back the whole restore',
    () async {
      final (db, path) = await openTempHealthDb();
      final directory = await Directory.systemTemp.createTemp('orphan_weight');
      addTearDown(() async {
        await db.close();
        await File(path).delete();
        await directory.delete(recursive: true);
      });
      final backup = p.join(directory.path, 'bp.db');
      final sqlite = await openDatabase(backup);
      try {
        await sqlite.execute(
          'CREATE TABLE Timestamps (entryID INTEGER, timestampUnixS INTEGER)',
        );
        await sqlite.execute(
          'INSERT INTO Timestamps VALUES (1,1760000000),(2,1760003600)',
        );
        await sqlite.execute(
          'CREATE TABLE Weight (entryID INTEGER, weightKg REAL)',
        );
        await sqlite.execute('INSERT INTO Weight VALUES (1,70),(99,71)');
      } finally {
        await sqlite.close();
      }
      await expectLater(
        importMeasurementDatabase(path: backup, targetDatabase: db),
        throwsFormatException,
      );
      expect(
        await PowerSyncBodyweightRepository(db).get(DateRange.all()),
        isEmpty,
      );
    },
  );

  test('one restored intake cannot mark two doses taken', () async {
    final (db, path) = await openTempHealthDb();
    addTearDown(() async {
      await db.close();
      await File(path).delete();
    });
    const timestamp = 1796112000;
    Future<void> restore(String schedule) async {
      final occurrence = '$schedule.2026-12-01.480';
      final bytes = await exportHealthRows({
        'medicines': [
          {
            'id': 'med',
            'designation': 'Fixture',
            'dose_unit': 'mg',
            'removed': 0,
          },
        ],
        'medication_schedules': [
          {
            'id': schedule,
            'med_id': 'med',
            'dose_amount': 1.0,
            'dose_unit': 'mg',
            'time_minutes_json': '[480]',
            'weekdays_mask': 127,
            'active': 1,
            'ended': 0,
          },
        ],
        'dose_occurrences': [
          {
            'id': occurrence,
            'schedule_id': schedule,
            'local_key': '2026-12-01/480',
            'scheduled_unix_s': timestamp,
            'status': 'taken',
            'taken_at_unix_s': timestamp,
            'intake_id': 'intake',
          },
        ],
        'intakes': [
          {
            'id': 'intake',
            'med_id': 'med',
            'occurrence_id': occurrence,
            'timestamp_unix_s': timestamp,
            'dosis_mg': 1.0,
          },
        ],
      });
      await importMeasurementDatabase(bytes: bytes, targetDatabase: db);
    }

    await restore('original');
    await restore('conflict');
    await restore('conflict');

    final intakes = PowerSyncMedicineIntakeRepository(db);
    final schedules = PowerSyncMedicationScheduleRepository(db, intakes);
    expect(
      (await intakes.get(DateRange.all())).single.occurrenceId,
      'original.2026-12-01.480',
    );
    expect(
      (await schedules.getTakenOccurrences(DateRange.all())).single.id,
      'original.2026-12-01.480',
    );
  });

  test(
    'a malformed present legacy weight table rolls back other imported data',
    () async {
      final (db, dbPath) = await openTempHealthDb();
      final directory = await Directory.systemTemp.createTemp(
        'janan_legacy_backup_',
      );
      addTearDown(() async {
        await db.close();
        await File(dbPath).delete();
        await directory.delete(recursive: true);
      });
      final path = '${directory.path}/bp.db';
      final source = await openDatabase(path);
      try {
        await source.execute(
          'CREATE TABLE Timestamps (entryID INTEGER, timestampUnixS INTEGER)',
        );
        await source.execute('INSERT INTO Timestamps VALUES (1,123),(2,456)');
        await source.execute(
          'CREATE TABLE Notes (entryID INTEGER, note TEXT, color INTEGER)',
        );
        await source.execute("INSERT INTO Notes VALUES (1,'valid note',NULL)");
        await source.execute(
          'CREATE TABLE Weight (entryID INTEGER, weightKg REAL, impedanceOhm REAL)',
        );
        await source.execute(
          "INSERT INTO Weight VALUES (1,70,NULL),(2,'unreadable',NULL)",
        );
      } finally {
        await source.close();
      }

      await expectLater(
        importMeasurementDatabase(path: path, targetDatabase: db),
        throwsFormatException,
      );

      expect(await PowerSyncNoteRepository(db).get(DateRange.all()), isEmpty);
    },
  );

  test(
    'a failing post-commit callback leaves a successful restore result',
    () async {
      final (db, path) = await openTempHealthDb();
      addTearDown(() async {
        await db.close();
        await File(path).delete();
      });
      final bytes = await exportHealthRows({
        'blood_pressure': [
          {'id': 'a', 'timestamp_unix_s': 123, 'sys_kpa': 16.0},
          {'id': 'b', 'timestamp_unix_s': 124, 'sys_kpa': 17.0},
        ],
      });
      final published = <String?>[];

      final count = await importMeasurementDatabase(
        bytes: bytes,
        targetDatabase: db,
        onBloodPressureImported: (record) {
          published.add(record.id);
          if (record.id == 'a') throw StateError('listener failed');
        },
      );

      expect(count, 2);
      expect(published, unorderedEquals(['a', 'b']));
      expect(
        await PowerSyncBloodPressureRepository(db).get(DateRange.all()),
        hasLength(2),
      );
    },
  );

  test(
    'restores dose records from older backups after bulk reminder deletion',
    () async {
      final opened = await openTempHealthDb();
      final db = opened.$1;
      addTearDown(() async {
        await db.close();
        await File(opened.$2).delete();
      });
      final bytes = await exportHealthRows({
        'medicines': [
          {
            'id': 'med',
            'designation': 'A',
            'default_dose_mg': 5.0,
            'dose_unit': 'mg',
          },
        ],
        'intakes': [
          {
            'id': 'first',
            'med_id': 'med',
            'timestamp_unix_s': 100,
            'dosis_mg': 5.0,
            'occurrence_id': 'morning.2026-11-30.480',
          },
          {
            'id': 'second',
            'med_id': 'med',
            'timestamp_unix_s': 100,
            'dosis_mg': 10.0,
            'occurrence_id': 'extra.2026-11-30.480',
          },
        ],
      });
      final intakes = PowerSyncMedicineIntakeRepository(db);
      Future<int> restore() =>
          importMeasurementDatabase(bytes: bytes, targetDatabase: db);
      expect(await restore(), 2);
      await restore();
      final restored = await intakes.get(DateRange.all());
      expect(restored.map((dose) => dose.dosis.mg), unorderedEquals([5, 10]));
      expect(restored.every((dose) => dose.occurrenceId == null), isTrue);
    },
  );

  test(
    'a failed backup write leaves the diary unchanged and can be retried',
    () async {
      final (db, path) = await openTempHealthDb();
      addTearDown(() async {
        await db.close();
        await File(path).delete();
      });
      final pressures = PowerSyncBloodPressureRepository(db);
      final notes = PowerSyncNoteRepository(db);
      final time = DateTimeS.fromSecondsSinceEpoch(100);
      await pressures.add(
        BloodPressureRecord(id: 'existing', time: time, sys: Pressure.kPa(17)),
      );
      final bytes = await exportHealthRows({
        'blood_pressure': [
          {'id': 'existing', 'timestamp_unix_s': 100, 'sys_kpa': 16.0},
        ],
        'notes': [
          {'id': 'note', 'timestamp_unix_s': 101, 'note': 'Imported note'},
        ],
      });
      final imported = <BloodPressureRecord>[];
      Future<int> restore() => importMeasurementDatabase(
        bytes: bytes,
        targetDatabase: db,
        onBloodPressureImported: imported.add,
      );
      observeHealthWrites(db, _RejectImportedNote());
      await expectLater(restore(), throwsStateError);
      expect(
        (await pressures.get(DateRange.all())).single.sys,
        Pressure.kPa(17),
      );
      expect(await notes.get(DateRange.all()), isEmpty);
      expect(imported, isEmpty);

      observeHealthWrites(db, null);
      expect(await restore(), 2);
      expect(imported.single.sys, Pressure.kPa(16));
      expect(
        (await pressures.get(DateRange.all())).single.sys,
        Pressure.kPa(16),
      );
      expect((await notes.get(DateRange.all())).single.note, 'Imported note');
    },
  );

  test('unknown sqlite files import zero rows and are not rewritten', () async {
    if (!await powerSyncAvailable()) return;

    final dir = Directory.systemTemp.createTempSync('janan_import_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    final junkPath = p.join(dir.path, 'notes.db');
    final junk = await openDatabase(junkPath);
    await junk.execute(
      'CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)',
    );
    await junk.insert('notes', {'id': 1, 'body': 'hello'});
    await junk.close();
    final before = File(junkPath).readAsBytesSync();

    final opened = await openTempHealthDb();
    final db = opened.$1;
    addTearDown(() async {
      await db.close();
      try {
        File(opened.$2).deleteSync();
      } catch (_) {}
    });

    final count = await importMeasurementDatabase(
      path: junkPath,
      targetDatabase: db,
    );

    expect(count, 0);
    expect(File(junkPath).readAsBytesSync(), before);
  });
}

class _RejectImportedNote implements HealthWriteObserver {
  @override
  Future<Object?> beforeWrite(SqliteWriteContext transaction) async => null;

  @override
  Future<void> afterWrite(
    SqliteWriteContext transaction,
    Object? before,
  ) async {
    final notes = await transaction.getAll(
      "SELECT id FROM notes WHERE id = 'note'",
    );
    if (notes.isNotEmpty) throw StateError('Injected note write failure');
  }
}
