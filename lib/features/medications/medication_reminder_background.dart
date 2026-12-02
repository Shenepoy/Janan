import 'dart:io';

import 'package:blood_pressure_app/core/database/health_database.dart';
import 'package:blood_pressure_app/core/repository/powersync_medication_schedule_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_intake_repository.dart';
import 'package:blood_pressure_app/features/medications/medication_reminder_runtime.dart';
import 'package:blood_pressure_app/features/medications/medication_reminders_screens.dart';
import 'package:blood_pressure_app/features/settings/app_settings.dart';
import 'package:blood_pressure_app/features/settings/registry.dart';
import 'package:blood_pressure_app/features/settings/storage/coercing_settings_storage.dart';
import 'package:blood_pressure_app/l10n/app_locales.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_settings_framework/flutter_settings_framework.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

const _completion = MethodChannel('com.shenepoy.janan/medication_reminder_job');

/// Rebuilds Android alarms and the widget after the device changes time zone.
@pragma('vm:entry-point')
Future<void> runMedicationReminderRefresh() async {
  WidgetsFlutterBinding.ensureInitialized();
  var success = false;
  try {
    final directory = await getDatabasesPath();
    if (File(path.join(directory, HealthDatabase.fileName)).existsSync()) {
      await _refreshSavedReminders(directory);
    }
    success = true;
  } catch (error, stack) {
    debugPrint('Background medication reminder refresh failed: $error\n$stack');
  } finally {
    await _completion.invokeMethod<void>('finished', success);
  }
}

Future<void> _refreshSavedReminders(String directory) async {
  final prefs = await SharedPreferences.getInstance();
  final registry = createAppSettingsRegistry();
  Future<AppSettings> readSettings() async {
    await prefs.reload();
    final controller = SettingsController(
      registry: registry,
      storage: CoercingSettingsStorage(
        SharedPreferencesStorage.withPrefs(prefs),
      ),
    );
    try {
      await controller.init();
      return AppSettings.fromController(controller);
    } finally {
      controller.dispose();
    }
  }

  final settings = await readSettings();
  final configuredLocale = localeFromLanguageKey(settings.languageKey);
  final locale = basicLocaleListResolution(
    configuredLocale == null
        ? WidgetsBinding.instance.platformDispatcher.locales
        : [configuredLocale],
    appSupportedLocales,
  );
  const translations = RootBundleAssetLoader();
  final fallback = await translations.load(
    'assets/translations',
    const Locale('en'),
  );
  final localized = locale == const Locale('en')
      ? null
      : await translations.load('assets/translations', locale);

  final database = await HealthDatabase.open(directory: directory);
  try {
    final repository = PowerSyncMedicationScheduleRepository(
      database,
      PowerSyncMedicineIntakeRepository(database),
    );
    await MedicationReminderRuntime.instance.initialize(
      listenForWidgetIntents: false,
    );
    await withMedicationReminderTranslations({
      ...?fallback,
      ...?localized,
    }, () => syncMedicationRemindersInBackground(repository, readSettings));
  } finally {
    await database.close();
  }
}
