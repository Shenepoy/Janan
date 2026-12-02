import 'dart:async';
import 'dart:io';

import 'package:blood_pressure_app/core/database/db_export.dart';
import 'package:blood_pressure_app/core/database/db_import.dart';
import 'package:blood_pressure_app/core/database/powersync_schema.dart';

import 'package:blood_pressure_app/core/repository/powersync_medication_schedule_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_intake_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_repository.dart';
import 'package:blood_pressure_app/core/repository/repository_providers.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/core/repository/powersync_bodyweight_repository.dart';
import 'package:blood_pressure_app/features/medications/medication_dose_alarms.dart';
import 'package:blood_pressure_app/features/medications/medication_reminder_plan.dart';
import 'package:blood_pressure_app/features/medications/medication_reminder_runtime.dart';
import 'package:blood_pressure_app/features/medications/medication_reminders_screens.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_settings_framework/flutter_settings_framework.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:blood_pressure_app/features/settings/app_settings.dart';
import 'package:powersync/powersync.dart';
import 'package:safaeh/safaeh.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../util.dart';
import 'powersync_probe.dart';

void main() {
  late PowerSyncDatabase db;
  late String dbPath;
  late PowerSyncMedicineRepository medicines;
  late PowerSyncMedicineIntakeRepository intakes;
  late PowerSyncMedicationScheduleRepository schedules;
  final medicine = Medicine(designation: 'A', dosis: Weight.mg(5));
  final day = DateTime(2026, 3, 29);

  setUp(() async {
    final opened = await openTempHealthDb();
    (db, dbPath) = opened;
    addTearDown(() async {
      await db.close();
      final file = File(opened.$2);
      if (file.existsSync()) file.deleteSync();
    });
    medicines = PowerSyncMedicineRepository(db);
    intakes = PowerSyncMedicineIntakeRepository(db);
    schedules = PowerSyncMedicationScheduleRepository(db, intakes);
    await medicines.add(medicine);
  });

  Future<MedicationSchedule> create({List<int> times = const [480, 1200]}) =>
      schedules.save(
        MedicationSchedule(
          medicineId: '',
          medicine: medicine,
          doseAmount: 5,
          doseUnit: MedicationUnit.mg,
          timeMinutes: times,
          weekdays: const {1, 2, 3, 4, 5, 6, 7},
        ),
      );

  test('restoring a later taken backup after an earlier skipped backup keeps the intake', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await create(times: [480]);
    final occurrence = (await schedules.getOccurrences(day)).single;
    await schedules.setOccurrenceStatus(occurrence, 'skipped');
    final skippedBackup = await exportHealthDatabase(db);
    await schedules.setOccurrenceStatus(occurrence, 'taken', takenAt: day);
    expect(
      (await intakes.get(DateRange.all())).single.occurrenceId,
      occurrence.id,
    );
    final takenBackup = await exportHealthDatabase(db);
    final (target, path) = await openTempHealthDb();
    addTearDown(() async {
      await target.close();
      await File(path).delete();
    });
    await importMeasurementDatabase(
      bytes: skippedBackup,
      targetDatabase: target,
    );
    await importMeasurementDatabase(bytes: takenBackup, targetDatabase: target);
    final restored = await PowerSyncMedicineIntakeRepository(target)
        .get(DateRange.all());
    expect(restored.single.dosis.mg, 5);
    expect(restored.single.occurrenceId, isNull);
  });

  test('desktop startup skips the native alarm horizon', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await create(times: [480]);
    expect(await schedules.getExistingOccurrences(DateRange.all()), isEmpty);
    final settings = await createTestSettings(
      TestSettingsSeed(medicineFeatureEnabled: true),
    );
    final container = ProviderContainer(
      overrides: [
        settingsProvidersProvider.overrideWithValue(settings),
        settingsControllerProvider.overrideWithValue(settings.controller),
      ],
    );
    addTearDown(container.dispose);
    await syncMedicationReminders(
      schedules,
      container.read(appSettingsProvider),
      atStartup: true,
    );
    expect(await schedules.getExistingOccurrences(DateRange.all()), isEmpty);
  }, skip: MedicationReminderRuntime.supportsNotifications);

  test(
    'a midnight reminder rebuild keeps a snooze that has not expired',
    () async {
      await create(times: [23 * 60 + 55]);
      final yesterday = (await schedules.getOccurrences(day)).single;
      final midnight = DateTime(day.year, day.month, day.day + 1);
      final expires = midnight.add(const Duration(minutes: 5));
      await schedules.setOccurrenceStatus(
        yesterday,
        'snoozed',
        snoozeUntil: expires,
      );

      final plan = await upcomingDoseOccurrences(
        schedules,
        from: midnight,
        minimumDays: medicationAlarmHorizonDays,
      );
      final snoozes = plan.where(
        (dose) => dose.statusAt(midnight) == 'snoozed',
      );
      expect(snoozes.single.id, yesterday.id);
      expect(snoozes.single.snoozeUntil, expires);
    },
  );

  test(
    'a queued rebuild sees a dose completed in a newly added schedule',
    () async {
      final now = DateTime(day.year, day.month, day.day, 8, 30);
      await create(times: [480]);
      await schedules.getOccurrences(day);
      final other = PowerSyncDatabase(schema: schema, path: dbPath);
      addTearDown(other.close);
      await other.initialize();
      final otherSchedules = PowerSyncMedicationScheduleRepository(
        other,
        PowerSyncMedicineIntakeRepository(other),
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      final publishing = schedules.withReminderPublication(() async {
        entered.complete();
        await release.future;
      });
      await entered.future;
      final queued = schedules.publishCurrentReminderPlan(
        now,
        medicationAlarmHorizonDays,
        (saved, current) async => (saved, current),
      );

      late DoseOccurrence recorded;
      try {
        final newSchedule = await otherSchedules.save(
          MedicationSchedule(
            medicineId: '',
            medicine: medicine,
            doseAmount: 5,
            doseUnit: MedicationUnit.mg,
            timeMinutes: [540],
            weekdays: const {1, 2, 3, 4, 5, 6, 7},
          ),
        );
        recorded = (await otherSchedules.getOccurrences(day))
            .singleWhere((dose) => dose.schedule.id == newSchedule.id);
        await otherSchedules.setOccurrenceStatus(
          recorded,
          'taken',
          takenAt: now,
        );
      } finally {
        release.complete();
        await publishing;
      }
      final (plans, doses) = await queued;
      expect(plans.any((plan) => plan.id == recorded.schedule.id), isTrue);
      expect(
        doseClockAlarmClaimed(
          doses.singleWhere((dose) => dose.id == recorded.id),
          now,
        ),
        isTrue,
      );
    },
  );

  test('retrying a manual intake claims only one planned dose', () async {
    await create(times: [480, 600]);
    await schedules.getOccurrences(day);
    final intake = MedicineIntake(
      time: DateTime(2026, 3, 29, 8),
      medicine: medicine,
      dosis: Weight.mg(5),
    );
    await intakes.add(intake);
    await intakes.add(intake);
    final range = DateRange(start: day, end: DateTime(2026, 3, 30));
    expect(await intakes.get(range), hasLength(1));
    expect(await schedules.getTakenOccurrences(range), hasLength(1));
  });
  test(
    'spring-forward doses that share an instant can be recorded independently',
    () async {
      await create(times: [150, 210]);
      final doses = await schedules.getOccurrences(day);
      expect(doses, hasLength(2));
      expect(
        doses.map((dose) => dose.scheduledAt),
        everyElement(DateTime(2026, 3, 29, 3, 30)),
      );
      expect(doses.map((dose) => dose.plannedMinute), [150, 210]);
      for (final overdueIndex in [null, 1]) {
        expect(
          doses
              .map(
                (dose) => medicationDoseNotificationId(
                  dose.id,
                  overdueIndex: overdueIndex,
                ),
              )
              .toSet(),
          hasLength(2),
        );
      }

      await schedules.setOccurrenceStatus(doses.first, 'taken');
      expect(
        (await schedules.getOccurrences(day)).map((dose) => dose.status),
        unorderedEquals(['taken', 'pending']),
      );
      await schedules.setOccurrenceStatus(doses.last, 'taken');
      expect(await intakes.get(DateRange.all()), hasLength(2));
    },
    skip: Platform.environment['TZ'] != 'Europe/Berlin',
  );

  test(
    'an older spring-forward record keeps its original dose and intake',
    () async {
      final schedule = await create(times: [150, 210]);
      final normalized = DateTime(2026, 3, 29, 3, 30);
      final oldId = medicationDoseOccurrenceId(schedule.id!, normalized);
      await db.execute(
        'INSERT INTO dose_occurrences(id, schedule_id, local_key, scheduled_unix_s, status) '
        'VALUES (?, ?, ?, ?, ?)',
        [
          oldId,
          schedule.id,
          '2026-03-29/150',
          normalized.secondsSinceEpoch,
          'pending',
        ],
      );
      await schedules.setOccurrenceStatus(
        DoseOccurrence(
          id: oldId,
          schedule: schedule,
          scheduledAt: normalized,
          status: 'pending',
        ),
        'taken',
        takenAt: normalized,
      );

      final doses = await schedules.getOccurrences(day);
      expect(doses.map((dose) => dose.plannedMinute), [150, 210]);
      expect(doses.map((dose) => dose.status), ['taken', 'pending']);
      expect(
        (await intakes.get(DateRange.all())).single.occurrenceId,
        doses.first.id,
      );
    },
    skip: Platform.environment['TZ'] != 'Europe/Berlin',
  );

  test('an equally close spring-forward intake stays standalone', () async {
    await create(times: [150, 210]);
    final doses = await schedules.getOccurrences(day);
    expect(doses, hasLength(2));
    final at = DateTime(2026, 3, 29, 3, 30);
    expect(doses.map((dose) => dose.scheduledAt), everyElement(at));

    await intakes.add(
      MedicineIntake(time: at, medicine: medicine, dosis: Weight.mg(5)),
    );

    expect((await intakes.get(DateRange.all())).single.occurrenceId, isNull);
    expect(
      (await schedules.getOccurrences(day)).map((dose) => dose.status),
      everyElement('pending'),
    );
  }, skip: Platform.environment['TZ'] != 'Europe/Berlin');

  test(
    'a pending dose restored across time zones keeps its planned local day',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final at = DateTime.utc(2026, 12, 1, 23, 30);
      final backup = await exportHealthRows({
        'medicines': [
          {
            'id': 'source-medicine',
            'designation': 'Other medicine',
            'dose_unit': 'mg',
            'removed': 0,
          },
        ],
        'medication_schedules': [
          {
            'id': 'source-schedule',
            'med_id': 'source-medicine',
            'dose_amount': 5.0,
            'dose_unit': 'mg',
            'time_minutes_json': '[1410]',
            'weekdays_mask': 127,
            'active': 1,
            'ended': 0,
          },
        ],
        'dose_occurrences': [
          {
            'id': 'source-schedule.2026-12-01.1410',
            'schedule_id': 'source-schedule',
            'local_key': '2026-12-01/1410',
            'scheduled_unix_s': at.secondsSinceEpoch,
            'status': 'pending',
          },
        ],
      });

      await importMeasurementDatabase(bytes: backup, targetDatabase: db);

      final first = await schedules.getOccurrences(DateTime(2026, 12, 1));
      final next = await schedules.getOccurrences(DateTime(2026, 12, 2));
      expect(first.map((dose) => dose.scheduledAt), [
        DateTime(2026, 12, 1, 23, 30),
      ]);
      expect(next.map((dose) => dose.scheduledAt), [
        DateTime(2026, 12, 2, 23, 30),
      ]);
    },
    skip: Platform.environment['TZ'] != 'Europe/Berlin',
  );

  test(
    'a restored taken dose still suppresses its alarm on the planned day',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final recordedAt = DateTime.utc(2026, 12, 1, 21, 30);
      const id = 'schedule.2026-12-02.30';
      final backup = await exportHealthRows({
        'medicines': [
          {
            'id': 'medicine',
            'designation': 'Restored medicine',
            'dose_unit': 'mg',
          },
        ],
        'medication_schedules': [
          {
            'id': 'schedule',
            'med_id': 'medicine',
            'dose_amount': 5.0,
            'dose_unit': 'mg',
            'time_minutes_json': '[30]',
            'weekdays_mask': 127,
            'active': 1,
            'ended': 0,
          },
        ],
        'dose_occurrences': [
          {
            'id': id,
            'schedule_id': 'schedule',
            'local_key': '2026-12-02/30',
            'scheduled_unix_s': recordedAt.secondsSinceEpoch,
            'status': 'taken',
            'taken_at_unix_s': recordedAt.secondsSinceEpoch,
            'intake_id': 'intake',
          },
        ],
        'intakes': [
          {
            'id': 'intake',
            'med_id': 'medicine',
            'dosis_mg': 5.0,
            'timestamp_unix_s': recordedAt.secondsSinceEpoch,
            'occurrence_id': id,
          },
        ],
      });
      await importMeasurementDatabase(bytes: backup, targetDatabase: db);

      final midnight = DateTime(2026, 12, 2);
      final previousDay = await schedules.getOccurrences(DateTime(2026, 12, 1));
      expect(previousDay.any((dose) => dose.id == id), isFalse);
      final upcoming = await upcomingDoseOccurrences(schedules, from: midnight);
      final taken = upcoming.where((dose) => dose.id == id).firstOrNull;
      expect(doseClockAlarmClaimed(taken, midnight), isTrue);
      expect(taken!.takenAt!.secondsSinceEpoch, recordedAt.secondsSinceEpoch);
      expect((await intakes.get(DateRange.all())).single.occurrenceId, id);
    },
    skip: Platform.environment['TZ'] != 'Europe/Berlin',
  );

  test('snooze publication and reminder deletion are ordered across database connections', () async {
    await create(times: [480]);
    final dose = (await schedules.getOccurrences(day)).single;
    final until = DateTime(2026, 3, 29, 8, 10);
    await schedules.setOccurrenceStatus(dose, 'snoozed', snoozeUntil: until);
    final other = PowerSyncDatabase(schema: schema, path: dbPath);
    addTearDown(other.close);
    await other.initialize();
    final entered = Completer<void>();
    final release = Completer<void>();
    final effects = <String>[];
    final publishing = reconcileMedicationDoseAlarm(
      schedules,
      _DoseAlarms(
        onSchedule: () async {
          entered.complete();
          await release.future;
          effects.add('scheduled');
        },
      ),
      dose,
      status: 'snoozed',
      snoozeUntil: until,
    );
    await entered.future;

    final otherSchedules = PowerSyncMedicationScheduleRepository(
      other,
      intakes,
    );
    final deleting = otherSchedules.deleteAll().then(
      (_) => effects.add('deleted'),
    );
    final deletedEarly = await Future.any([
      deleting.then((_) => true),
      Future<bool>.delayed(const Duration(milliseconds: 35), () => false),
    ]);
    release.complete();
    await Future.wait([publishing, deleting]);
    expect(deletedEarly, isFalse);
    await reconcileMedicationDoseAlarm(
      schedules,
      _DoseAlarms(onSchedule: () async => effects.add('resurrected')),
      dose,
      status: 'snoozed',
      snoozeUntil: until,
    );

    expect(effects, ['scheduled', 'deleted']);
    expect(await schedules.getAll(), isEmpty);
    await schedules.publishCurrentReminderPlan(day, 1, (plans, doses) async {
      expect(plans, isEmpty);
      expect(doses, isEmpty);
    });
  });

  test('a manual intake cancels an alarm after an older rebuild', () async {
    await create(times: [480]);
    final dose = (await schedules.getOccurrences(day)).single;
    final other = PowerSyncDatabase(schema: schema, path: dbPath);
    addTearDown(other.close);
    await other.initialize();
    final background = PowerSyncMedicationScheduleRepository(other, intakes);
    final alarms = _DoseAlarms();
    final snapshotRead = Completer<void>();
    final resume = Completer<void>();
    final rebuild = background.publishCurrentReminderPlan(day, 1, (
      _,
      doses,
    ) async {
      final original = doses.single;
      snapshotRead.complete();
      await resume.future;
      if (!doseClockAlarmClaimed(original, day)) {
        alarms.pending[original.id] = original.scheduledAt;
      }
    });
    await snapshotRead.future;
    final claimed = intakes.subscribe().firstWhere(
      (intake) => intake?.occurrenceId == dose.id,
    );
    await intakes.add(
      MedicineIntake(
        time: dose.scheduledAt,
        medicine: medicine,
        dosis: Weight.mg(5),
      ),
    );
    final intake = (await claimed)!;
    final cancellation = reconcileClaimedMedicationDoseAlarm(
      schedules,
      alarms,
      intake.occurrenceId!,
    );
    final cancelledEarly = await Future.any([
      cancellation.then((_) => true),
      Future<bool>.delayed(const Duration(milliseconds: 35), () => false),
    ]);
    resume.complete();
    await Future.wait([rebuild, cancellation]);

    expect(cancelledEarly, isFalse);
    expect((await schedules.getOccurrences(day)).single.status, 'taken');
    expect(alarms.pending, isEmpty);
  });

  test('a delayed snooze cannot cancel the newer alarm', () async {
    await create(times: [480]);
    final dose = (await schedules.getOccurrences(day)).single;
    final older = DateTime(2026, 3, 29, 8, 10);
    final newer = DateTime(2026, 3, 29, 8, 11);
    final other = PowerSyncDatabase(schema: schema, path: dbPath);
    addTearDown(other.close);
    await other.initialize();
    final widgetSchedules = PowerSyncMedicationScheduleRepository(
      other,
      intakes,
    );
    final alarms = _DoseAlarms();
    await schedules.setOccurrenceStatus(dose, 'snoozed', snoozeUntil: older);
    await widgetSchedules.setOccurrenceStatus(
      dose,
      'snoozed',
      snoozeUntil: newer,
    );
    await reconcileMedicationDoseAlarm(
      widgetSchedules,
      alarms,
      dose,
      status: 'snoozed',
      snoozeUntil: newer,
    );
    await reconcileMedicationDoseAlarm(
      schedules,
      alarms,
      dose,
      status: 'snoozed',
      snoozeUntil: older,
    );

    expect(alarms.pending, {dose.id: newer});
  });

  test('paused reminder publication allows an unrelated weight save', () async {
    await create(times: [480]);
    await schedules.getOccurrences(day);
    final other = PowerSyncDatabase(schema: schema, path: dbPath);
    addTearDown(other.close);
    await other.initialize();
    final began = Completer<void>();
    final release = Completer<void>();
    final publishing = schedules.publishCurrentReminderPlan(day, 1, (
      _,
      _,
    ) async {
      began.complete();
      await release.future;
    });
    await began.future;
    final weights = PowerSyncBodyweightRepository(other);
    final save = weights.add(
      BodyweightRecord(
        time: DateTimeS.fromSecondsSinceEpoch(day.secondsSinceEpoch),
        weight: Weight.kg(70),
      ),
    );
    try {
      await save.timeout(const Duration(seconds: 2));
    } finally {
      release.complete();
      await Future.wait([publishing, save]);
    }
    expect((await weights.get(DateRange.all())).single.weight.kg, 70);
  });

  test('concurrent requests materialize the same dose once', () async {
    await create(times: [480]);
    final reads = await Future.wait([
      for (var i = 0; i < 8; i++) schedules.getOccurrences(day),
    ]);
    expect(reads.map((doses) => doses.single.id).toSet(), hasLength(1));
    expect(await schedules.getOccurrences(day), hasLength(1));
  });

  test(
    'occurrences retain local wall-clock times across DST transitions',
    () async {
      expect(
        DateTime(2026, 3, 29).timeZoneOffset,
        const Duration(hours: 1),
        reason: 'Run this regression with TZ=Europe/Berlin',
      );
      await create(times: [480, 1410]);
      for (final date in [DateTime(2026, 3, 29), DateTime(2026, 10, 25)]) {
        final doses = await schedules.getOccurrences(date);
        expect(doses.map((dose) => dose.scheduledAt.hour), [8, 23]);
        expect(doses.map((dose) => dose.scheduledAt.minute), [0, 30]);
        expect(doses.every((dose) => dose.scheduledAt.day == date.day), isTrue);
        final next = await schedules.getOccurrences(
          DateTime(date.year, date.month, date.day + 1),
        );
        expect(next.map((dose) => dose.scheduledAt.hour), [8, 23]);
      }
    },
    skip: Platform.environment['TZ'] == 'Europe/Berlin'
        ? false
        : 'Run with TZ=Europe/Berlin to exercise DST transitions',
  );

  test(
    'upcoming doses include seven distinct calendar days across DST',
    () async {
      await create(times: [480]);
      final doses = await upcomingDoseOccurrences(
        schedules,
        from: DateTime(2026, 10, 25),
      );
      expect(doses.map((dose) => dose.scheduledAt.day), [
        25,
        26,
        27,
        28,
        29,
        30,
        31,
      ]);
    },
    skip: Platform.environment['TZ'] == 'Europe/Berlin'
        ? false
        : 'Run with TZ=Europe/Berlin to exercise DST transitions',
  );

  test(
    'paused and ended schedules retain completed daily history only',
    () async {
      final schedule = await create(times: [480, 600, 1200]);
      final doses = await schedules.getOccurrences(day);
      await schedules.setOccurrenceStatus(doses[0], 'taken');
      await schedules.setOccurrenceStatus(doses[1], 'skipped');
      for (final state in [
        MedicationScheduleState.paused,
        MedicationScheduleState.ended,
      ]) {
        await schedules.save(schedule.copyWith(state: state));
        final history = await schedules.getOccurrences(day);
        expect(history.map((dose) => dose.status), ['taken', 'skipped']);
        expect(await schedules.getOccurrences(DateTime(2026, 3, 30)), isEmpty);
      }
    },
  );

  testWidgets('editing a reminder persists the selected catalog medicine', (
    tester,
  ) async {
    usePhoneTestSurface(tester);
    final other = Medicine(
      designation: 'B',
      dosis: Weight.mg(2),
      unit: MedicationUnit.tablet,
    );
    final schedule = await tester.runAsync(() async {
      await medicines.add(other);
      return create();
    });
    await pumpApp(
      tester,
      await materialApp(
        MedicationScheduleEditorScreen(initial: schedule),
        store: MockHealthStore()..medRepo = medRepo([medicine, other]),
        overrides: [
          medicationScheduleRepositoryProvider.overrideWithValue(schedules),
        ],
      ),
    );
    await tester.runAsync(
      () async => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    final picker = tester.widget<SafaehAnchoredDropdownChip<Medicine>>(
      find.byType(SafaehAnchoredDropdownChip<Medicine>),
    );
    picker.onSelected(other);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Save reminder'));
      await Future<void>.delayed(const Duration(seconds: 1));
    });
    await tester.pump();
    final saved = await tester.runAsync(schedules.getAll);
    expect(saved!.single.medicine.designation, 'B');
    expect(saved.single.doseUnit, MedicationUnit.tablet);
  });
}

class _DoseAlarms implements MedicationDoseAlarms {
  _DoseAlarms({this.onSchedule});

  final Future<void> Function()? onSchedule;
  final pending = <String, DateTime>{};

  @override
  Future<void> cancelClaimedDose(String occurrenceId) async {
    pending.remove(occurrenceId);
  }

  @override
  Future<void> scheduleSnooze(DoseOccurrence occurrence, DateTime until) async {
    pending[occurrence.id] = until;
    await onSchedule?.call();
  }
}
