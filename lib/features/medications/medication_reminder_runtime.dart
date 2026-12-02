import 'dart:async';
import 'dart:convert';

import 'package:blood_pressure_app/core/platform/app_platform.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/features/medications/medication_dose_alarms.dart';
import 'package:blood_pressure_app/features/medications/medication_reminder_plan.dart';
import 'package:blood_pressure_app/features/medications/medication_timezone_database.dart';
import 'package:blood_pressure_app/features/medications/medicine_name.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:material_ui/material_ui.dart';
import 'package:receive_intent/receive_intent.dart' as receive_intent;
import 'package:timezone/timezone.dart' as timezone;

final medicationNavigatorKey = GlobalKey<NavigatorState>();

/// Supplies the app locale for a rebuild from a headless Flutter engine.
Future<void> withMedicationReminderTranslations(
  Map<String, dynamic> translations,
  Future<void> Function() publish,
) => runZoned(
  publish,
  zoneValues: {#medicationReminderTranslations: translations},
);

String _reminderText(String key, String fallback) {
  final translations =
      Zone.current[#medicationReminderTranslations] as Map<String, dynamic>?;
  final translated = translations == null ? key.tr() : translations[key];
  return translated is String && translated.isNotEmpty && translated != key
      ? translated
      : fallback;
}

@visibleForTesting
String medicationReminderNotificationTitle() =>
    _reminderText('reminderNotificationTitle', 'Medicine reminder');

NotificationDetails _medicationNotificationDetails() => NotificationDetails(
  android: AndroidNotificationDetails(
    'medication_reminders',
    _reminderText('reminderNotificationChannelName', 'Medicine reminders'),
    channelDescription: _reminderText(
      'reminderNotificationChannelDescription',
      'Reminders for saved medicine schedules',
    ),
    importance: Importance.high,
    priority: Priority.high,
  ),
  iOS: const DarwinNotificationDetails(),
);

@visibleForTesting
String formatMedicationDoseReminderBody(
  MedicationSchedule schedule,
  int minute,
) {
  final timing = switch (schedule.timingForMinute(minute)) {
    MedicationDoseTiming.anytime => '',
    MedicationDoseTiming.beforeFood =>
      ' · ${_reminderText('reminderTimingBeforeFood', 'Before food')}',
    MedicationDoseTiming.withFood =>
      ' · ${_reminderText('reminderTimingWithFood', 'With food')}',
    MedicationDoseTiming.afterFood =>
      ' · ${_reminderText('reminderTimingAfterFood', 'After food')}',
    MedicationDoseTiming.onWaking =>
      ' · ${_reminderText('reminderTimingOnWaking', 'When you wake')}',
    MedicationDoseTiming.beforeSleep =>
      ' · ${_reminderText('reminderTimingBeforeSleep', 'Before sleep')}',
  };
  final unit = schedule.doseUnit;
  return '${schedule.medicine.designation} · '
      '${formatDoseAmount(schedule.doseAmount)} '
      '${_reminderText(unit.labelKey, unit.symbol)}$timing';
}

@visibleForTesting
Map<String, String> medicationReminderWidgetLabels() => {
  'statusAllSet': _reminderText('reminderWidgetAllSet', 'ALL SET'),
  'statusOverdue': _reminderText('reminderWidgetOverdue', 'OVERDUE'),
  'statusSnoozed': _reminderText('reminderWidgetSnoozed', 'SNOOZED'),
  'statusSoon': _reminderText('reminderWidgetSoon', 'SOON'),
  'statusNextDose': _reminderText('reminderWidgetNextDose', 'NEXT DOSE'),
  'noDoseDue': _reminderText('reminderWidgetNoDoseDue', 'No dose due'),
  'noMedicineDoseDue': _reminderText(
    'reminderWidgetNoMedicineDoseDue',
    'No medicine dose due',
  ),
  'now': _reminderText('reminderWidgetNow', 'now'),
  'hourUnit': _reminderText('reminderWidgetHourUnit', 'h'),
  'minuteUnit': _reminderText('reminderWidgetMinuteUnit', 'm'),
  'showsAll': _reminderText('homeWidgetShowsAll', 'All medicines'),
};

/// One widget view for every choice the Android configure screen can pin.
Map<String, Object> medicationWidgetCatalog(
  List<PlannedDose> open, {
  required bool showAll,
  required List<MedicationSchedule> schedules,
  Map<String, String>? labels,
  DateTime? now,
  int dueIndicatorDivisor = 3,
}) {
  final widgetLabels = labels ?? medicationReminderWidgetLabels();
  final choices = <Map<String, String>>[
    {'id': '', 'name': widgetLabels['showsAll'] ?? 'All medicines'},
  ];
  final seen = <String>{''};
  void addChoice(String id, String name) {
    final scheduleId = id.trim();
    if (scheduleId.isEmpty || !seen.add(scheduleId)) return;
    final label = name.trim().isEmpty ? scheduleId : name.trim();
    choices.add({'id': scheduleId, 'name': label});
  }

  final colors = <String, int>{};
  for (final schedule in schedules) {
    final id = schedule.id;
    if (id == null) continue;
    addChoice(id, schedule.medicine.designation);
    final color = schedule.medicine.color;
    if (color != null && color != 0) colors[id] = color;
  }
  for (final dose in open) {
    addChoice(dose.scheduleId, dose.name);
    if (dose.color != 0) colors.putIfAbsent(dose.scheduleId, () => dose.color);
  }
  return {
    'choices': choices,
    'views': {
      for (final choice in choices)
        choice['id']!: _widgetView(
          open,
          widgetLabels,
          pinnedName: choice['id']!.isEmpty ? '' : choice['name']!,
          pinnedColor: colors[choice['id']],
          showAll: showAll,
          scheduleId: choice['id']!,
          now: now,
          dueIndicatorDivisor: dueIndicatorDivisor,
        ),
    },
  };
}

Map<String, Object> _widgetView(
  List<PlannedDose> open,
  Map<String, String> labels, {
  String pinnedName = '',
  int? pinnedColor,
  bool showAll = true,
  String scheduleId = '',
  DateTime? now,
  int dueIndicatorDivisor = 3,
}) {
  final countdownRings = now == null
      ? stackReminderRings(
          selectReminderDoses(open, showAll: showAll, scheduleId: scheduleId),
        )
      : dueCountdownRings(
          open,
          now: now,
          appDivisor: dueIndicatorDivisor,
          showAll: showAll,
          scheduleId: scheduleId,
        );
  final rings = now == null
      ? countdownRings
      : [
          ...countdownRings,
          ..._laterReminderRings(
            open,
            countdownRings,
            now: now,
            scheduleId: scheduleId,
          ),
        ];
  final primary = rings.isEmpty ? null : rings.first;
  if (primary == null) {
    final view = Map<String, Object>.from(labels);
    final name = pinnedName.trim();
    if (name.isNotEmpty) {
      view['name'] = name;
      view['shortName'] = compactMedicineName(name);
      if (pinnedColor != null && pinnedColor != 0) view['color'] = pinnedColor;
    }
    return view;
  }
  return <String, Object>{
    ...labels,
    'name': primary.doses.first.name,
    'shortName': compactMedicineName(primary.doses.first.name),
    'color': primary.doses.first.color,
    'scheduledAtMs': primary.targetAt.millisecondsSinceEpoch,
    'status': primary.doses.first.status,
    if (now != null && !primary.targetAt.isAfter(now))
      'dueUntilMs': _dueUntil(
        primary.doses.first,
        dueIndicatorDivisor,
      ).millisecondsSinceEpoch,
    'showAll': showAll,
    'rings': [
      for (final ring in rings)
        {
          'dotted': ring.sharesTimer,
          'scheduledAtMs': ring.doses
              .map((dose) => dose.targetAt)
              .reduce((a, b) => a.isAfter(b) ? a : b)
              .millisecondsSinceEpoch,
          'status': ring.doses.first.status,
          'doses': [
            for (final dose in ring.doses)
              {
                'name': dose.name,
                'medicineKey': dose.medicineKey,
                'color': dose.color,
                'scheduledAtMs': dose.targetAt.millisecondsSinceEpoch,
                'intervalMs': dose.interval.inMilliseconds,
                'dueUntilMs': _dueUntil(
                  dose,
                  dueIndicatorDivisor,
                ).millisecondsSinceEpoch,
              },
          ],
        },
    ],
  };
}

DateTime _dueUntil(PlannedDose dose, int appDivisor) {
  final divisor = effectiveDueIndicatorDivisor(
    dose.dueIndicatorDivisor,
    appDivisor,
  );
  final start = dose.dueAt ?? dose.targetAt;
  return start.add(dueIndicatorWindow(dose.interval, divisor));
}

/// Doses after the two countdown rings, one ring each.
///
/// The widget draws two rings. The rest stay in the snapshot so a dose whose
/// flashing window ends can promote the following one without the app open.
List<ReminderRingGroup> _laterReminderRings(
  List<PlannedDose> open,
  List<ReminderRingGroup> shown, {
  required DateTime now,
  required String scheduleId,
}) {
  final pinned = scheduleId.trim();
  final used = <PlannedDose>{for (final ring in shown) ...ring.doses};
  final extra = [
    for (final dose in open)
      if ((pinned.isEmpty || dose.scheduleId == pinned) &&
          dose.targetAt.isAfter(now) &&
          !used.contains(dose))
        dose,
  ]..sort((a, b) => a.targetAt.compareTo(b.targetAt));
  return [
    for (final dose in extra) ReminderRingGroup([dose]),
  ];
}

/// Cancel medicine requests without removing the native water reminder.
@visibleForTesting
Future<void> cancelMedicineNotifications(
  FlutterLocalNotificationsPlugin notifications,
) async {
  // Water owns a negative native notification ID and its own repeating alarm.
  // Rebuilding medicine schedules must not dismiss that independent reminder.
  // Native batch cancellation avoids one platform round trip per future dose.
  await notifications.cancelAllPendingNotifications();
  final ids = <int>{
    for (final item in await notifications.getActiveNotifications())
      if (item.id != null && item.id! > 0) item.id!,
  };
  for (final id in ids) {
    await notifications.cancel(id: id);
  }
}

/// Local notification and Android widget bridge for medication schedules.
class MedicationReminderRuntime implements MedicationDoseAlarms {
  MedicationReminderRuntime._();

  static final instance = MedicationReminderRuntime._();
  static bool get supportsNotifications =>
      AppPlatform.isAndroid || AppPlatform.isIOS;
  static const _widgetChannel = MethodChannel(
    'com.shenepoy.janan/medication_widget',
  );

  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;
  String? _pendingWidgetRoute;

  /// Selects Food & water in the existing root shell.
  VoidCallback? openNutrition;
  StreamSubscription<receive_intent.Intent?>? _widgetIntentSubscription;

  Future<void> initialize({bool listenForWidgetIntents = true}) async {
    if (_initialized || !supportsNotifications) return;
    if (AppPlatform.isAndroid && listenForWidgetIntents) {
      _widgetIntentSubscription ??= receive_intent
          .ReceiveIntent
          .receivedIntentStream
          .listen((intent) {
            final route = intent?.extra?['route'];
            if (route == '/medications/today' || route == '/nutrition') {
              _pendingWidgetRoute = route as String;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                flushPendingWidgetRoute();
              });
            }
          });
    }
    await _notifications.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(),
      ),
      onDidReceiveNotificationResponse: (_) {
        medicationNavigatorKey.currentState?.pushNamed('/medications/today');
      },
    );
    _initialized = true;
  }

  /// Opens the agenda after the app has mounted its navigator.
  void flushPendingWidgetRoute() {
    final route = _pendingWidgetRoute;
    if (route == null) return;
    final navigator = medicationNavigatorKey.currentState;
    if (navigator == null) return;
    if (route == '/nutrition') {
      final open = openNutrition;
      if (open == null) return;
      _pendingWidgetRoute = null;
      open();
      return;
    }
    _pendingWidgetRoute = null;
    navigator.pushNamedAndRemoveUntil(route, (route) => route.isFirst);
  }

  /// Requests user-facing notification and exact-alarm access when available.
  Future<bool> requestPermissions() async {
    await initialize();
    if (AppPlatform.isAndroid) {
      final android = _notifications
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      final permissionResult = await android?.requestNotificationsPermission();
      final notificationsEnabled =
          await android?.areNotificationsEnabled() ?? permissionResult ?? false;
      final exact = await android?.canScheduleExactNotifications() ?? false;
      if (notificationsEnabled && !exact) {
        await android?.requestExactAlarmsPermission();
      }
      return notificationsEnabled;
    }
    if (AppPlatform.isIOS) {
      return await _notifications
              .resolvePlatformSpecificImplementation<
                IOSFlutterLocalNotificationsPlugin
              >()
              ?.requestPermissions(alert: true, badge: true, sound: true) ??
          false;
    }
    return false;
  }

  /// Returns the notification and exact-timing access currently granted.
  Future<
    ({bool supported, bool notificationsEnabled, bool? exactTimingEnabled})
  >
  permissionState() async {
    await initialize();
    if (AppPlatform.isAndroid) {
      final android = _notifications
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      return (
        supported: true,
        notificationsEnabled: await android?.areNotificationsEnabled() ?? false,
        exactTimingEnabled:
            await android?.canScheduleExactNotifications() ?? false,
      );
    }
    if (AppPlatform.isIOS) {
      final ios = _notifications
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();
      final permissions = await ios?.checkPermissions();
      return (
        supported: true,
        notificationsEnabled:
            permissions?.isEnabled == true ||
            permissions?.isProvisionalEnabled == true,
        exactTimingEnabled: null,
      );
    }
    return (
      supported: false,
      notificationsEnabled: false,
      exactTimingEnabled: null,
    );
  }

  /// Opens the operating system page for Janan's notification permission.
  Future<void> openNotificationSettings() async {
    await initialize();
    if (AppPlatform.isAndroid) {
      await _notifications
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.openAppNotificationSettings();
    } else if (AppPlatform.isIOS) {
      await _notifications
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >()
          ?.openAppNotificationSettings();
    }
  }

  /// Opens Android's exact-alarm access page when access is unavailable.
  Future<void> requestExactAlarmPermission() async {
    await initialize();
    if (!AppPlatform.isAndroid) return;
    await _notifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.requestExactAlarmsPermission();
  }

  Future<bool> get launchedFromNotification async {
    await initialize();
    final details = await _notifications.getNotificationAppLaunchDetails();
    return details?.didNotificationLaunchApp ?? false;
  }

  /// Rebuilds the next two weeks of reminders from saved local schedules.
  ///
  /// Overdue follow-ups are scheduled ahead of time so Android can restore
  /// them after a cold boot. Alarms whose time already passed while the
  /// device was off are not repeated; only instants still in the future
  /// are scheduled again the next time the app opens. When
  /// [notificationsEnabled] is false, pending alerts are cleared and nothing
  /// new is scheduled.
  Future<void> syncSchedules(
    List<MedicationSchedule> schedules, {
    required DateTime planAt,
    List<DoseOccurrence> snoozedOccurrences = const [],
    List<DoseOccurrence> openOccurrences = const [],
    int overdueReminderCount = 3,
    Duration overdueReminderInterval = const Duration(minutes: 10),
    bool notificationsEnabled = true,
    bool shiftMissedDoseTimes = false,
    Duration missedDoseShiftLimit = const Duration(minutes: 60),
  }) async {
    await initialize();
    if (!_initialized) return;
    await cancelMedicineNotifications(_notifications);
    if (!notificationsEnabled) return;
    final android = _notifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    final exact = AppPlatform.isAndroid
        ? await android?.canScheduleExactNotifications() ?? false
        : true;
    final now = DateTime.now();
    final followUpFrom = <String, DateTime>{};
    final doseTargets = shiftedDoseTargets(
      openOccurrences,
      now: now,
      enabled: shiftMissedDoseTimes,
      grace: missedDoseShiftLimit,
      movesTimes: (dose) =>
          dose.schedule.movesAfterMissedDose(shiftMissedDoseTimes),
      followUpFrom: followUpFrom,
    );
    final known = <String, DoseOccurrence>{
      for (final occurrence in openOccurrences) occurrence.id: occurrence,
    };
    for (final schedule in schedules) {
      for (final slot in medicationClockAlarms(
        schedule,
        planAt: planAt,
        now: now,
        known: known,
        shiftedTargets: doseTargets,
      )) {
        final occurrenceId = slot.id;
        final minute = slot.minute;
        final target = slot.at;
        final scheduled = medicationAlarmDateTime(target);
        await _scheduleReminder(
          id: medicationDoseNotificationId(occurrenceId)!,
          schedule: schedule,
          minute: minute,
          when: scheduled,
          exact: exact,
          payload: schedule.id,
        );
        await _scheduleOverdueFollowUps(
          schedule: schedule,
          scheduledAt: target,
          occurrenceId: occurrenceId,
          bodyMinute: minute,
          now: now,
          count: overdueReminderCount,
          interval: overdueReminderInterval,
          exact: exact,
        );
      }
    }
    for (final occurrence in openOccurrences) {
      final status = occurrence.statusAt(now);
      final scheduleId = occurrence.schedule.id;
      final movedTo = doseTargets[occurrence.id];
      if (scheduleId == null || occurrence.scheduledAt.isAfter(now)) continue;
      if (status != 'pending' && status != 'unrecorded') continue;
      final originalMinute = occurrence.plannedMinute;
      final occurrenceId =
          parseMedicationDoseOccurrenceId(occurrence.id) == null
          ? medicationDoseOccurrenceId(scheduleId, occurrence.scheduledAt)
          : occurrence.id;
      if (movedTo != null && movedTo.isAfter(now)) {
        if (!earlierDoseAlarmMovedAhead(
          scheduledAt: occurrence.scheduledAt,
          movedTo: movedTo,
          now: now,
        )) {
          continue;
        }
        await _scheduleReminder(
          id: medicationDoseNotificationId(occurrenceId)!,
          schedule: occurrence.schedule,
          minute: originalMinute,
          when: medicationAlarmDateTime(movedTo),
          exact: exact,
          payload: scheduleId,
        );
        await _scheduleOverdueFollowUps(
          schedule: occurrence.schedule,
          scheduledAt: movedTo,
          occurrenceId: occurrenceId,
          bodyMinute: originalMinute,
          now: now,
          count: overdueReminderCount,
          interval: overdueReminderInterval,
          exact: exact,
        );
        continue;
      }
      await _scheduleOverdueFollowUps(
        schedule: occurrence.schedule,
        scheduledAt:
            followUpFrom[occurrence.id] ?? movedTo ?? occurrence.scheduledAt,
        occurrenceId: occurrenceId,
        bodyMinute: originalMinute,
        now: now,
        count: overdueReminderCount,
        interval: overdueReminderInterval,
        exact: exact,
      );
    }
    for (final occurrence in snoozedOccurrences) {
      final snoozeUntil = occurrence.snoozeUntil;
      if (occurrence.status != 'snoozed' ||
          snoozeUntil == null ||
          !snoozeUntil.isAfter(now)) {
        continue;
      }
      await _notifications.zonedSchedule(
        id: _snoozeNotificationId(occurrence.id),
        title: medicationReminderNotificationTitle(),
        body: formatMedicationDoseReminderBody(
          occurrence.schedule,
          occurrence.plannedMinute,
        ),
        scheduledDate: medicationAlarmDateTime(snoozeUntil),
        notificationDetails: _medicationNotificationDetails(),
        androidScheduleMode: exact
            ? AndroidScheduleMode.exactAllowWhileIdle
            : AndroidScheduleMode.inexactAllowWhileIdle,
        payload: occurrence.id,
      );
    }
  }

  /// Schedules the follow-up alert for a snoozed dose.
  @override
  Future<void> scheduleSnooze(
    DoseOccurrence occurrence,
    DateTime until, {
    bool notificationsEnabled = true,
  }) async {
    await initialize();
    if (!_initialized ||
        !notificationsEnabled ||
        !until.isAfter(DateTime.now())) {
      return;
    }
    final android = _notifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    final exact = AppPlatform.isAndroid
        ? await android?.canScheduleExactNotifications() ?? false
        : true;
    await _notifications.zonedSchedule(
      id: _snoozeNotificationId(occurrence.id),
      title: medicationReminderNotificationTitle(),
      body: formatMedicationDoseReminderBody(
        occurrence.schedule,
        occurrence.plannedMinute,
      ),
      scheduledDate: medicationAlarmDateTime(until),
      notificationDetails: _medicationNotificationDetails(),
      androidScheduleMode: exact
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle,
      payload: occurrence.id,
    );
  }

  /// Cancels a snooze alert once its dose is recorded or snoozed again.
  Future<void> cancelSnooze(String occurrenceId) async {
    await initialize();
    if (!_initialized) return;
    await _notifications.cancel(id: _snoozeNotificationId(occurrenceId));
  }

  /// Drops the on-time alert and overdue follow-ups for a recorded dose.
  @override
  Future<void> cancelClaimedDose(String occurrenceId) async {
    await initialize();
    if (!_initialized) return;
    final id = medicationDoseNotificationId(occurrenceId);
    if (id == null) return;
    await _notifications.cancel(id: id);
    for (var index = 1; index <= 6; index++) {
      await _notifications.cancel(
        id: medicationDoseNotificationId(occurrenceId, overdueIndex: index)!,
      );
    }
    await cancelSnooze(occurrenceId);
  }

  /// Shares a view per medicine so each home-screen widget can pin its own.
  Future<void> updateWidget(
    List<DoseOccurrence> occurrences, {
    bool showAll = true,
    List<MedicationSchedule> schedules = const [],
    bool shiftMissedDoseTimes = false,
    Duration missedDoseShiftLimit = const Duration(minutes: 60),
    int dueIndicatorDivisor = 3,
  }) async {
    if (!AppPlatform.isAndroid) return;
    final now = DateTime.now();
    final dueAnchors = <String, DateTime>{};
    final targets = shiftedDoseTargets(
      occurrences,
      now: now,
      enabled: shiftMissedDoseTimes,
      grace: missedDoseShiftLimit,
      movesTimes: (dose) =>
          dose.schedule.movesAfterMissedDose(shiftMissedDoseTimes),
      dueAnchors: dueAnchors,
    );
    final open = [
      for (final occurrence in occurrences)
        ?_plannedDose(
          occurrence,
          now,
          targets,
          grace: missedDoseShiftLimit,
          dueAnchors: dueAnchors,
        ),
    ]..sort((a, b) => a.targetAt.compareTo(b.targetAt));
    try {
      await _widgetChannel.invokeMethod<void>('update', {
        'summary': jsonEncode(
          medicationWidgetCatalog(
            open,
            showAll: showAll,
            schedules: schedules,
            now: now,
            dueIndicatorDivisor: dueIndicatorDivisor,
          ),
        ),
      });
    } on MissingPluginException {
      // The widget bridge is Android-only.
    } on PlatformException {
      // The in-app reminder flow remains available if widget refresh fails.
    }
  }

  Future<void> _scheduleReminder({
    required int id,
    required MedicationSchedule schedule,
    required int minute,
    required timezone.TZDateTime when,
    required bool exact,
    String? payload,
  }) => _notifications.zonedSchedule(
    id: id,
    title: medicationReminderNotificationTitle(),
    body: formatMedicationDoseReminderBody(schedule, minute),
    scheduledDate: when,
    notificationDetails: _medicationNotificationDetails(),
    androidScheduleMode: exact
        ? AndroidScheduleMode.exactAllowWhileIdle
        : AndroidScheduleMode.inexactAllowWhileIdle,
    payload: payload ?? schedule.id,
  );

  Future<void> _scheduleOverdueFollowUps({
    required MedicationSchedule schedule,
    required DateTime scheduledAt,
    required String occurrenceId,
    required int bodyMinute,
    required DateTime now,
    required int count,
    required Duration interval,
    required bool exact,
  }) async {
    final scheduleId = schedule.id;
    if (scheduleId == null) return;
    for (final when in overdueReminderInstants(
      scheduledAt: scheduledAt,
      now: now,
      count: count,
      interval: interval,
    )) {
      final index =
          when.difference(scheduledAt).inMinutes ~/
          (interval.inMinutes == 0 ? 1 : interval.inMinutes);
      await _scheduleReminder(
        id: medicationDoseNotificationId(occurrenceId, overdueIndex: index)!,
        schedule: schedule,
        minute: bodyMinute,
        when: medicationAlarmDateTime(when),
        exact: exact,
        payload: scheduleId,
      );
    }
  }

  PlannedDose? _plannedDose(
    DoseOccurrence occurrence,
    DateTime now,
    Map<String, DateTime> targets, {
    Duration grace = Duration.zero,
    Map<String, DateTime> dueAnchors = const {},
  }) {
    final status = occurrence.statusAt(now);
    if (status != 'pending' && status != 'snoozed' && status != 'unrecorded') {
      return null;
    }
    if (!reminderDoseIsCurrent(occurrence, now, targets, grace: grace)) {
      return null;
    }
    final target = doseTakeAt(occurrence, now, targets);
    final raw = occurrence.schedule.medicine.color;
    return PlannedDose(
      scheduleId: occurrence.schedule.id ?? '',
      medicineId: occurrence.schedule.medicineId,
      targetAt: target,
      color: raw == null || raw == 0 ? 0xff92dccf : raw,
      name: occurrence.schedule.medicine.designation,
      status: status,
      interval: scheduledDoseInterval(
        occurrence.schedule,
        occurrence.scheduledAt,
      ),
      dueIndicatorDivisor: occurrence.schedule.dueIndicatorDivisor,
      dueAt: dueAnchors[occurrence.id],
    );
  }

  static int _snoozeNotificationId(String occurrenceId) =>
      _notificationId('snooze:$occurrenceId');
}

/// Android uses this ID both when scheduling and cancelling the same dose.
int? medicationDoseNotificationId(String occurrenceId, {int? overdueIndex}) {
  final slot = parseMedicationDoseOccurrenceId(occurrenceId);
  if (slot == null) return null;
  final day = slot.day;
  final key =
      '${slot.scheduleId}:${day.year}-${day.month}-${day.day}:${slot.minute}';
  return _notificationId(
    overdueIndex == null ? key : '$key:overdue:$overdueIndex',
  );
}

int _notificationId(String key) {
  var hash = 0x811c9dc5;
  for (final unit in key.codeUnits) {
    hash = ((hash ^ unit) * 0x01000193) & 0x7fffffff;
  }
  return hash == 0 ? 1 : hash;
}
