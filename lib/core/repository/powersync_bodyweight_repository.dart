import 'dart:async';

import 'package:blood_pressure_app/core/database/health_write.dart';
import 'package:blood_pressure_app/core/repository/observe_repository.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:sqlite_async/sqlite_async.dart';
import 'package:uuid/uuid.dart';

/// PowerSync implementation of [BodyweightRepository].
class PowerSyncBodyweightRepository extends BodyweightRepository {
  PowerSyncBodyweightRepository(this._db);

  final SqliteWriteContext _db;
  final _uuid = const Uuid();
  final _controller = StreamController<BodyweightRecord?>.broadcast();

  @override
  Future<void> add(BodyweightRecord record) =>
      _writeWeight(record, preserveImpedance: false);

  @override
  Future<void> mergeExternalWeight(
    BodyweightRecord record, {
    required BodyweightRecord? expected,
  }) => _writeWeight(
    record,
    preserveImpedance: true,
    matchesSnapshot: (row) => row?['weight_kg'] == expected?.weight.kg,
  );

  /// An older backup without an impedance column cannot erase local readings.
  Future<void> restoreLegacyWeight(
    BodyweightRecord record, {
    required bool hasImpedance,
  }) => _writeWeight(record, preserveImpedance: !hasImpedance);

  Future<void> _writeWeight(
    BodyweightRecord record, {
    required bool preserveImpedance,
    bool Function(Map<String, Object?>?)? matchesSnapshot,
  }) async {
    final changed = await writeHealthTransaction(_db, (tx) async {
      final timeSec = record.time.secondsSinceEpoch;
      final id = preserveImpedance ? null : record.id;
      final existing = await tx.getAll(
        id == null
            ? 'SELECT id, weight_kg FROM weights WHERE timestamp_unix_s = ?'
            : 'SELECT id, weight_kg FROM weights WHERE id = ?',
        [id ?? timeSec],
      );
      if (matchesSnapshot != null && !matchesSnapshot(existing.firstOrNull)) {
        return false;
      }
      if (existing.isEmpty) {
        await tx.execute(
          'INSERT INTO weights (id, timestamp_unix_s, weight_kg, impedance_ohm) '
          'VALUES (?, ?, ?, ?)',
          [id ?? _uuid.v4(), timeSec, record.weight.kg, record.impedanceOhm],
        );
      } else {
        await tx.execute(
          'UPDATE weights SET weight_kg = ?, timestamp_unix_s = ?'
          '${preserveImpedance ? '' : ', impedance_ohm = ?'} WHERE id = ?',
          [
            record.weight.kg,
            timeSec,
            if (!preserveImpedance) record.impedanceOhm,
            existing.first['id'],
          ],
        );
      }
      return true;
    });
    // A device import must not be echoed back to the same integration.
    if (changed) _controller.add(preserveImpedance ? null : record);
  }

  @override
  Future<List<BodyweightRecord>> get(DateRange range) async {
    final results = await _db.getAll(
      'SELECT id, timestamp_unix_s, weight_kg, impedance_ohm FROM weights '
      'WHERE timestamp_unix_s BETWEEN ? AND ?',
      [range.startStamp, range.endStamp],
    );
    return [
      for (final r in results)
        BodyweightRecord(
          id: r['id'] as String,
          time: DateTimeS.fromSecondsSinceEpoch(r['timestamp_unix_s'] as int),
          weight: Weight.kg((r['weight_kg'] as num).toDouble()),
          impedanceOhm: (r['impedance_ohm'] as num?)?.toDouble(),
        ),
    ];
  }

  @override
  Future<void> remove(BodyweightRecord record) async {
    await writeHealthTransaction(_db, (tx) async {
      await tx.execute(
        record.id == null
            ? 'DELETE FROM weights WHERE timestamp_unix_s = ?'
            : 'DELETE FROM weights WHERE id = ?',
        [record.id ?? record.time.secondsSinceEpoch],
      );
    });
    _controller.add(null);
  }

  /// Publishes a committed write performed by the entry transaction coordinator.
  @override
  void notifyExternalWrite([BodyweightRecord? record]) =>
      _controller.add(record);

  @override
  Stream<BodyweightRecord?> subscribe() =>
      observeRepository(_db, 'weights', _controller.stream);
}
