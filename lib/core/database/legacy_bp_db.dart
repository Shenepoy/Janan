import 'package:blood_pressure_app/core/database/backup_reader.dart'
    show BackupQuery;
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:sqflite/sqflite.dart';

/// Read-only access to the old `health_data_store` `bp.db` schema.
class LegacyBpDb {
  LegacyBpDb(Database database) : _query = database.rawQuery;
  LegacyBpDb.fromQuery(this._query);

  final BackupQuery _query;

  static Future<bool> looksLikeLegacy(Database db) =>
      looksLikeLegacyQuery(db.rawQuery);

  static Future<bool> looksLikeLegacyQuery(BackupQuery query) async {
    final tables = await query(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='Timestamps'",
    );
    return tables.isNotEmpty;
  }

  Future<Set<String>> _columns(String table) async => {
    for (final row in await _query('PRAGMA table_info($table)'))
      row['name'] as String,
  };

  Future<List<BloodPressureRecord>> bloodPressure() async {
    const tables = {'Systolic': 'sys', 'Diastolic': 'dia', 'Pulse': 'pul'};
    final present = <String>{};
    for (final MapEntry(key: table, value: field) in tables.entries) {
      if ((await _columns(table)).isEmpty) continue;
      present.add(table);
      final orphan = await _query(
        'SELECT 1 FROM $table AS value '
        'LEFT JOIN Timestamps AS t ON t.entryID = value.entryID '
        'WHERE value.$field IS NOT NULL AND t.entryID IS NULL LIMIT 1',
      );
      if (orphan.isNotEmpty) {
        throw FormatException('Legacy $table record has no timestamp');
      }
    }
    if (present.isEmpty) return [];
    final fields = [
      for (final entry in tables.entries)
        if (present.contains(entry.key))
          '${entry.key}.${entry.value}'
        else
          'NULL AS ${entry.value}',
    ];
    final joins = [
      for (final table in present)
        'LEFT JOIN $table ON t.entryID = $table.entryID',
    ];
    final results = await _query(
      'SELECT t.timestampUnixS, ${fields.join(', ')} '
      'FROM Timestamps AS t ${joins.join(' ')}',
    );
    final records = <BloodPressureRecord>[];
    for (final row in results) {
      final sys = _numeric(row['sys'], 'Systolic.sys');
      final dia = _numeric(row['dia'], 'Diastolic.dia');
      final pul = _numeric(row['pul'], 'Pulse.pul');
      if (sys == null && dia == null && pul == null) continue;
      records.add(
        BloodPressureRecord(
          time: _time(row['timestampUnixS']),
          sys: sys == null ? null : Pressure.kPa(sys.toDouble()),
          dia: dia == null ? null : Pressure.kPa(dia.toDouble()),
          pul: pul?.toInt(),
          source: BloodPressureRecordSource.unknown,
        ),
      );
    }
    return records;
  }

  Future<List<Note>> notes() async {
    if ((await _columns('Notes')).isEmpty) return [];
    final rows = await _query(
      'SELECT t.timestampUnixS, n.note, n.color '
      'FROM Notes AS n LEFT JOIN Timestamps AS t ON t.entryID = n.entryID '
      'WHERE n.note IS NOT NULL OR n.color IS NOT NULL',
    );
    return [
      for (final row in rows)
        Note(
          time: _time(row['timestampUnixS']),
          note: row['note'] as String?,
          color: row['color'] as int?,
        ),
    ];
  }

  /// Whether this backup can distinguish an empty impedance from missing data.
  Future<bool> hasWeightImpedance() async =>
      (await _columns('Weight')).contains('impedanceOhm');

  Future<List<BodyweightRecord>> weights() async {
    final columns = await _columns('Weight');
    if (columns.isEmpty) return [];
    final rows = await _query(
      'SELECT t.timestampUnixS, w.weightKg, '
      "${columns.contains('impedanceOhm') ? 'w.impedanceOhm' : 'NULL AS impedanceOhm'} "
      'FROM Weight AS w LEFT JOIN Timestamps AS t ON t.entryID = w.entryID',
    );
    return [
      for (final row in rows)
        BodyweightRecord(
          time: _time(row['timestampUnixS']),
          weight: Weight.kg(
            (_numeric(row['weightKg'], 'Weight.weightKg') ??
                    (throw const FormatException('Missing legacy weight')))
                .toDouble(),
          ),
          impedanceOhm: _numeric(
            row['impedanceOhm'],
            'Weight.impedanceOhm',
          )?.toDouble(),
        ),
    ];
  }

  Future<List<Medicine>> medicines({bool includeRemoved = true}) async => [
    for (final row in await medicineRows())
      if (includeRemoved || !row.removed) row.medicine,
  ];

  Future<List<({Medicine medicine, bool removed})>> medicineRows() async {
    final columns = await _columns('Medicine');
    if (columns.isEmpty) return [];
    final rows = await _query(
      'SELECT designation, defaultDose, color, '
      "${columns.contains('removed') ? 'removed' : '0 AS removed'} FROM Medicine",
    );
    return [
      for (final row in rows)
        (
          medicine: _medicine(row),
          removed: row['removed'] == 1 || row['removed'] == true,
        ),
    ];
  }

  static Future<bool> looksLikeHealth(Database db) =>
      looksLikeHealthQuery(db.rawQuery);

  static Future<bool> looksLikeHealthQuery(BackupQuery query) async {
    final tables = await query(
      "SELECT name FROM sqlite_master WHERE name='blood_pressure'",
    );
    return tables.isNotEmpty;
  }

  Future<List<MedicineIntake>> intakes() async {
    if ((await _columns('Intake')).isEmpty) return [];
    final rows = await _query(
      'SELECT t.timestampUnixS, i.dosis, m.defaultDose, m.designation, m.color '
      'FROM Intake AS i '
      'LEFT JOIN Timestamps AS t ON t.entryID = i.entryID '
      'LEFT JOIN Medicine AS m ON m.medID = i.medID '
      'WHERE i.dosis IS NOT NULL',
    );
    return [
      for (final row in rows)
        if (row['timestampUnixS'] == null || row['designation'] == null)
          throw const FormatException(
            'Legacy intake has no timestamp or medicine',
          )
        else
          MedicineIntake(
            time: _time(row['timestampUnixS']),
            dosis: Weight.mg(
              _numeric(row['dosis'], 'Intake.dosis')!.toDouble(),
            ),
            medicine: _medicine(row),
          ),
    ];
  }

  Future<({int bp, int notes, int weights, int medicines, int intakes})>
  counts() async => (
    bp: (await bloodPressure()).length,
    notes: (await notes()).length,
    weights: (await weights()).length,
    medicines: (await medicines()).length,
    intakes: (await intakes()).length,
  );

  DateTime _time(Object? value) {
    if (value is! int) throw const FormatException('Invalid legacy timestamp');
    return DateTimeS.fromSecondsSinceEpoch(value);
  }

  Medicine _medicine(Map<String, Object?> row) {
    final amount = _numeric(row['defaultDose'], 'Medicine.defaultDose');
    return Medicine(
      designation: row['designation'] as String,
      dosis: amount == null ? null : Weight.mg(amount.toDouble()),
      color: row['color'] as int?,
    );
  }

  num? _numeric(Object? value, String field) {
    if (value == null) return null;
    if (value is num && value.isFinite) return value;
    throw FormatException('Invalid legacy numeric field $field');
  }
}
