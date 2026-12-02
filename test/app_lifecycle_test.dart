import 'package:blood_pressure_app/features/settings/registry.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:blood_pressure_app/app.dart';
import 'package:blood_pressure_app/core/database/boot_health_store.dart';
import 'package:blood_pressure_app/core/database/database_providers.dart';
import 'package:blood_pressure_app/core/repository/repository_providers.dart';
import 'package:blood_pressure_app/core/settings/storage_providers.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/features/shell/app_shell.dart';
import 'package:blood_pressure_app/model/storage/storage.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_settings_framework/flutter_settings_framework.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'core/powersync_probe.dart';
import 'util.dart';

void main() {
  for (final pending in [false, true]) {
    testWidgets(
      pending
          ? 'pending Health Connect permission still allows local startup'
          : 'denied Health Connect permission still opens the local diary',
      (tester) async {
        final store = await _openLifecycleStore(tester);
        const health = MethodChannel('flutter_health');
        final calls = <String>[];
        final permission = Completer<bool>();
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(health, (call) async {
          calls.add(call.method);
          if (pending && call.method == 'requestAuthorization') {
            return permission.future;
          }
          return false;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(health, null));
        const camera = MethodChannel('tech.codegrowers.camera_cutout/events');
        messenger.setMockMethodCallHandler(camera, (_) async => null);
        addTearDown(() => messenger.setMockMethodCallHandler(camera, null));
        final settings = await createTestSettings(
          TestSettingsSeed(
            onboardingCompleted: true,
            startWithAddMeasurementPage: false,
            useHealthConnect: true,
            syncOnAppStart: true,
            bloodPressureEnabled: true,
            syncPressureMeasurements: true,
            weightInput: false,
            medicineFeatureEnabled: false,
          ),
        );
        await _mountLifecycleApp(tester, store, settings);
        for (var i = 0; i < 100; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          });
          if (find.byType(AppShell).evaluate().isNotEmpty) break;
        }
        final opened = find.byType(AppShell).evaluate().isNotEmpty;
        final text = find
            .byType(Text)
            .evaluate()
            .map((element) => (element.widget as Text).data)
            .join(' | ');
        permission.complete(false);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pumpWidget(const SizedBox.shrink());
        expect(calls, contains('requestAuthorization'));
        expect(opened, isTrue, reason: text);
      },
    );
  }

  for (final (
        description,
        deleteWhileQueued,
        disableMidBatch,
        enableLater,
        editDuringPressure,
      )
      in [
        (
          'startup sync forwards weights saved during its first upload',
          false,
          false,
          false,
          false,
        ),
        (
          'startup sync skips a queued weight deleted before upload',
          true,
          false,
          false,
          false,
        ),
        (
          'turning automatic weight sync off stops the startup batch',
          false,
          true,
          false,
          false,
        ),
        (
          'enabling Health Connect after startup starts live uploads',
          false,
          false,
          true,
          false,
        ),
        (
          'startup sync uploads a weight edited while pressure history loads',
          false,
          false,
          false,
          true,
        ),
      ]) {
    testWidgets(description, (tester) async {
      final store = await _openLifecycleStore(tester);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const health = MethodChannel('flutter_health');
      const info = MethodChannel('dev.fluttercommunity.plus/device_info');
      const camera = MethodChannel('tech.codegrowers.camera_cutout/events');
      messenger.setMockMethodCallHandler(
        info,
        (_) async => {
          for (final key in [
            'name',
            'systemName',
            'systemVersion',
            'model',
            'modelName',
            'localizedModel',
            'identifierForVendor',
          ])
            key: 'Fixture',
          for (final key in [
            'freeDiskSize',
            'totalDiskSize',
            'physicalRamSize',
            'availableRamSize',
          ])
            key: 1000,
          for (final key in [
            'isPhysicalDevice',
            'isiOSAppOnMac',
            'isiOSAppOnVision',
          ])
            key: false,
          'utsname': {
            for (final key in [
              'sysname',
              'nodename',
              'release',
              'version',
              'machine',
            ])
              key: 'Fixture',
          },
        },
      );
      messenger.setMockMethodCallHandler(camera, (_) async => null);
      final firstUpload = Completer<bool>();
      final pressureReading = Completer<void>();
      final resumePressure = Completer<void>();
      final at = DateTime.now().secondsSinceEpoch - 5 * 60;
      final uploaded = <double>[];
      messenger.setMockMethodCallHandler(health, (call) async {
        if (call.method == 'getData') {
          if (editDuringPressure) {
            final type = (call.arguments as Map)['dataTypeKey'];
            if (type == 'BLOOD_PRESSURE_SYSTOLIC') {
              pressureReading.complete();
              await resumePressure.future;
            }
            if (type == 'WEIGHT') {
              return [
                {
                  'uuid': 'device-weight',
                  'value': 71.0,
                  'date_from': at * 1000,
                  'date_to': at * 1000,
                  'source_id': 'fixture',
                  'source_name': 'Fixture',
                },
              ];
            }
          }
          return <Object>[];
        }
        if (call.method == 'writeData') {
          uploaded.add((call.arguments as Map)['value'] as double);
          if (!enableLater && !editDuringPressure && uploaded.length == 1)
            return firstUpload.future;
        }
        return true;
      });
      addTearDown(() {
        for (final channel in [health, info, camera]) {
          messenger.setMockMethodCallHandler(channel, null);
        }
      });
      Future<void> seed(int seconds, double kg) async {
        await tester.runAsync(
          () => store.weightRepo.add(
            BodyweightRecord(
              time: DateTimeS.fromSecondsSinceEpoch(seconds),
              weight: Weight.kg(kg),
            ),
          ),
        );
      }

      if (!enableLater) await seed(at, 70);
      if (disableMidBatch) await seed(at + 2, 72);
      final settings = await createTestSettings(
        TestSettingsSeed(
          onboardingCompleted: true,
          startWithAddMeasurementPage: false,
          useHealthConnect: !enableLater,
          syncOnAppStart: !enableLater,
          bloodPressureEnabled: editDuringPressure,
          syncPressureMeasurements: editDuringPressure,
          weightInput: true,
          syncWeightMeasurements: true,
          medicineFeatureEnabled: false,
        ),
      );
      await _mountLifecycleApp(tester, store, settings);
      Future<void> pumpWhile(bool Function() pending) async {
        for (var i = 0; i < 100 && pending(); i++) {
          await tester.pump(const Duration(milliseconds: 20));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
        }
      }

      await pumpWhile(() => find.byType(AppShell).evaluate().isEmpty);
      expect(find.byType(AppShell), findsOneWidget);
      if (editDuringPressure) {
        await pumpWhile(() => !pressureReading.isCompleted);
        expect(pressureReading.isCompleted, isTrue);
        await seed(at, 68);
        await seed(at + 2, 74);
        await tester.pump();
        resumePressure.complete();
        await pumpWhile(() => !uploaded.contains(68));
        final records = await tester.runAsync(
          () => store.weightRepo.get(DateRange.all()),
        );
        expect(
          records!
              .singleWhere((record) => record.time.secondsSinceEpoch == at)
              .weight
              .kg,
          68,
        );
        expect(uploaded, unorderedEquals([68, 74]));
      } else if (enableLater) {
        await settings.controller.set(useHealthConnectSetting, true);
        await tester.pump();
        await seed(at + 2, 72);
        await pumpWhile(() => uploaded.isEmpty);
        expect(uploaded, [72]);
      } else {
        await pumpWhile(() => uploaded.isEmpty);
        expect(uploaded, [70]);
        if (disableMidBatch) {
          await settings.controller.set(syncWeightMeasurementsSetting, false);
          await tester.pump();
          firstUpload.complete(true);
          await pumpWhile(() => uploaded.length < 2);
          expect(uploaded, [70]);
        } else {
          await seed(at + 2, 72);
          if (deleteWhileQueued) {
            await tester.runAsync(() async {
              final weights = await store.weightRepo.get(DateRange.all());
              await store.weightRepo.remove(
                weights.singleWhere((record) => record.weight.kg == 72),
              );
            });
            await seed(at + 3, 74);
          }
          firstUpload.complete(true);
          final expected = deleteWhileQueued ? [70, 74] : [70, 72];
          await pumpWhile(() => !uploaded.contains(expected.last));
          expect(uploaded, expected);
          final records = await tester.runAsync(
            () => store.weightRepo.get(DateRange.all()),
          );
          expect(records!.map((record) => record.weight.kg), expected);
        }
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('account switch can remove App before its deferred startup', (
    tester,
  ) async {
    await tester.pumpWidget(const ProviderScope(child: App()));
    // CloudHost replaces the tree when a restored/sign-in session is selected.
    // No boot providers or platform services should be accessed after removal.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
    expect(tester.takeException(), isNull);
  });
}

Future<BootHealthStore> _openLifecycleStore(WidgetTester tester) async {
  final database = await tester.runAsync(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final (db, path) = await openTempHealthDb();
    await databaseFactory.setDatabasesPath(File(path).parent.path);
    addTearDown(() async {
      await db.close();
      await File(path).delete();
    });
    return BootHealthStore.open(database: db);
  });
  PackageInfo.setMockInitialValues(
    appName: 'Janan',
    packageName: 'com.shenepoy.janan',
    version: '26.11.2',
    buildNumber: '86',
    buildSignature: '',
  );
  return database!;
}

Future<void> _mountLifecycleApp(
  WidgetTester tester,
  BootHealthStore store,
  SettingsProviders settings,
) async {
  await tester.pumpWidget(
    EasyLocalization(
      supportedLocales: const [Locale('en')],
      path: 'assets/translations',
      assetLoader: const _TestLocaleLoader(),
      startLocale: const Locale('en'),
      saveLocale: false,
      child: ProviderScope(
        overrides: [
          settingsControllerProvider.overrideWithValue(settings.controller),
          settingsProvidersProvider.overrideWithValue(settings),
          settingsSearchIndexProvider.overrideWithValue(settings.searchIndex),
          healthDatabaseProvider.overrideWithValue(store.database),
          bloodPressureRepositoryProvider.overrideWithValue(store.bpRepo),
          noteRepositoryProvider.overrideWithValue(store.noteRepo),
          medicineRepositoryProvider.overrideWithValue(store.medRepo),
          medicineIntakeRepositoryProvider.overrideWithValue(store.intakeRepo),
          bodyweightRepositoryProvider.overrideWithValue(store.weightRepo),
          medCacheProvider.overrideWithValue(store.medCache),
          exportSettingsProvider.overrideWithValue(ExportSettings()),
          csvExportSettingsProvider.overrideWithValue(CsvExportSettings()),
          pdfExportSettingsProvider.overrideWithValue(PdfExportSettings()),
          excelExportSettingsProvider.overrideWithValue(ExcelExportSettings()),
          intervalStoreManagerProvider.overrideWithValue(
            IntervalStoreManager(),
          ),
          exportColumnsManagerProvider.overrideWithValue(
            ExportColumnsManager(),
          ),
        ],
        child: const App(),
      ),
    ),
  );
}

class _TestLocaleLoader extends AssetLoader {
  const _TestLocaleLoader();

  @override
  Future<Map<String, dynamic>> load(String path, Locale locale) async =>
      jsonDecode(File('$path/${locale.languageCode}.json').readAsStringSync())
          as Map<String, dynamic>;
}
