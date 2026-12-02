import 'package:blood_pressure_app/features/health_tools/health_tools_schema.dart';
import 'package:powersync/powersync.dart';

/// Local-only PowerSync schema. Never synced; no `ps_crud` growth.
final schema = Schema([
  ...healthToolTables,
  Table.localOnly('nutrition_foods', [
    Column.text('data_json'),
    Column.integer('favorite'),
    Column.integer('updated_unix_s'),
    Column.integer('id_version'),
  ]),
  Table.localOnly('nutrition_meals', [
    Column.text('name'),
    Column.text('items_json'),
    Column.integer('updated_unix_s'),
  ]),
  Table.localOnly('blood_pressure', [
    Column.integer('timestamp_unix_s'),
    Column.real('sys_kpa'),
    Column.real('dia_kpa'),
    Column.integer('pul'),
    Column.text('arm'),
    Column.text('source'),
  ]),
  Table.localOnly('notes', [
    Column.integer('timestamp_unix_s'),
    Column.text('note'),
    Column.integer('color'),
  ]),
  Table.localOnly('weights', [
    Column.integer('timestamp_unix_s'),
    Column.real('weight_kg'),
    Column.real('impedance_ohm'),
  ]),
  Table.localOnly('medicines', [
    Column.text('designation'),
    Column.integer('color'),
    Column.real('default_dose_mg'),
    Column.text('dose_unit'),
    Column.integer('removed'),
  ]),
  Table.localOnly('intakes', [
    Column.text('medicine_snapshot_json'),
    Column.integer('timestamp_unix_s'),
    Column.text('med_id'),
    Column.real('dosis_mg'),
    Column.text('occurrence_id'),
  ]),
  Table.localOnly('medication_schedules', [
    Column.text('med_id'),
    Column.real('dose_amount'),
    Column.text('dose_unit'),
    Column.text('time_minutes_json'),
    Column.text('dose_timings_json'),
    Column.integer('weekdays_mask'),
    Column.text('start_date'),
    Column.text('end_date'),
    Column.integer('active'),
    Column.integer('ended'),
    Column.integer('shift_missed_doses'),
    Column.integer('due_indicator_divisor'),
  ]),
  Table.localOnly('dose_occurrences', [
    Column.text('instruction_snapshot_json'),
    Column.text('schedule_id'),
    Column.text('local_key'),
    Column.integer('scheduled_unix_s'),
    Column.text('status'),
    Column.integer('snooze_until_unix_s'),
    Column.integer('taken_at_unix_s'),
    Column.text('intake_id'),
  ]),
  Table.localOnly('ble_blacklist', [
    Column.text('kind'),
    Column.text('key'),
    Column.integer('created_unix_s'),
  ]),
]);
