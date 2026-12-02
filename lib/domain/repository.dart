import 'package:blood_pressure_app/domain/blood_pressure_record.dart';
import 'package:blood_pressure_app/domain/bodyweight_record.dart';
import 'package:blood_pressure_app/domain/date_range.dart';
import 'package:blood_pressure_app/domain/medication_schedule.dart';
import 'package:blood_pressure_app/domain/medicine.dart';
import 'package:blood_pressure_app/domain/medicine_intake.dart';
import 'package:blood_pressure_app/domain/note.dart';
import 'package:blood_pressure_app/domain/units/weight.dart';

/// High-level access to stored health records.
abstract class Repository<T> {
  /// Adds a new value, replacing any existing value at the same time.
  Future<void> add(T value);

  /// Removes a value known to be in the repository.
  Future<void> remove(T value);

  /// Inclusively returns all values in the specified [range].
  Future<List<T>> get(DateRange range);

  /// Emits whenever the data changes.
  Stream<T?> subscribe();
}

/// Repository for [BloodPressureRecord]s.
abstract class BloodPressureRepository extends Repository<BloodPressureRecord> {
  /// Publishes a change committed by a separate transaction.
  void notifyExternalWrite([BloodPressureRecord? record]);

  /// Merges remote pressure values if the locally inspected reading is current.
  Future<void> mergeExternalPressure(
    BloodPressureRecord record, {
    required BloodPressureRecord? expected,
  });
}

/// Repository for [Note]s.
abstract class NoteRepository extends Repository<Note> {}

/// Repository for [BodyweightRecord]s.
abstract class BodyweightRepository extends Repository<BodyweightRecord> {
  /// Publishes a change committed by a separate transaction.
  void notifyExternalWrite([BodyweightRecord? record]);

  /// Merges a remote weight if the inspected value is current, preserving impedance.
  Future<void> mergeExternalWeight(
    BodyweightRecord record, {
    required BodyweightRecord? expected,
  });
}

/// Repository for [MedicineIntake]s.
abstract class MedicineIntakeRepository extends Repository<MedicineIntake> {
  /// Publishes a change committed by a separate transaction.
  void notifyExternalWrite([MedicineIntake? intake]);

  /// Records a planned dose and its outcome together. Persistent repositories
  /// resolve its identity from storage rather than relying on stale UI values.
  /// [takenAt] backdates an unrecorded dose; omitting it uses the current time.
  Future<void> recordScheduledDose(
    DoseOccurrence occurrence, {
    DateTime? takenAt,
  }) => add(
    MedicineIntake(
      time: takenAt ?? DateTime.now(),
      medicine: occurrence.schedule.medicine,
      dosis: Weight.mg(occurrence.schedule.doseAmount),
      occurrenceId: occurrence.id,
    ),
  );

  /// Returns the most recently used intake for each medicine, newest first.
  ///
  /// Implementations can override this to avoid loading the full history.
  Future<List<MedicineIntake>> getMostRecentlyUsed({int limit = 5}) async {
    if (limit <= 0) return <MedicineIntake>[];

    final intakes = await get(DateRange.all())
      ..sort((a, b) => b.time.compareTo(a.time));
    final used = <Medicine>{};
    final recent = <MedicineIntake>[];
    for (final intake in intakes) {
      if (!used.add(intake.medicine)) continue;
      recent.add(intake);
      if (recent.length == limit) break;
    }
    return recent;
  }
}

/// Local schedules and occurrence outcomes for scheduled medicine doses.
abstract class MedicationScheduleRepository {
  Future<void> _reminderPublications = Future<void>.value();

  /// Get all saved schedules, including paused and ended schedules.
  Future<List<MedicationSchedule>> getAll();

  /// Save a new schedule or update one with the same id.
  Future<MedicationSchedule> save(MedicationSchedule schedule);

  /// Get today's scheduled occurrences, materializing them if needed.
  Future<List<DoseOccurrence>> getOccurrences(DateTime date);

  /// Get doses recorded as taken whose scheduled time falls in [range].
  Future<List<DoseOccurrence>> getTakenOccurrences(DateRange range);

  /// Saved dose rows in [range], without creating missing ones.
  ///
  /// A day the app never opened has no row, so a miss from that day is not
  /// invented. Callers decide which statuses to keep.
  Future<List<DoseOccurrence>> getExistingOccurrences(DateRange range);

  /// Change an occurrence state and, when taken, add a linked medicine intake.
  /// [takenAt] overrides the recording time for a previously unrecorded dose.
  Future<void> setOccurrenceStatus(
    DoseOccurrence occurrence,
    String status, {
    DateTime? snoozeUntil,
    DateTime? takenAt,
  });

  /// Removes a schedule and its occurrences while preserving recorded intakes.
  Future<void> delete(String id);

  /// Removes every schedule and occurrence while preserving recorded intakes.
  Future<void> deleteAll() async {
    for (final schedule in await getAll()) {
      if (schedule.id case final id?) await delete(id);
    }
  }

  /// Orders platform reminder work without holding a diary write transaction.
  Future<T> withReminderPublication<T>(Future<T> Function() publish) {
    final result = _reminderPublications.then((_) => publish());
    _reminderPublications = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  /// Reads the current plan while holding the publication lock. Persistent
  /// repositories can override this to load schedules and doses atomically.
  Future<T> publishCurrentReminderPlan<T>(
    DateTime now,
    int days,
    Future<T> Function(List<MedicationSchedule>, List<DoseOccurrence>) publish,
  ) => withReminderPublication(() async {
    final schedules = await getAll();
    if (schedules.isEmpty) return publish(schedules, []);
    final today = DateTime(now.year, now.month, now.day);
    final history = await getExistingOccurrences(
      DateRange(
        start: DateTime(now.year, now.month, now.day - 14),
        end: today.subtract(const Duration(seconds: 1)),
      ),
    );
    final doses = <String, DoseOccurrence>{
      for (final dose in history) dose.id: dose,
    };
    for (var offset = 0; offset < days; offset++) {
      final day = DateTime(now.year, now.month, now.day + offset);
      for (final dose in await getOccurrences(day)) {
        doses[dose.id] = dose;
      }
    }
    return publish(schedules, doses.values.toList());
  });
}

/// Repository for medicines that are taken by the user.
abstract class MedicineRepository extends Repository<Medicine> {
  /// Edits a catalog medicine, merging into an identical active entry if needed.
  ///
  /// Historical intakes and completed dose instructions keep their snapshots.
  Future<void> update(Medicine original, Medicine replacement);

  /// Get medicines that have not been marked as removed.
  Future<List<Medicine>> getAll();

  /// Get active medicines in the order they were created.
  ///
  /// Implementations without creation metadata can preserve their repository
  /// order. This is used to fill quick-add choices when fewer than five
  /// medicines have an intake history.
  Future<List<Medicine>> getAllInCreationOrder() => getAll();
}
