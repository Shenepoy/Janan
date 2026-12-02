import 'dart:async';
import 'dart:io';

import 'package:blood_pressure_app/core/repository/powersync_bodyweight_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_blood_pressure_repository.dart';
import 'package:blood_pressure_app/features/health_connect/bp_sync_model.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/features/health_connect/weight_sync_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:health/health.dart';

import 'powersync_probe.dart';

void main() {
  for (final (weight, duringPermission) in [
    (true, false),
    (false, false),
    (true, true),
    (false, true),
  ]) {
    test(
      'preserves a local ${weight ? "weight" : "pressure"} edit while Health Connect ${duringPermission ? "checks permission" : "reads history"}',
      () async {
        final (db, path) = await openTempHealthDb();
        addTearDown(() async {
          await db.close();
          await File(path).delete();
        });
        final at = DateTimeS.fromSecondsSinceEpoch(
          DateTime.now().secondsSinceEpoch - 3600,
        );
        final started = Completer<void>();
        final release = Completer<void>();
        Future<void> pause() {
          started.complete();
          return release.future;
        }

        final health = _WeightHealth(
          at,
          beforeRead: duringPermission ? null : pause,
          beforePermission: duringPermission ? pause : null,
        );
        if (weight) {
          final repo = PowerSyncBodyweightRepository(db);
          final old = BodyweightRecord(
            id: 'scale',
            time: at,
            weight: Weight.kg(70),
          );
          await repo.add(old);
          final model = WeightSyncModel(weightRepo: repo, health: health);
          addTearDown(model.dispose);
          final syncing = model.sync();
          await started.future;
          await repo.add(old.copyWith(weight: Weight.kg(68)));
          release.complete();
          await syncing;
          expect((await repo.get(DateRange.all())).single.weight.kg, 68);
        } else {
          final repo = PowerSyncBloodPressureRepository(db);
          final old = BloodPressureRecord(
            id: 'cuff',
            time: at,
            sys: Pressure.mmHg(130),
            dia: Pressure.mmHg(82),
          );
          await repo.add(old);
          final model = BPSyncModel(bpRepo: repo, health: health);
          addTearDown(model.dispose);
          final syncing = model.sync();
          await started.future;
          await repo.add(
            old.copyWith(sys: Pressure.mmHg(118), dia: Pressure.mmHg(76)),
          );
          release.complete();
          await syncing;
          final saved = (await repo.get(DateRange.all())).single;
          expect((saved.sys!.mmHg, saved.dia!.mmHg), (118, 76));
        }
      },
    );
  }

  test('Health Connect preserves impedance recorded during sync', () async {
    final (db, path) = await openTempHealthDb();
    addTearDown(() async {
      await db.close();
      await File(path).delete();
    });
    final repo = _InterleavedScaleUpdate(db);
    final at = DateTimeS.fromSecondsSinceEpoch(
      DateTime.now().secondsSinceEpoch - 3600,
    );
    await repo.add(
      BodyweightRecord(id: 'scale', time: at, weight: Weight.kg(70)),
    );
    final model = WeightSyncModel(weightRepo: repo, health: _WeightHealth(at));
    addTearDown(model.dispose);

    await model.sync();

    final synced = (await repo.get(DateRange.all())).single;
    expect(synced.weight.kg, 71);
    expect(synced.impedanceOhm, 500);
  });

  test(
    'inbound history keeps a weight edited after the local snapshot',
    () async {
      final (db, path) = await openTempHealthDb();
      addTearDown(() async {
        await db.close();
        await File(path).delete();
      });
      final repo = _InterleavedScaleUpdate(db, editedWeight: Weight.kg(68));
      final at = DateTimeS.fromSecondsSinceEpoch(
        DateTime.now().secondsSinceEpoch - 3600,
      );
      await repo.add(
        BodyweightRecord(id: 'scale', time: at, weight: Weight.kg(70)),
      );
      final model = WeightSyncModel(
        weightRepo: repo,
        health: _WeightHealth(at),
      );
      addTearDown(model.dispose);

      await model.sync();

      final synced = (await repo.get(DateRange.all())).single;
      expect(synced.weight.kg, 68);
      expect(synced.impedanceOhm, 500);
    },
  );

  test(
    'Health Connect merges into the weight re-entered during sync',
    () async {
      final (db, path) = await openTempHealthDb();
      addTearDown(() async {
        await db.close();
        await File(path).delete();
      });
      final repo = _InterleavedScaleUpdate(db, replaceRecord: true);
      final at = DateTimeS.fromSecondsSinceEpoch(
        DateTime.now().secondsSinceEpoch - 3600,
      );
      await repo.add(
        BodyweightRecord(id: 'scale', time: at, weight: Weight.kg(70)),
      );
      final model = WeightSyncModel(
        weightRepo: repo,
        health: _WeightHealth(at),
      );
      addTearDown(model.dispose);
      await model.sync();

      final synced = (await repo.get(DateRange.all())).single;
      expect(synced.id, 'replacement');
      expect(synced.weight.kg, 71);
      expect(synced.impedanceOhm, 500);
    },
  );

  test(
    'Health Connect updates a matching weight without erasing scale impedance',
    () async {
      final (db, path) = await openTempHealthDb();
      addTearDown(() async {
        await db.close();
        await File(path).delete();
      });
      final repo = PowerSyncBodyweightRepository(db);
      final at = DateTimeS.fromSecondsSinceEpoch(
        DateTime.now().secondsSinceEpoch - 3600,
      );
      await repo.add(
        BodyweightRecord(
          id: 'scale',
          time: at,
          weight: Weight.kg(70),
          impedanceOhm: 480,
        ),
      );
      final health = _WeightHealth(at);
      final model = WeightSyncModel(weightRepo: repo, health: health);
      addTearDown(model.dispose);

      await model.sync();

      final synced = (await repo.get(DateRange.all())).single;
      expect(synced.id, 'scale');
      expect(synced.weight.kg, 71);
      expect(synced.impedanceOhm, 480);
    },
  );
}

class _WeightHealth implements Health {
  _WeightHealth(this.at, {this.beforeRead, this.beforePermission});
  final DateTime at;
  final Future<void> Function()? beforeRead;
  final Future<void> Function()? beforePermission;

  @override
  Future<bool?> hasPermissions(
    List<HealthDataType> types, {
    List<HealthDataAccess>? permissions,
  }) async {
    await beforePermission?.call();
    return true;
  }

  @override
  Future<bool> isHealthDataHistoryAuthorized() async => true;

  @override
  Future<List<HealthDataPoint>> getHealthDataFromTypes({
    required List<HealthDataType> types,
    Map<HealthDataType, HealthDataUnit>? preferredUnits,
    required DateTime startTime,
    required DateTime endTime,
    List<RecordingMethod> recordingMethodsToFilter = const [],
  }) async {
    await beforeRead?.call();
    return [
      for (final type in types)
        HealthDataPoint(
          uuid: 'fixture',
          value: NumericHealthValue(
            numericValue: switch (type) {
              HealthDataType.WEIGHT => 71,
              HealthDataType.BLOOD_PRESSURE_SYSTOLIC => 130,
              _ => 82,
            },
          ),
          type: type,
          unit: type == HealthDataType.WEIGHT
              ? HealthDataUnit.KILOGRAM
              : HealthDataUnit.MILLIMETER_OF_MERCURY,
          dateFrom: at,
          dateTo: at,
          sourcePlatform: HealthPlatformType.googleHealthConnect,
          sourceDeviceId: 'device',
          sourceId: 'source',
          sourceName: 'Source',
        ),
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InterleavedScaleUpdate extends PowerSyncBodyweightRepository {
  _InterleavedScaleUpdate(
    super.db, {
    this.replaceRecord = false,
    this.editedWeight,
  });

  final bool replaceRecord;
  final Weight? editedWeight;

  var _interleave = true;

  @override
  Future<List<BodyweightRecord>> get(DateRange range) async {
    final snapshot = await super.get(range);
    if (_interleave) {
      _interleave = false;
      final old = snapshot.single;
      if (replaceRecord) await super.remove(old);
      await super.add(
        old.copyWith(
          id: replaceRecord ? 'replacement' : old.id,
          impedanceOhm: 500,
          weight: editedWeight,
        ),
      );
    }
    return snapshot;
  }
}
