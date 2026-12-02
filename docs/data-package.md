*developer documentation - users can safely ignore this*

User measurements live in `{databases}/health.db`, a PowerSync database that uses only `Table.localOnly` tables. The app never calls `connect()` and never wipes the file on schema mismatch.

Domain types and repository interfaces live in `lib/domain/`. Implementations in `lib/core/repository/` talk to PowerSync through `execute` / `getAll` / `watch`. UI reads them through generated Riverpod providers.

```mermaid
flowchart TD
  main[App ProviderScope overrides] --> dbProv[healthDatabaseProvider]
  main --> repoProv["same repo instances"]
  dbProv --> repoProv
  repoProv --> watchProv["@riverpod lists by DateRange"]
  watchProv --> ui[ConsumerWidget screens]
```

`App` overrides the repository providers with the objects it already created. `subscribe()` is a per-instance broadcast stream, so Health Connect listeners and `MedCache` only hear writes if they share those instances.

## Schema

PowerSync adds a text `id` on every table. Do not declare `id`.

- `blood_pressure`: `timestamp_unix_s`, `sys_kpa`, `dia_kpa`, `pul`
- `notes`: `timestamp_unix_s`, `note`, `color`
- `weights`: `timestamp_unix_s`, `weight_kg`, `impedance_ohm`
- `medicines`: `designation`, `color`, `default_dose_mg`, `removed`
- `intakes`: `timestamp_unix_s`, `med_id`, `dosis_mg`, optional `occurrence_id`
- `medication_schedules`: `med_id`, dose amount and unit, local time slots with per-dose timing notes, weekday mask, optional date range, active state
- `dose_occurrences`: `schedule_id`, local occurrence key, scheduled timestamp, status, optional snooze/taken timestamps, linked intake id

SI storage: pressure kPa, weight kg, medicine dose mg, timestamps in seconds.

`add` at an existing timestamp upserts that type. Same-second blood pressure, note, and intake still join as `CombinedEntry`.

Later columns: update the `Table.localOnly` definition. No wipe-and-recreate.

## Migration

As long as `{databases}/bp.db` still exists and looks like the old timestamp-hub schema, every launch upserts it into `health.db` through `LegacyBpDb`. That retries a partial copy (notes, weights, intakes, medicines) instead of skipping once any blood-pressure row is present.

Medicines copy their `removed` flag. Re-import uses `upsert` so the same designation+color+dose does not create a second row. Intakes of soft-deleted medicines still resolve.

After every table's row count meets or exceeds the legacy file, `bp.db` is renamed to `bp.legacy.db`. A mismatch leaves `bp.db` in place for the next launch. Counts use `SELECT COUNT(*)`. `DateRange.all()` is epoch through year 9999 so future-dated rows still appear in lists and delete-all.

Delete-data uses repositories / `DELETE FROM` local-only tables, not a file wipe of the live database.

## Import and export

`.db` export runs `PRAGMA wal_checkpoint(FULL)` on the open `health.db` first so the copied bytes include the WAL, then reads `{databases}/health.db`.

`.db` import opens the picked file read-only with sqflite and sniffs tables: `Timestamps` is legacy `bp.db`; a `blood_pressure` table or view is the live schema. Anything else returns 0 imported rows and is never opened with PowerSync, so a random file does not get schema written onto it.

SQLite restore commits all imported tables in one transaction. Older backups may
omit optional tables. An unreadable legacy record or malformed medication
schedule aborts the restore and rolls back earlier writes.
An older weight table without an impedance column preserves any local impedance
at the matching timestamp.

Medication backups restore catalog medicines, reminders, dose occurrences,
intakes, and Bluetooth exclusions. Restore remaps catalog references when an
equivalent medicine exists and revives equivalent soft-deleted medicines when
the backup entry is active. Stable intake IDs survive edits and reminder
deletion, so merging linked and detached copies preserves one intake. A known
completed occurrence can reclaim its detached intake. An intake already linked
to another occurrence stays with that occurrence. If an existing Skipped
outcome conflicts with a restored intake, restore keeps the intake as a
standalone diary entry. Pending and snoozed doses
resolve their configured clock times in the destination time zone. Completed
outcomes keep their recorded timestamps, suppress the alarm on their planned
day, and win over stale pending backups.

The app and launcher widget serialize medication alarm and widget publication
through a separate local SQLite lock. The diary writer remains available during
platform calls. Each rebuild reads schedules and saved outcomes together after
acquiring the lock. Active snoozes stay in that plan across midnight, and the
scheduler only emits clock alarms for dates covered by the plan. The lock
contains no diary data and is excluded from backups.

On Android, a device time-zone change rebuilds pending medication alarms and
the launcher widget from the saved local schedule, even while the app is closed.
Active snooze deadlines remain tied to the instant selected before travel.

Intakes store a medicine-description snapshot, including their recorded unit.
Completed occurrences store their dose-instruction snapshot. Catalog and
reminder edits cannot reinterpret these historical values. Older rows without
snapshots are frozen before the shared description or instruction changes;
values overwritten before snapshots existed cannot be reconstructed.
