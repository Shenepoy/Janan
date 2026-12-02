import 'package:blood_pressure_app/features/medications/medication_timezone_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/timezone.dart' as timezone;

void main() {
  test('resolves the Asia/Kuwait timezone reported by Android', () {
    initializeMedicationTimezoneDatabase();

    expect(medicationTimezone('Asia/Kuwait').name, 'Asia/Kuwait');
  });

  test('a snooze in the second fall-back hour keeps its absolute deadline', () {
    initializeMedicationTimezoneDatabase();
    final deadline = DateTime.utc(2026, 10, 25, 1, 15);
    final berlin = medicationTimezone('Europe/Berlin');
    final first = timezone.TZDateTime.from(
      deadline.subtract(const Duration(hours: 1)),
      berlin,
    );
    final second = timezone.TZDateTime.from(deadline, berlin);
    expect((first.hour, first.minute), (second.hour, second.minute));
    expect(first.timeZoneOffset, const Duration(hours: 2));
    expect(second.timeZoneOffset, const Duration(hours: 1));

    final alarm = medicationAlarmDateTime(second);
    expect(alarm.location.name, 'Etc/UTC');
    expect((alarm.hour, alarm.minute), (1, 15));
    expect(alarm.millisecondsSinceEpoch, deadline.millisecondsSinceEpoch);
  });
}
