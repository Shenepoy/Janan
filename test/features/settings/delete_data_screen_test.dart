import 'dart:io';

import 'package:blood_pressure_app/core/database/boot_health_store.dart';
import 'package:blood_pressure_app/core/database/database_providers.dart';
import 'package:blood_pressure_app/core/database/db_export.dart';
import 'package:blood_pressure_app/core/database/db_import.dart';
import 'package:blood_pressure_app/core/repository/powersync_medication_schedule_repository.dart';
import 'package:blood_pressure_app/core/repository/repository_providers.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/features/settings/delete_data_screen.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../core/powersync_probe.dart';
import '../../util.dart';

Future<BootHealthStore> _openStore() async {
  final (db, path) = await openTempHealthDb();
  addTearDown(() async {
    await db.close();
    await File(path).delete();
  });
  return BootHealthStore.open(database: db);
}

void main() {
  testWidgets(
    'bulk reminder deletion preserves recorded doses in a restorable backup',
    (tester) async {
      final source = (await tester.runAsync(_openStore))!;
      final target = (await tester.runAsync(_openStore))!;
      final schedules = PowerSyncMedicationScheduleRepository(
        source.database,
        source.intakeRepo,
      );
      final today = DateTime.now();
      const medicine = Medicine(designation: 'A');
      await tester.runAsync(() async {
        await source.medRepo.add(medicine);
        await schedules.save(
          MedicationSchedule(
            medicineId: '',
            medicine: medicine,
            doseAmount: 5,
            doseUnit: MedicationUnit.mg,
            timeMinutes: [480],
            weekdays: const {1, 2, 3, 4, 5, 6, 7},
          ),
        );
        final dose = (await schedules.getOccurrences(today)).single;
        await schedules.setOccurrenceStatus(dose, 'taken');
      });

      await pumpApp(
        tester,
        await materialApp(
          const DeleteDataScreen(),
          overrides: [
            healthDatabaseProvider.overrideWithValue(source.database),
            medicationScheduleRepositoryProvider.overrideWithValue(schedules),
          ],
        ),
      );
      final delete = find.text('Delete all medicine reminders');
      await tester.ensureVisible(delete);
      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('safaeh_confirm')));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        });
        if (find.text('Entry deleted.').evaluate().isNotEmpty) break;
      }

      expect(await tester.runAsync(schedules.getAll), isEmpty);
      final intake = (await tester.runAsync(
        () => source.intakeRepo.get(DateRange.all()),
      ))!.single;
      expect(intake.occurrenceId, isNull);
      await tester.runAsync(() async {
        final bytes = await exportHealthDatabase(source.database);
        expect(
          await importMeasurementDatabase(
            bytes: bytes,
            targetDatabase: target.database,
          ),
          1,
        );
        final restored = (await target.intakeRepo.get(DateRange.all())).single;
        expect(restored.dosis, Weight.mg(5));
        expect(restored.occurrenceId, isNull);
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
