import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/features/health_connect/sync_model.dart';
import 'package:blood_pressure_app/logging.dart';
import 'package:health/health.dart';

class BPSyncModel extends SyncModel with Loggable {
  BPSyncModel({
    required this.bpRepo,
    required this.health,
    this.onSynchronized,
    this.hasPendingLocalWrite,
    this.canContinue,
  });

  final BloodPressureRepository bpRepo;
  final Health health;
  final void Function(BloodPressureRecord)? onSynchronized;
  final bool Function()? canContinue;
  final bool Function(int timestamp)? hasPendingLocalWrite;

  bool _syncing = false;
  @override
  bool get syncing => _syncing;

  int _progress = 0;
  @override
  double get progress => _progress / 7;

  @override
  Future<void> sync() async {
    if (_syncing) return;
    _syncing = true;
    _progress = 0;
    notifyListeners();

    try {
      // Snapshot before any platform wait so edits during authorization
      // are still visible to the repository's guarded merge.
      final now = DateTime.now();
      final fullHistoryStart = DateTime(0);
      final localSnapshot = await bpRepo.get(
        DateRange(start: fullHistoryStart, end: now),
      );
      if (canContinue?.call() == false) return;
      final granted = await health.requestPermissionsIfMissing([
        HealthDataType.BLOOD_PRESSURE_SYSTOLIC,
        HealthDataType.BLOOD_PRESSURE_DIASTOLIC,
      ]);
      if (canContinue?.call() == false) return;
      if (!granted) throw StateError('Health data permission was not granted');
      DateTime start = now.subtract(Duration(days: 30));
      if (await health.isHealthDataHistoryAuthorized() ||
          await health.requestHealthDataHistoryAuthorization()) {
        start = fullHistoryStart;
      }
      if (canContinue?.call() == false) return;
      _progress += 1;
      notifyListeners();

      final firstSecond = start.secondsSinceEpoch;
      final appData = {
        for (final record in localSnapshot)
          if (record.time.secondsSinceEpoch >= firstSecond)
            record.time.secondsSinceEpoch: record,
      };
      _progress += 1;
      notifyListeners();
      if (canContinue?.call() == false) return;

      final healthConnectData = await health
          .getHealthDataFromTypes(
            types: [
              HealthDataType.BLOOD_PRESSURE_SYSTOLIC,
              HealthDataType.BLOOD_PRESSURE_DIASTOLIC,
            ],
            startTime: start,
            endTime: now,
          )
          .then((dataList) {
            final records = <String, BloodPressureRecord>{};
            for (final x in dataList) {
              final partialRecord = records[x.uuid];
              assert(
                partialRecord == null ||
                    partialRecord.time.secondsSinceEpoch ==
                        x.dateFrom.secondsSinceEpoch,
              );
              if (x.type == HealthDataType.BLOOD_PRESSURE_SYSTOLIC) {
                final newSys = (x.value as NumericHealthValue).numericValue
                    .toInt();
                records[x.uuid] = BloodPressureRecord(
                  time: DateTimeS.fromSecondsSinceEpoch(
                    x.dateFrom.secondsSinceEpoch,
                  ),
                  sys: Pressure.mmHg(newSys),
                  dia: partialRecord?.dia,
                  source: BloodPressureRecordSource.healthConnect,
                );
              } else if (x.type == HealthDataType.BLOOD_PRESSURE_DIASTOLIC) {
                final newDia = (x.value as NumericHealthValue).numericValue
                    .toInt();
                records[x.uuid] = BloodPressureRecord(
                  time: DateTimeS.fromSecondsSinceEpoch(
                    x.dateFrom.secondsSinceEpoch,
                  ),
                  sys: partialRecord?.sys,
                  dia: Pressure.mmHg(newDia),
                  source: BloodPressureRecordSource.healthConnect,
                );
              } else {
                assert(false);
              }
            }
            return {
              for (final x in records.values) x.time.secondsSinceEpoch: x,
            };
          });
      _progress += 1;
      notifyListeners();

      // Detect records only on device, or with new value
      final healthConnectOnlyData = [
        for (final x in healthConnectData.values)
          if (appData[x.time.secondsSinceEpoch]?.sys != x.sys ||
              appData[x.time.secondsSinceEpoch]?.dia != x.dia)
            BloodPressureRecord(
              time: x.time,
              sys: x.sys,
              dia: x.dia,
              pul: appData[x.time.secondsSinceEpoch]?.pul,
              arm: appData[x.time.secondsSinceEpoch]?.arm,
              source: appData[x.time.secondsSinceEpoch]?.source ?? x.source,
            ),
      ];
      _progress += 1;
      notifyListeners();

      // Detect records only in app
      final appOnlyData = [
        for (final x in appData.values)
          if (!healthConnectData.containsKey(x.time.secondsSinceEpoch)) x,
      ];
      _progress += 1;
      notifyListeners();

      for (final record in healthConnectOnlyData) {
        if (canContinue?.call() == false) return;
        final timestamp = record.time.secondsSinceEpoch;
        if (hasPendingLocalWrite?.call(timestamp) == true) continue;
        await bpRepo.mergeExternalPressure(
          record,
          expected: appData[timestamp],
        );
      }
      _progress += 1;
      notifyListeners();

      for (final record in appOnlyData) {
        if (canContinue?.call() == false) return;
        if (record.sys == null || record.dia == null) {
          logInfo('Skip syncing incomplete BP record');
          continue;
        }
        final current = await currentHealthRecord(
          bpRepo,
          record.time.secondsSinceEpoch,
          (pressure) =>
              pressure.id == record.id &&
              pressure.sys == record.sys &&
              pressure.dia == record.dia,
        );
        if (canContinue?.call() == false) return;
        if (current == null) continue;
        final written = await health.writeBloodPressure(
          systolic: record.sys!.mmHg,
          diastolic: record.dia!.mmHg,
          startTime: record.time,
        );
        if (!written) throw StateError('Health data write failed');
        onSynchronized?.call(record);
      }
      _progress += 1;
    } finally {
      _syncing = false;
      notifyListeners();
    }
  }
}
