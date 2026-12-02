import 'dart:async';

import 'dart:io';
import 'dart:ui' as ui;

import 'package:blood_pressure_app/core/database/database_providers.dart';
import 'package:blood_pressure_app/core/database/health_database.dart';
import 'package:blood_pressure_app/core/database/native_database_setup.dart';
import 'package:blood_pressure_app/core/platform/app_platform.dart';
import 'package:blood_pressure_app/core/repository/powersync_blood_pressure_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_bodyweight_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_intake_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_medicine_repository.dart';
import 'package:blood_pressure_app/core/repository/powersync_note_repository.dart';
import 'package:blood_pressure_app/core/repository/repository_providers.dart';
import 'package:blood_pressure_app/core/settings/storage_providers.dart';
import 'package:blood_pressure_app/core/widgets/toast.dart';
import 'package:blood_pressure_app/data_util/consistent_future_builder.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/features/analytics/usage_analytics.dart';
import 'package:blood_pressure_app/features/bluetooth/ui/ble_launch_sync_host.dart';
import 'package:blood_pressure_app/features/debug/debug_data_server.dart';
import 'package:blood_pressure_app/features/health_connect/bp_sync_model.dart';
import 'package:blood_pressure_app/features/health_connect/health_connect_screen.dart';
import 'package:blood_pressure_app/features/health_connect/sync_model.dart';
import 'package:blood_pressure_app/features/health_connect/weight_sync_model.dart';
import 'package:blood_pressure_app/features/input/forms/add_entry_form.dart';
import 'package:blood_pressure_app/features/medications/medication_dose_alarms.dart';
import 'package:blood_pressure_app/features/medications/medication_reminder_providers.dart';
import 'package:blood_pressure_app/features/medications/medication_reminder_runtime.dart';
import 'package:blood_pressure_app/features/medications/medication_reminders_screens.dart';
import 'package:blood_pressure_app/features/medications/medication_widget_window.dart';
import 'package:blood_pressure_app/features/medications/medications_screen.dart';
import 'package:blood_pressure_app/features/nutrition/nutrition_screen.dart';
import 'package:blood_pressure_app/features/nutrition/water_reminders.dart';
import 'package:blood_pressure_app/features/onboarding/onboarding_screen.dart';
import 'package:blood_pressure_app/features/settings/app_settings.dart';
import 'package:blood_pressure_app/features/settings/export_import_screen.dart';
import 'package:blood_pressure_app/features/settings/graph_screen.dart';
import 'package:blood_pressure_app/features/settings/registry.dart';
import 'package:blood_pressure_app/features/shell/app_shell.dart';
import 'package:blood_pressure_app/features/shell/initial_route_stack.dart';
import 'package:blood_pressure_app/l10n/loaded_locale.dart';
import 'package:blood_pressure_app/l10n/western_digits.dart';
import 'package:blood_pressure_app/logging.dart';
import 'package:blood_pressure_app/model/bluetooth_input_mode.dart';
import 'package:blood_pressure_app/model/med_cache.dart';
import 'package:blood_pressure_app/model/storage/storage.dart';
import 'package:blood_pressure_app/screens/add_entry_screen.dart';
import 'package:blood_pressure_app/screens/error_reporting_screen.dart';
import 'package:blood_pressure_app/screens/home_screen.dart';
import 'package:blood_pressure_app/screens/settings_screen.dart';
import 'package:blood_pressure_app/screens/statistics_screen.dart';
import 'package:blood_pressure_app/screens/weight_screen.dart';
import 'package:blood_pressure_app/theme/app_fab_shape.dart';
import 'package:blood_pressure_app/theme/app_fonts.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_settings_framework/flutter_settings_framework.dart';
import 'package:health/health.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart';
import 'package:powersync/powersync.dart';
import 'package:receive_intent/receive_intent.dart';
import 'package:safaeh/safaeh.dart';
import 'package:sqflite/sqflite.dart';

/// Base class for the entire app.
class App extends ConsumerStatefulWidget {
  const App({super.key});

  @override
  ConsumerState<App> createState() => _AppState();
}

class _AppState extends ConsumerState<App> with Loggable {
  PowerSyncDatabase? _entryDB;
  final _healthSubscriptions = <StreamSubscription<dynamic>>[];
  final HomePresenceObserver _homePresence = HomePresenceObserver();
  final GlobalKey _launchSyncHostKey = GlobalKey();
  final GlobalKey _bootScopeKey = GlobalKey();

  Future<void>? _loadFuture;
  var _ready = false;
  var _ownsFileSettings = false;
  var _ownsDb = false;
  AppRoute _initialRoute = AppRoute.home;
  String? _widgetScheduleId;
  Rect? _widgetAnchor;

  FileSettingsLoader? _settingsLoader;
  ExportSettings? _exportSettings;
  CsvExportSettings? _csvExportSettings;
  PdfExportSettings? _pdfExportSettings;
  ExcelExportSettings? _xlsExportSettings;
  IntervalStoreManager? _intervalStorageManager;
  ExportColumnsManager? _exportColumnsManager;
  BloodPressureRepository? _bpRepo;
  NoteRepository? _noteRepo;
  MedicineRepository? _medRepo;
  MedicineIntakeRepository? _intakeRepo;
  BodyweightRepository? _weightRepo;
  MedCache? _medCache;

  @override
  void dispose() {
    for (final subscription in _healthSubscriptions) {
      unawaited(subscription.cancel());
    }
    if (_ownsDb) {
      _entryDB?.close();
    }
    _entryDB = null;
    if (_ownsFileSettings) {
      _exportSettings?.dispose();
      _csvExportSettings?.dispose();
      _pdfExportSettings?.dispose();
      _xlsExportSettings?.dispose();
      _intervalStorageManager?.dispose();
      _exportColumnsManager?.dispose();
    }
    _homePresence.dispose();
    super.dispose();
  }

  Future<void> _loadApp() async {
    if (!mounted) return;
    initializeNativeDatabaseFactory();
    if (WidgetsBinding.instance.platformDispatcher.defaultRouteName ==
        medicationWidgetRoute) {
      final intent = await ReceiveIntent.getInitialIntent();
      _widgetScheduleId = intent?.extra?['scheduleId'] as String? ?? '';
      _widgetAnchor = medicationWidgetAnchor(intent?.extra);
    }

    if (!kIsWeb && kDebugMode && (const bool.fromEnvironment('testing_mode'))) {
      final dbPath = await getDatabasesPath();
      try {
        for (final name in [
          HealthDatabase.legacyFileName,
          '${HealthDatabase.legacyFileName}-journal',
          '${HealthDatabase.legacyFileName}-wal',
          '${HealthDatabase.legacyFileName}-shm',
          HealthDatabase.legacyBackupName,
          HealthDatabase.fileName,
          '${HealthDatabase.fileName}-journal',
          '${HealthDatabase.fileName}-wal',
          '${HealthDatabase.fileName}-shm',
        ]) {
          final file = File(join(dbPath, name));
          if (file.existsSync()) file.deleteSync();
        }
      } on FileSystemException {
        // already gone
      }
      try {
        Directory(join(await getDatabasesPath(), 'settings'))
            .deleteSync(recursive: true);
      } on FileSystemException {
        // already gone
      }
      await FileSettingsLoader.clearPreferences();
    }

    try {
      _exportSettings = ref.read(exportSettingsProvider);
      _csvExportSettings = ref.read(csvExportSettingsProvider);
      _pdfExportSettings = ref.read(pdfExportSettingsProvider);
      _xlsExportSettings = ref.read(excelExportSettingsProvider);
      _intervalStorageManager = ref.read(intervalStoreManagerProvider);
      _exportColumnsManager = ref.read(exportColumnsManagerProvider);
      _settingsLoader = ref.read(fileSettingsLoaderProvider);
    } catch (_) {
      try {
        _settingsLoader = await FileSettingsLoader.load();
        _exportSettings = await _settingsLoader!.loadExportSettings();
        _csvExportSettings = await _settingsLoader!.loadCsvExportSettings();
        _pdfExportSettings = await _settingsLoader!.loadPdfExportSettings();
        _xlsExportSettings = await _settingsLoader!.loadXlsExportSettings();
        _intervalStorageManager = await _settingsLoader!
            .loadIntervalStorageManager();
        _exportColumnsManager = await _settingsLoader!
            .loadExportColumnsManager();
        _ownsFileSettings = true;
      } catch (e, stack) {
        await ErrorReporting.reportCriticalError(
          'Error loading settings from files',
          '$e\n$stack',
        );
      }
    }

    if (!mounted) return;
    try {
      // Prefer the root boot overrides. [Ref.exists] is false until the
      // provider is first read, so using it here opened a second PowerSync
      // client and a second repo set. Home watches the root repos;
      // AddEntryScreen writes the nested ones — subscribe() never fired.
      _entryDB = ref.read(healthDatabaseProvider);
      _bpRepo = ref.read(bloodPressureRepositoryProvider);
      _noteRepo = ref.read(noteRepositoryProvider);
      _medRepo = ref.read(medicineRepositoryProvider);
      _intakeRepo = ref.read(medicineIntakeRepositoryProvider);
      _weightRepo = ref.read(bodyweightRepositoryProvider);
    } on UnimplementedError {
      try {
        _entryDB = await HealthDatabase.open();
        _bpRepo = PowerSyncBloodPressureRepository(_entryDB!);
        _noteRepo = PowerSyncNoteRepository(_entryDB!);
        _medRepo = PowerSyncMedicineRepository(_entryDB!);
        _intakeRepo = PowerSyncMedicineIntakeRepository(_entryDB!);
        _weightRepo = PowerSyncBodyweightRepository(_entryDB!);
        _ownsDb = true;
      } catch (e, stack) {
        await ErrorReporting.reportCriticalError(
          'Error loading entry db',
          '$e\n$stack',
        );
      }
    } catch (e, stack) {
      await ErrorReporting.reportCriticalError(
        'Error loading entry db',
        '$e\n$stack',
      );
    }

    if (!mounted) return;
    if (_widgetScheduleId != null) {
      // The action window needs local repositories, not startup migrations,
      // Health Connect sync, or rebuilding every scheduled notification.
      _medCache = ref.read(medCacheProvider);
      setState(() => _ready = true);
      return;
    }
    final settings = ref.read(appSettingsProvider);
    try {
      if (settings.allowMissingValues && settings.validateInputs) {
        await ref.updateSetting(validateInputsSetting, false);
      }

      if (!mounted) return;
      if (settings.lastVersion <= 55 &&
          settings.bleInput == BluetoothInputMode.oldBluetoothInput) {
        await ref.updateSetting(
          bleInputSetting,
          BluetoothInputMode.newBluetoothInputCrossPlatform.name,
        );
      }
      if (!mounted) return;
      if (settings.bleInput != BluetoothInputMode.disabled) {
        await ref.updateSetting(bluetoothMeasurementsEnabledSetting, true);
      }

      final buildNumber = int.parse(
        (await PackageInfo.fromPlatform()).buildNumber,
      );
      if (!mounted) return;
      if (settings.lastVersion <= 57 &&
          settings.knownBleDev.isNotEmpty &&
          settings.bleInput != BluetoothInputMode.disabled) {
        await ref.updateSetting(syncBluetoothOnLaunchSetting, true);
      }
      if (!mounted) return;
      await ref.updateSetting(
        lastVersionSetting,
        buildNumber < 58 ? 58 : buildNumber,
      );

      _intervalStorageManager!.mainPage.setToMostRecentInterval();
    } catch (e, stack) {
      await ErrorReporting.reportCriticalError(
        'Error performing upgrades:',
        '$e\n$stack',
      );
    }

    if (!kIsWeb) {
      final dbPath = await getDatabasesPath();
      if (File(join(dbPath, 'config.db')).existsSync()) {
        File(join(dbPath, 'config.db')).deleteSync();
      }
      if (File(join(dbPath, 'config.db-journal')).existsSync()) {
        File(join(dbPath, 'config.db-journal')).deleteSync();
      }
    }

    if (!mounted) return;
    final hc = ref.read(appSettingsProvider);
    AppRoute initialRoute = AppRoute.home;
    if (!hc.onboardingCompleted) {
      initialRoute = AppRoute.onboarding;
    } else if (hc.startWithAddMeasurementPage && hc.bloodPressureEnabled) {
      initialRoute = AppRoute.add;
    }
    if (hc.onboardingCompleted && AppPlatform.isAndroid) {
      try {
        final intent = await ReceiveIntent.getInitialIntent();
        logInfo('Received intent: $intent');
        if (intent?.extra?['route'] == medicationWidgetRoute) {
          _widgetScheduleId = intent?.extra?['scheduleId'] as String? ?? '';
        }
        if (hc.medicineFeatureEnabled &&
            intent?.extra?['route'] == AppRoute.medicationToday.path) {
          initialRoute = AppRoute.medicationToday;
        } else if (intent?.extra?['route'] == AppRoute.nutrition.path) {
          initialRoute = AppRoute.nutrition;
        } else if (intent?.action ==
            'android.intent.action.VIEW_PERMISSION_USAGE') {
          switch (intent!
              .extra?['android.intent.extra.PERMISSION_GROUP_NAME']) {
            case 'android.permission-group.HEALTH':
              initialRoute = AppRoute.settingsHealthConnect;
              break;
            case 'android.permission-group.NEARBY_DEVICES':
              initialRoute = AppRoute.settings;
              break;
          }
        }
      } on PlatformException {
        // Don't try too hard
      }
    }
    if (hc.medicineFeatureEnabled &&
        hc.onboardingCompleted &&
        AppPlatform.isAndroid &&
        await MedicationReminderRuntime.instance.launchedFromNotification) {
      initialRoute = AppRoute.medicationToday;
    }

    if (!mounted) return;
    try {
      _medCache = ref.read(medCacheProvider);
    } on UnimplementedError {
      _medCache = MedCache(_medRepo!, await _medRepo!.getAll());
    }
    try {
      await syncMedicationReminders(
        ref.read(medicationScheduleRepositoryProvider),
        hc,
        atStartup: true,
      );
    } catch (e, stack) {
      logWarning('Medication reminder refresh failed: $e\n$stack');
    }
    _initialRoute = initialRoute;
    if (mounted) {
      setState(() => _ready = true);
      if (!kIsWeb) unawaited(_startHealthConnect(hc));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        MedicationReminderRuntime.instance.flushPendingWidgetRoute();
      });
    }
  }

  /// Tracks local writes before starting optional Health Connect history sync.
  Future<void> _startHealthConnect(AppSettings settings) async {
    final health = Health();
    final weight = _listenForHealthWrites(
      _weightRepo!,
      (record) => (record.time.secondsSinceEpoch, record.weight),
      (_, readCurrent) async {
        bool enabled(AppSettings s) =>
            s.weightInput && s.syncWeightMeasurements;
        if (!await _canWriteHealth(health, [HealthDataType.WEIGHT], enabled)) {
          return;
        }
        final record = await readCurrent();
        if (record == null || !_healthWriteEnabled(enabled)) return;
        await health.writeHealthData(
          type: HealthDataType.WEIGHT,
          value: record.weight.kg,
          startTime: record.time,
          recordingMethod: RecordingMethod.manual,
        );
      },
    );
    final pressure = _listenForHealthWrites(
      _bpRepo!,
      (record) => (record.time.secondsSinceEpoch, (record.sys, record.dia)),
      (queued, readCurrent) async {
        if (queued.sys == null || queued.dia == null) return;
        bool enabled(AppSettings s) =>
            s.bloodPressureEnabled && s.syncPressureMeasurements;
        if (!await _canWriteHealth(health, [
          HealthDataType.BLOOD_PRESSURE_SYSTOLIC,
          HealthDataType.BLOOD_PRESSURE_DIASTOLIC,
        ], enabled)) {
          return;
        }
        final record = await readCurrent();
        final sys = record?.sys;
        final dia = record?.dia;
        if (record == null ||
            sys == null ||
            dia == null ||
            !_healthWriteEnabled(enabled)) {
          return;
        }
        await health.writeBloodPressure(
          systolic: sys.mmHg,
          diastolic: dia.mmHg,
          startTime: record.time,
        );
      },
    );
    try {
      if (!settings.useHealthConnect || !settings.syncOnAppStart) return;
      if (settings.bloodPressureEnabled && settings.syncPressureMeasurements) {
        logInfo('Syncing blood pressure measurements');
        await _syncHealthOnStartup(
          BPSyncModel(
            bpRepo: _bpRepo!,
            health: health,
            onSynchronized: pressure.synchronized,
            hasPendingLocalWrite: pressure.hasPendingWrite,
            canContinue: () => _healthWriteEnabled(
              (s) =>
                  s.syncOnAppStart &&
                  s.bloodPressureEnabled &&
                  s.syncPressureMeasurements,
            ),
          ),
        );
      }
      if (!mounted) return;
      final current = ref.read(appSettingsProvider);
      if (current.useHealthConnect &&
          current.syncOnAppStart &&
          current.weightInput &&
          current.syncWeightMeasurements) {
        logInfo('Syncing weight measurements');
        await _syncHealthOnStartup(
          WeightSyncModel(
            weightRepo: _weightRepo!,
            health: health,
            onSynchronized: weight.synchronized,
            hasPendingLocalWrite: weight.hasPendingWrite,
            canContinue: () => _healthWriteEnabled(
              (s) =>
                  s.syncOnAppStart && s.weightInput && s.syncWeightMeasurements,
            ),
          ),
        );
      }
    } finally {
      pressure.finish();
      weight.finish();
    }
  }

  ({
    void Function(T) synchronized,
    bool Function(int) hasPendingWrite,
    void Function() finish,
  })
  _listenForHealthWrites<T>(
    Repository<T> repository,
    (int, Object) Function(T) key,
    Future<void> Function(T, Future<T?> Function()) upload,
  ) {
    var starting = true;
    final pending = <int, T>{};
    final synchronized = <(int, Object)>{};
    var tail = Future<void>.value();
    void send(T record) {
      tail = tail
          .then((_) {
            final queued = key(record);
            return upload(
              record,
              () => currentHealthRecord(
                repository,
                queued.$1,
                (current) => key(current) == queued,
              ),
            );
          })
          .catchError((Object error, StackTrace stack) {
            Log.warning(
              'Health Connect record upload failed',
              error: error,
              stackTrace: stack,
            );
          });
    }

    _healthSubscriptions.add(
      repository.subscribe().listen((record) {
        if (!mounted || record == null) return;
        if (starting) {
          pending[key(record).$1] = record;
        } else {
          send(record);
        }
      }),
    );
    return (
      synchronized: (record) => synchronized.add(key(record)),
      hasPendingWrite: pending.containsKey,
      finish: () {
        starting = false;
        if (mounted) {
          for (final record in pending.values) {
            if (!synchronized.contains(key(record))) send(record);
          }
        }
        pending.clear();
        synchronized.clear();
      },
    );
  }

  Future<bool> _canWriteHealth(
    Health health,
    List<HealthDataType> types,
    bool Function(AppSettings) enabled,
  ) async {
    if (!_healthWriteEnabled(enabled)) return false;
    final granted = await health.requestPermissionsIfMissing(
      types,
      HealthDataAccess.WRITE,
    );
    if (!granted) logWarning('Health Connect write permissions not granted');
    return granted && _healthWriteEnabled(enabled);
  }

  bool _healthWriteEnabled(bool Function(AppSettings) enabled) {
    if (!mounted) return false;
    final settings = ref.read(appSettingsProvider);
    return settings.useHealthConnect && enabled(settings);
  }

  Future<void> _syncHealthOnStartup(SyncModel model) async {
    try {
      await model.sync();
    } catch (error, stackTrace) {
      Log.warning(
        'Health Connect startup sync failed',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      model.dispose();
    }
  }

  Widget _bootScope() => ProviderScope(
    key: _bootScopeKey,
    overrides: [
      healthDatabaseProvider.overrideWithValue(_entryDB!),
      // Same instances as Health Connect / MedCache; subscribe() is per object.
      bloodPressureRepositoryProvider.overrideWithValue(_bpRepo!),
      noteRepositoryProvider.overrideWithValue(_noteRepo!),
      medicineRepositoryProvider.overrideWithValue(_medRepo!),
      medicineIntakeRepositoryProvider.overrideWithValue(_intakeRepo!),
      bodyweightRepositoryProvider.overrideWithValue(_weightRepo!),
      fileSettingsLoaderProvider.overrideWithValue(_settingsLoader),
      exportSettingsProvider.overrideWithValue(_exportSettings!),
      csvExportSettingsProvider.overrideWithValue(_csvExportSettings!),
      pdfExportSettingsProvider.overrideWithValue(_pdfExportSettings!),
      excelExportSettingsProvider.overrideWithValue(_xlsExportSettings!),
      intervalStoreManagerProvider.overrideWithValue(_intervalStorageManager!),
      exportColumnsManagerProvider.overrideWithValue(_exportColumnsManager!),
      medCacheProvider.overrideWithValue(_medCache!),
    ],
    child: WaterReminderHost(
      child: _AppRoot(
        initialRoute: _initialRoute,
        widgetScheduleId: _widgetScheduleId,
        widgetAnchor: _widgetAnchor,
        homePresence: _homePresence,
        launchSyncHostKey: _launchSyncHostKey,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    if (_ready && _entryDB != null) return _bootScope();
    // Startup migrations update settings providers after this build completes.
    _loadFuture ??= Future<void>(_loadApp);
    return ConsistentFutureBuilder(
      future: _loadFuture!,
      cacheFuture: true,
      onWaiting: const SizedBox.shrink(),
      onData: (context, _) => _bootScope(),
    );
  }
}

class _AppRoot extends ConsumerStatefulWidget {
  const _AppRoot({
    required this.initialRoute,
    required this.homePresence,
    required this.launchSyncHostKey,
    this.widgetScheduleId,
    this.widgetAnchor,
  });

  final AppRoute initialRoute;
  final String? widgetScheduleId;
  final Rect? widgetAnchor;
  final HomePresenceObserver homePresence;
  final GlobalKey launchSyncHostKey;

  @override
  ConsumerState<_AppRoot> createState() => _AppRootState();
}

class _AppRootState extends ConsumerState<_AppRoot>
    with WidgetsBindingObserver {
  final _widgetWindowObserver = MedicationWidgetWindowObserver();

  UsageAnalytics? _startedAnalytics;
  final _settingsSearchOpen = ValueNotifier<bool>(false);
  final _shellNavigation = ShellNavigationController();
  StreamSubscription<MedicineIntake?>? _intakeClaims;
  DebugDataServer? _debugServer;
  String? _syncedReminderLocale;
  String? _appliedAppLocaleKey;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.widgetScheduleId != null) {
      medicationWidgetWindowChannel.setMethodCallHandler((call) async {
        if (call.method != 'open' || !mounted) return;
        final launch = Map<Object?, Object?>.from(call.arguments as Map);
        ref.invalidate(medicationSchedulesProvider);
        ref.invalidate(homeMedicationOccurrencesProvider);
        ref.invalidate(medicationWidgetOccurrencesProvider);
        final navigator = medicationNavigatorKey.currentState;
        if (navigator == null) return;
        navigator.popUntil((route) => route.isFirst);
        unawaited(
          showMedicationWidgetPanel(
            navigator.overlay!.context,
            launch['scheduleId'] as String? ?? '',
            anchor: medicationWidgetAnchor(launch),
          ),
        );
      });
    }
    MedicationReminderRuntime.instance.openNutrition = () {
      medicationNavigatorKey.currentState?.popUntil((route) => route.isFirst);
      _shellNavigation.open(ShellTab.nutrition);
    };
    if (kDebugMode) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final enabled = ref
            .read(settingsProvidersProvider)
            .controller
            .get(debugDataServerSetting);
        unawaited(_setDebugServer(enabled));
      });
    }
    _intakeClaims = ref
        .read(medicineIntakeRepositoryProvider)
        .subscribe()
        .listen((intake) {
          if (!mounted) return;
          final settings = ref.read(appSettingsProvider);
          final occurrenceId = intake?.occurrenceId;
          if (!settings.shiftMissedDoseTimes && occurrenceId == null) return;
          ref.invalidate(homeMedicationOccurrencesProvider);
          ref.invalidate(todayMedicationOccurrencesProvider);
          ref.invalidate(medicationDayProvider);
          if (settings.shiftMissedDoseTimes) {
            unawaited(_refreshMedicationRuntime());
          } else if (occurrenceId != null) {
            unawaited(
              reconcileClaimedMedicationDoseAlarm(
                ref.read(medicationScheduleRepositoryProvider),
                MedicationReminderRuntime.instance,
                occurrenceId,
              ).catchError((Object error, StackTrace stack) {
                Log.warning(
                  'Medication alarm cancellation failed',
                  error: error,
                  stackTrace: stack,
                );
              }),
            );
          }
        });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    // A home widget uses its own Flutter engine and repository instances.
    // Re-read its writes when returning to an already-running app.
    ref.invalidate(medicationSchedulesProvider);
    ref.invalidate(homeMedicationOccurrencesProvider);
    ref.invalidate(todayMedicationOccurrencesProvider);
    ref.invalidate(medicationDayProvider);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (widget.widgetScheduleId != null) {
      medicationWidgetWindowChannel.setMethodCallHandler(null);
    }
    unawaited(_debugServer?.stop());
    _intakeClaims?.cancel();
    MedicationReminderRuntime.instance.openNutrition = null;
    _shellNavigation.dispose();
    _settingsSearchOpen.dispose();
    super.dispose();
  }

  Future<void> _setDebugServer(bool enabled) async {
    if (!kDebugMode) return;
    if (!enabled) {
      await _debugServer?.stop();
      return;
    }
    _debugServer ??= DebugDataServer(ref);
    await _debugServer!.start();
  }

  Future<void> _syncAndroidAppNameLocale(String languageKey) async {
    if (!AppPlatform.isAndroid) return;
    final tag = switch (languageKey) {
      'system' || '' => '',
      'zh' => 'zh-CN',
      _ => languageKey,
    };
    try {
      await const MethodChannel('com.shenepoy.janan/app_locale')
          .invokeMethod<void>('set', {'tag': tag});
    } on MissingPluginException {
      // Desktop and tests do not expose the Android locale channel.
    } on PlatformException {
      // A locale the system rejects must not block the in-app language.
    }
  }

  Future<void> _refreshMedicationRuntime() async {
    try {
      await syncMedicationReminders(
        ref.read(medicationScheduleRepositoryProvider),
        ref.read(appSettingsProvider),
      );
    } catch (error, stack) {
      debugPrint('Medication reminder refresh failed: $error\n$stack');
    }
  }

  Widget _shell(ShellTab tab) => AppShell(
    navigation: _shellNavigation,
    nutritionPage: const NutritionScreen(embedded: true),
    homePresence: widget.homePresence,
    initialTab: tab,
    settingsSearchOpen: _settingsSearchOpen,
    onSettingsSearch: () =>
        _settingsSearchOpen.value = !_settingsSearchOpen.value,
    pages: [
      const AppHome(),
      const WeightScreen(),
      const StatisticsScreen(),
      SettingsPage(searchOpen: _settingsSearchOpen, showAppBar: false),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final analytics = ref.watch(usageAnalyticsProvider);
    if (!identical(analytics, _startedAnalytics)) {
      _startedAnalytics = analytics;
      unawaited(analytics.capture(UsageEvent.appOpened));
    }
    final settings = ref.watch(appSettingsProvider);
    if (kDebugMode) {
      ref.listen(
        ref.watch(settingsProvidersProvider).provider(debugDataServerSetting),
        (previous, next) => unawaited(_setDebugServer(next)),
      );
    }
    ref.listen(appSettingsProvider, (previous, next) {
      if (previous == null) return;
      final remindersChanged =
          previous.medicineFeatureEnabled != next.medicineFeatureEnabled ||
          previous.medicationNotificationsEnabled !=
              next.medicationNotificationsEnabled ||
          previous.overdueReminderCount != next.overdueReminderCount ||
          previous.overdueReminderIntervalMinutes !=
              next.overdueReminderIntervalMinutes ||
          previous.shiftMissedDoseTimes != next.shiftMissedDoseTimes ||
          previous.missedDoseShiftLimitMinutes !=
              next.missedDoseShiftLimitMinutes ||
          previous.dueIndicatorDivisor != next.dueIndicatorDivisor ||
          previous.showAllReminderRings != next.showAllReminderRings;
      if (remindersChanged) {
        unawaited(_refreshMedicationRuntime());
      }
    });
    final languageKey = settings.languageKey;
    if (_appliedAppLocaleKey != languageKey) {
      _appliedAppLocaleKey = languageKey;
      unawaited(_syncAndroidAppNameLocale(languageKey));
    }
    final locale = loadedAppLocale(context);
    final localeTag = locale.toLanguageTag();
    if (_syncedReminderLocale != localeTag) {
      final hadLocale = _syncedReminderLocale != null;
      _syncedReminderLocale = localeTag;
      if (hadLocale) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || context.locale.toLanguageTag() != localeTag) return;
          unawaited(_refreshMedicationRuntime());
        });
      }
    }
    final routes = {
      AppRoute.onboarding.path: (_) =>
          OnboardingScreen(firstRun: !settings.onboardingCompleted),
      AppRoute.home.path: (_) => _shell(
        widget.initialRoute == AppRoute.nutrition
            ? ShellTab.nutrition
            : ShellTab.home,
      ),
      AppRoute.add.path: (_) => settings.bloodPressureEnabled
          ? const AddEntryScreen(kind: AddEntryKind.bloodPressure)
          : _shell(ShellTab.home),
      AppRoute.addWeight.path: (_) => settings.weightInput
          ? const AddEntryScreen(kind: AddEntryKind.weight)
          : _shell(ShellTab.home),
      AppRoute.addMedicine.path: (_) => settings.medicineFeatureEnabled
          ? const AddEntryScreen(kind: AddEntryKind.medicine)
          : _shell(ShellTab.home),
      AppRoute.weight.path: (_) => settings.weightInput
          ? _shell(ShellTab.weight)
          : _shell(ShellTab.home),
      AppRoute.statistics.path: (_) => settings.bloodPressureEnabled
          ? _shell(ShellTab.statistics)
          : _shell(ShellTab.home),
      AppRoute.settings.path: (_) => _shell(ShellTab.settings),
      AppRoute.settingsExport.path: (_) => const ExportImportScreen(),
      AppRoute.settingsGraph.path: (_) => settings.bloodPressureEnabled
          ? const GraphScreen()
          : _shell(ShellTab.home),
      AppRoute.settingsHealthConnect.path: (_) => const HealthConnectScreen(),
      AppRoute.settingsMedications.path: (_) => settings.medicineFeatureEnabled
          ? const MedicationsScreen(initialTab: MedicationTab.medicines)
          : _shell(ShellTab.home),
      AppRoute.medicationSchedules.path: (_) => settings.medicineFeatureEnabled
          ? const MedicationsScreen(initialTab: MedicationTab.reminders)
          : _shell(ShellTab.home),
      AppRoute.medicationToday.path: (_) => settings.medicineFeatureEnabled
          ? const MedicationsScreen()
          : _shell(ShellTab.home),
    };
    final isRtl = locale.languageCode == 'ar';
    return SafaehTheme(
      data: const SafaehThemeData(
        tabletBreakpoint: 600,
        dialogMaxWidth: 560,
        sheetTemplate: SafaehSheetTemplateStyle(
          padding: EdgeInsets.fromLTRB(20, 8, 20, 20),
          surfaceColor: Colors.white,
        ),
        floatingAppearance: SafaehFloatingAppearance(
          style: SafaehFloatingSurfaceStyle.glass,
        ),
      ),
      child: MaterialApp(
        navigatorKey: medicationNavigatorKey,
        title: 'Janan',
        onGenerateTitle: (context) => 'title'.tr(),
        theme: _buildTheme(
          ColorScheme.fromSeed(seedColor: settings.accentColor),
          locale,
        ),
        darkTheme: _buildTheme(
          ColorScheme.fromSeed(
            seedColor: settings.accentColor,
            brightness: Brightness.dark,
          ),
          locale,
        ),
        themeMode: settings.themeMode,
        localizationsDelegates: withWesternDigits(
          context.localizationDelegates,
        ),
        supportedLocales: context.supportedLocales,
        locale: locale,
        debugShowCheckedModeBanner: false,
        navigatorObservers: [
          widget.homePresence,
          if (widget.widgetScheduleId != null) _widgetWindowObserver,
        ],
        builder: (context, child) {
          final directed = Directionality(
            textDirection: isRtl ? ui.TextDirection.rtl : ui.TextDirection.ltr,
            child: child ?? const SizedBox.shrink(),
          );
          return SafaehFeedbackHost(
            itemWidthBuilder: toastItemWidth,
            relayout: widget.homePresence,
            bottomInsetBuilder: (context) => toastBottomInset(
              context,
              shellNavVisible: widget.homePresence.shellNavVisible,
            ),
            child: BleLaunchSyncHost(
              key: widget.launchSyncHostKey,
              homePresence: widget.homePresence,
              // Upstream Markdown/logging still read the legacy inherited theme.
              // ignore: deprecated_member_use
              child: MaterialUiCompatibilityBridge(child: directed),
            ),
          );
        },
        // A water notification selects the root shell tab. Creating both /
        // and /nutrition would mount two shells sharing the interval picker.
        initialRoute: widget.initialRoute == AppRoute.nutrition
            ? AppRoute.home.path
            : widget.initialRoute.path,
        onGenerateInitialRoutes: widget.widgetScheduleId != null
            ? (_) => medicationWidgetInitialRoutes(
                widget.widgetScheduleId!,
                anchor: widget.widgetAnchor,
              )
            : widget.initialRoute == AppRoute.medicationToday
            ? (name) => initialRouteStack(name, routes)
            : null,
        routes: routes,
      ),
    );
  }

  ThemeData _buildTheme(ColorScheme colorScheme, Locale locale) {
    final inputBorder = OutlineInputBorder(
      borderSide: BorderSide(
        width: 3,
        color: (colorScheme.brightness == Brightness.dark)
            ? colorScheme.outlineVariant
            : colorScheme.outline,
      ),
      borderRadius: BorderRadius.circular(20),
    );

    return ThemeData(
      colorScheme: colorScheme,
      fontFamilyFallback: appFontFallbacks(locale),
      useMaterial3: true,
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        shape: appFabShape,
        backgroundColor: colorScheme.primary,
        foregroundColor: colorScheme.onPrimary,
      ),
      inputDecorationTheme: InputDecorationTheme(
        errorMaxLines: 5,
        border: inputBorder,
        enabledBorder: inputBorder,
      ),
      scaffoldBackgroundColor: colorScheme.brightness == Brightness.dark
          ? Colors.black
          : Colors.white,
      appBarTheme: const AppBarTheme(
        centerTitle: true,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.only(
            bottomRight: Radius.circular(15),
            bottomLeft: Radius.circular(15),
          ),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    );
  }
}

enum AppRoute {
  onboarding('/onboarding'),
  home('/'),
  nutrition('/nutrition'),
  add('/add'),
  addWeight('/add-weight'),
  addMedicine('/add-medicine'),
  weight('/weight'),
  statistics('/statistics'),
  settings('/settings'),
  settingsExport('/settings/export'),
  settingsGraph('/settings/graph'),
  settingsHealthConnect('/settings/healthConnect'),
  settingsMedications('/settings/medications'),
  medicationSchedules('/medications'),
  medicationToday('/medications/today');

  const AppRoute(this.path);

  final String path;

  String get name => path;
}
