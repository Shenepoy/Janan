import 'package:blood_pressure_app/domain/medication_unit.dart';
import 'package:blood_pressure_app/domain/medicine.dart';

/// Extra instruction shown with a dose reminder.
enum MedicationDoseTiming {
  /// No additional meal or daypart instruction.
  anytime,

  /// Take before eating.
  beforeFood,

  /// Take with food.
  withFood,

  /// Take after eating.
  afterFood,

  /// Take when waking up.
  onWaking,

  /// Take before going to sleep.
  beforeSleep,
}

/// Lifecycle state for a recurring medication schedule.
enum MedicationScheduleState { active, paused, ended }

/// A recurring instruction for taking a medicine.
class MedicationSchedule {
  const MedicationSchedule({
    this.id,
    required this.medicineId,
    required this.medicine,
    required this.doseAmount,
    required this.doseUnit,
    required this.timeMinutes,
    this.doseTimings = const [],
    required this.weekdays,
    this.startDate,
    this.endDate,
    this.state = MedicationScheduleState.active,
    this.shiftMissedDoseTimes,
    this.dueIndicatorDivisor,
  });

  final String? id;
  final String medicineId;
  final Medicine medicine;
  final double doseAmount;
  final MedicationUnit doseUnit;

  /// Minutes after local midnight for each dose time.
  final List<int> timeMinutes;

  /// Optional instruction corresponding to each entry in [timeMinutes].
  ///
  /// Missing entries from older schedules default to [MedicationDoseTiming.anytime].
  final List<MedicationDoseTiming> doseTimings;

  /// Timing instruction associated with a scheduled local minute.
  MedicationDoseTiming timingForMinute(int minute) {
    final index = timeMinutes.indexOf(minute);
    return index < 0 || index >= doseTimings.length
        ? MedicationDoseTiming.anytime
        : doseTimings[index];
  }

  /// ISO weekday numbers, Monday = 1 through Sunday = 7.
  final Set<int> weekdays;
  final DateTime? startDate;
  final DateTime? endDate;
  final MedicationScheduleState state;

  /// Whether a missed dose moves later times for this reminder.
  ///
  /// Null follows the app setting. True forces the move. False keeps the
  /// saved times.
  final bool? shiftMissedDoseTimes;

  /// Share of this dose gap that keeps the red due flash.
  ///
  /// Null follows the app setting. 3 means one third, so a daily dose flashes
  /// for 8 hours.
  final int? dueIndicatorDivisor;

  /// Whether this schedule currently creates upcoming doses.
  bool get active => state == MedicationScheduleState.active;

  /// The eligible wall-clock slots and actual instants for a local calendar day.
  Iterable<({String id, int minute, DateTime at})> slotsOn(
    DateTime date,
  ) sync* {
    final scheduleId = id;
    final day = _localDate(date);
    final start = startDate;
    final end = endDate;
    if (scheduleId == null ||
        !active ||
        !weekdays.contains(day.weekday) ||
        (start != null && day.isBefore(_localDate(start))) ||
        (end != null && day.isAfter(_localDate(end)))) {
      return;
    }
    for (final minute in timeMinutes) {
      if (minute < 0 || minute >= 1440) continue;
      yield (
        id: medicationDoseOccurrenceId(scheduleId, day, minute: minute),
        minute: minute,
        at: medicationDoseClockTime(day, minute),
      );
    }
  }

  /// The app setting applies when this reminder has no override.
  bool movesAfterMissedDose(bool appSetting) =>
      shiftMissedDoseTimes ?? appSetting;

  /// Divisor for the due flash. A null override uses [appDivisor].
  int dueIndicatorDivisorFor(int appDivisor) {
    final override = dueIndicatorDivisor;
    if (override != null && override >= 2) return override;
    return appDivisor >= 2 ? appDivisor : 3;
  }

  /// Returns this schedule with [state] changed.
  MedicationSchedule copyWith({
    MedicationScheduleState? state,
    Object? shiftMissedDoseTimes = _keepShiftOverride,
    Object? dueIndicatorDivisor = _keepDueDivisor,
  }) => MedicationSchedule(
    id: id,
    medicineId: medicineId,
    medicine: medicine,
    doseAmount: doseAmount,
    doseUnit: doseUnit,
    timeMinutes: timeMinutes,
    doseTimings: doseTimings,
    weekdays: weekdays,
    startDate: startDate,
    endDate: endDate,
    state: state ?? this.state,
    shiftMissedDoseTimes: identical(shiftMissedDoseTimes, _keepShiftOverride)
        ? this.shiftMissedDoseTimes
        : shiftMissedDoseTimes as bool?,
    dueIndicatorDivisor: identical(dueIndicatorDivisor, _keepDueDivisor)
        ? this.dueIndicatorDivisor
        : dueIndicatorDivisor as int?,
  );
}

DateTime _localDate(DateTime date) => DateTime(date.year, date.month, date.day);

/// Resolves a configured wall-clock slot in the current device time zone.
DateTime medicationDoseClockTime(DateTime day, int minute) =>
    DateTime(day.year, day.month, day.day, minute ~/ 60, minute % 60);

const _keepShiftOverride = Object();
const _keepDueDivisor = Object();

/// One scheduled dose on a particular local date and time.
class DoseOccurrence {
  const DoseOccurrence({
    required this.id,
    required this.schedule,
    required this.scheduledAt,
    required this.status,
    this.snoozeUntil,
    this.takenAt,
  });

  final String id;
  final MedicationSchedule schedule;
  final DateTime scheduledAt;
  final String status;
  final DateTime? snoozeUntil;
  final DateTime? takenAt;

  /// The agenda day, which survives a time-zone change after recording a dose.
  DateTime get plannedDay =>
      parseMedicationDoseOccurrenceId(id)?.day ?? _localDate(scheduledAt);

  /// The configured minute, even when the actual time falls after a DST gap.
  int get plannedMinute =>
      parseMedicationDoseOccurrenceId(id)?.minute ??
      scheduledAt.hour * 60 + scheduledAt.minute;

  /// An unrecorded dose is a missing log, not a claim that the dose was missed.
  String statusAt(DateTime now) {
    if (status == 'snoozed' &&
        snoozeUntil != null &&
        now.isBefore(snoozeUntil!)) {
      return 'snoozed';
    }
    if ((status == 'pending' || status == 'snoozed') &&
        now.isAfter(scheduledAt.add(const Duration(hours: 2)))) {
      return 'unrecorded';
    }
    return status == 'snoozed' ? 'pending' : status;
  }
}

/// The open scheduled dose a manual log should satisfy, if one is close enough.
///
/// [open] rows are still pending, snoozed, or unrecorded. The match is the
/// unique scheduled time nearest [intakeUnix] within [windowSeconds]. Ties
/// leave the intake standalone.
String? closestOpenDoseId(
  Iterable<({String id, int scheduledUnix})> open,
  int intakeUnix, {
  int windowSeconds = 12 * 60 * 60,
}) {
  String? bestId;
  var bestDistance = windowSeconds + 1;
  for (final row in open) {
    final distance = (row.scheduledUnix - intakeUnix).abs();
    if (distance > windowSeconds || distance > bestDistance) continue;
    if (distance == bestDistance) {
      if (row.id != bestId) bestId = null;
    } else {
      bestDistance = distance;
      bestId = row.id;
    }
  }
  return bestId;
}

/// Stable ID for one local dose slot. Pass the configured minute before a DST
/// gap can normalize the actual time.
String medicationDoseOccurrenceId(
  String scheduleId,
  DateTime localDate, {
  int? minute,
}) {
  final key =
      '${localDate.year.toString().padLeft(4, '0')}-'
      '${localDate.month.toString().padLeft(2, '0')}-'
      '${localDate.day.toString().padLeft(2, '0')}';
  return '$scheduleId.$key.${minute ?? localDate.hour * 60 + localDate.minute}';
}

/// Decodes the configured minute without constructing a time in a DST gap.
({String scheduleId, DateTime day, int minute})?
parseMedicationDoseOccurrenceId(String occurrenceId) {
  final parts = occurrenceId.split('.');
  if (parts.length < 3) return null;
  final minute = int.tryParse(parts.last);
  final day = DateTime.tryParse(parts[parts.length - 2]);
  if (minute == null || minute < 0 || minute >= 1440 || day == null) {
    return null;
  }
  final scheduleId = parts.sublist(0, parts.length - 2).join('.');
  return (scheduleId: scheduleId, day: day, minute: minute);
}
