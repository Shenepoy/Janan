import 'package:blood_pressure_app/domain/medication_schedule.dart';
import 'package:sqlite_async/sqlite_async.dart';

/// Older releases built the ID from the normalized time but stored the
/// configured minute in local_key. Keep that original identity on restore.
String storedMedicationDoseId(String id, String scheduleId, Object? localKey) {
  if (localKey is! String ||
      id == '$scheduleId.${localKey.replaceFirst('/', '.')}') {
    return id;
  }
  final slot = parseMedicationDoseOccurrenceId(id);
  if (slot == null || slot.scheduleId != scheduleId) return id;

  final idPrefix = id.substring(0, id.lastIndexOf('.'));
  final key = localKey.split('/');
  if (key.length != 2 || idPrefix != '$scheduleId.${key.first}') return id;
  final minute = int.tryParse(key.last);
  if (minute == null || minute < 0 || minute >= 1440) return id;
  return '$idPrefix.$minute';
}

/// Moves legacy spring-forward rows and their linked intakes to the saved slot.
Future<void> repairMedicationDoseIds(
  SqliteWriteContext tx, {
  String? dayKey,
}) async {
  final legacyRows = await tx.getAll(
    'SELECT * FROM dose_occurrences WHERE local_key LIKE ? '
    "AND id != schedule_id || '.' || replace(local_key, '/', '.')",
    [if (dayKey == null) '%' else '$dayKey/%'],
  );
  for (final row in legacyRows) {
    final oldId = row['id'] as String;
    final id = storedMedicationDoseId(
      oldId,
      row['schedule_id'] as String,
      row['local_key'],
    );
    if (oldId == id) continue;

    final existing = await tx.getOptional(
      'SELECT status FROM dose_occurrences WHERE id = ?',
      [id],
    );
    const completed = {'taken', 'skipped'};
    final useLegacy =
        existing == null ||
        (!completed.contains(existing['status']) &&
            completed.contains(row['status'])) ||
        (existing['status'] == 'pending' && row['status'] == 'snoozed');
    if (useLegacy) {
      final columns = row.keys.where((key) => key != 'id');
      await tx.execute(
        'INSERT OR REPLACE INTO dose_occurrences (id, ${columns.join(', ')}) '
        'VALUES (${List.filled(row.length, '?').join(', ')})',
        [id, ...columns.map((key) => row[key])],
      );
    }
    await tx.execute(
      'UPDATE intakes SET occurrence_id = ? WHERE occurrence_id = ?',
      [if (useLegacy) id else null, oldId],
    );
    await tx.execute('DELETE FROM dose_occurrences WHERE id = ?', [oldId]);
  }
}
