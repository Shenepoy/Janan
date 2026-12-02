import 'package:blood_pressure_app/domain/domain.dart';

/// Platform alarm operations used when reconciling a single recorded action.
abstract interface class MedicationDoseAlarms {
  Future<void> cancelClaimedDose(String occurrenceId);
  Future<void> scheduleSnooze(DoseOccurrence occurrence, DateTime until);
}

/// Publishes cancellation and snooze together, only for the current outcome.
Future<void> reconcileMedicationDoseAlarm(
  MedicationScheduleRepository repository,
  MedicationDoseAlarms alarms,
  DoseOccurrence occurrence, {
  required String status,
  DateTime? snoozeUntil,
  bool notificationsEnabled = true,
}) => _reconcileDoseAlarm(
  repository,
  alarms,
  occurrence.id,
  occurrence.plannedDay,
  status: status,
  snoozeUntil: snoozeUntil,
  notificationsEnabled: notificationsEnabled,
);

/// Cancels an alarm for a manual intake after any in-flight rebuild.
Future<void> reconcileClaimedMedicationDoseAlarm(
  MedicationScheduleRepository repository,
  MedicationDoseAlarms alarms,
  String occurrenceId,
) async {
  final slot = parseMedicationDoseOccurrenceId(occurrenceId);
  if (slot == null) return;
  await _reconcileDoseAlarm(
    repository,
    alarms,
    occurrenceId,
    slot.day,
    status: 'taken',
  );
}

Future<void> _reconcileDoseAlarm(
  MedicationScheduleRepository repository,
  MedicationDoseAlarms alarms,
  String occurrenceId,
  DateTime plannedDay, {
  required String status,
  DateTime? snoozeUntil,
  bool notificationsEnabled = true,
}) => repository.withReminderPublication(() async {
  final day = await repository.getOccurrences(plannedDay);
  final current = day.where((dose) => dose.id == occurrenceId).firstOrNull;
  if (current == null ||
      current.status != status ||
      current.snoozeUntil?.secondsSinceEpoch !=
          snoozeUntil?.secondsSinceEpoch) {
    return;
  }
  await alarms.cancelClaimedDose(current.id);
  if (notificationsEnabled && snoozeUntil != null && current.schedule.active) {
    await alarms.scheduleSnooze(current, snoozeUntil);
  }
});
