import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/features/health_connect/sync_model.dart';
import 'package:health/health.dart';

class WeightSyncModel extends SyncModel {
  WeightSyncModel({
    required this.weightRepo,
    required this.health,
    this.onSynchronized,
    this.hasPendingLocalWrite,
    this.canContinue,
  });

  final BodyweightRepository weightRepo;
  final Health health;
  final void Function(BodyweightRecord)? onSynchronized;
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
    // performance: We load all data into memory at once; this might is fine
    // since there are not that many records. Measuring every day fpr 100 years
    // will yield 36525 records, or about 500 kB. 30 days would yield ~ 1 kB.

    _syncing = true;
    _progress = 0;
    notifyListeners();

    try {
      // Snapshot before any platform wait so edits during authorization
      // are still visible to the repository's guarded merge.
      final now = DateTime.now();
      final fullHistoryStart = DateTime(0);
      final localSnapshot = await weightRepo.get(
        DateRange(start: fullHistoryStart, end: now),
      );
      if (canContinue?.call() == false) return;
      final granted = await health.requestPermissionsIfMissing([
        HealthDataType.WEIGHT,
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
            types: [HealthDataType.WEIGHT],
            startTime: start,
            endTime: now,
          )
          .then(
            (dataList) => {
              for (final x in dataList)
                x.dateFrom.secondsSinceEpoch: BodyweightRecord(
                  time: DateTimeS.fromSecondsSinceEpoch(
                    x.dateFrom.secondsSinceEpoch,
                  ),
                  weight: Weight.kg(
                    (x.value as NumericHealthValue).numericValue.toDouble(),
                  ),
                ),
            },
          );
      _progress += 1;
      notifyListeners();

      // Detect records only on device, or with new value
      final healthConnectUpdates = [
        for (final incoming in healthConnectData.values)
          if (appData[incoming.time.secondsSinceEpoch]?.weight !=
              incoming.weight)
            incoming,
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

      for (final record in healthConnectUpdates) {
        if (canContinue?.call() == false) return;
        final timestamp = record.time.secondsSinceEpoch;
        if (hasPendingLocalWrite?.call(timestamp) == true) continue;
        await weightRepo.mergeExternalWeight(
          record,
          expected: appData[timestamp],
        );
      }
      _progress += 1;
      notifyListeners();

      for (final record in appOnlyData) {
        if (canContinue?.call() == false) return;
        final current = await currentHealthRecord(
          weightRepo,
          record.time.secondsSinceEpoch,
          (weight) => weight.id == record.id && weight.weight == record.weight,
        );
        if (canContinue?.call() == false) return;
        if (current == null) continue;
        final written = await health.writeHealthData(
          type: HealthDataType.WEIGHT,
          value: record.weight.kg,
          startTime: record.time,
          recordingMethod: RecordingMethod.manual,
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
