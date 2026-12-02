import 'dart:io';

import 'package:blood_pressure_app/core/database/database_providers.dart';
import 'package:blood_pressure_app/core/database/db_export.dart';
import 'package:blood_pressure_app/core/repository/powersync_blood_pressure_repository.dart';
import 'package:blood_pressure_app/core/settings/storage_providers.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/features/export_import/ui/columns_config/active_column_customizer.dart';
import 'package:blood_pressure_app/features/export_import/ui/export_field_format_documentation_screen.dart';
import 'package:blood_pressure_app/features/export_import/ui/import_button.dart';
import 'package:blood_pressure_app/features/settings/export_import_screen.dart';
import 'package:blood_pressure_app/model/med_cache.dart';
import 'package:blood_pressure_app/model/storage/export_settings.dart';
import 'package:blood_pressure_app/model/storage/types/export_format_setting.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../core/powersync_probe.dart';
import '../../util.dart';

void main() {
  testWidgets(
    'restored pressure is published through the selected repository',
    (tester) async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final (database, dbPath, backup) = (await tester.runAsync(() async {
        final (database, dbPath) = await openTempHealthDb();
        final directory = await Directory.systemTemp.createTemp(
          'restore_events',
        );
        final backup = File('${directory.path}/measurements.db');
        await backup.writeAsBytes(
          await exportHealthRows({
            'blood_pressure': [
              {'id': 'reading', 'timestamp_unix_s': 100, 'sys_kpa': 16.0},
            ],
          }),
        );
        return (database, dbPath, backup);
      }))!;
      addTearDown(() async {
        await database.close();
        await File(dbPath).delete();
        await backup.parent.delete(recursive: true);
      });
      final originalPicker = FilePickerPlatform.instance;
      FilePickerPlatform.instance = _BackupPicker(backup);
      addTearDown(() => FilePickerPlatform.instance = originalPicker);

      final repository = MockBloodPressureRepository();
      final store = MockHealthStore()..bpRepo = repository;
      final cache = MedCache(store.medRepo, const []);
      final events = <BloodPressureRecord?>[];
      final subscription = repository.subscribe().listen(events.add);
      addTearDown(subscription.cancel);
      final intakeEvents = <MedicineIntake?>[];
      final intakeSubscription = store.intakeRepo.subscribe().listen(
        intakeEvents.add,
      );
      addTearDown(intakeSubscription.cancel);
      await pumpApp(
        tester,
        await materialApp(
          const Scaffold(body: ImportButton()),
          settings: TestSettingsSeed(medicineFeatureEnabled: false),
          store: store,
          overrides: [
            healthDatabaseProvider.overrideWithValue(database),
            medCacheProvider.overrideWithValue(cache),
          ],
        ),
      );
      await tester.tap(find.byType(ImportButton));
      for (
        var attempt = 0;
        attempt < 40 && (events.isEmpty || intakeEvents.isEmpty);
        attempt++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }

      expect(events.single!.id, 'reading');
      expect(intakeEvents, [null]);
      final saved = (await tester.runAsync(
        () => PowerSyncBloodPressureRepository(database).get(DateRange.all()),
      ))!.single;
      expect(saved.id, events.single!.id);
    },
  );

  testWidgets('Shows field customizer when relevant', (tester) async {
    final settings = ExportSettings(exportFormat: ExportFormat.csv);
    await pumpApp(
      tester,
      await materialApp(ExportImportScreen(), exportSettings: settings),
    );

    await tester.pumpAndSettle();
    expect(find.byType(ActiveColumnCustomizer), findsOneWidget);

    settings.exportFormat = ExportFormat.db;
    await tester.pumpAndSettle();
    expect(find.byType(ActiveColumnCustomizer), findsNothing);

    settings.exportFormat = ExportFormat.pdf;
    await tester.pumpAndSettle();
    expect(find.byType(ActiveColumnCustomizer), findsOneWidget);

    settings.exportFormat = ExportFormat.xls;
    await tester.pumpAndSettle();
    expect(find.byType(ActiveColumnCustomizer), findsOneWidget);
  });

  testWidgets('Shows export/import documentation from the app bar action', (
    tester,
  ) async {
    await pumpApp(tester, await materialApp(ExportImportScreen()));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('How to use export/import'));
    await tester.pumpAndSettle();

    expect(find.byType(InformationScreen), findsOneWidget);
    expect(find.textContaining('LibreOffice'), findsWidgets);
    expect(find.textContaining('database'), findsWidgets);
  });
}

class _BackupPicker extends FilePickerPlatform {
  _BackupPicker(this.backup);

  final File backup;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => _BackupFile(backup);
}

final class _BackupFile extends PlatformFile {
  _BackupFile(this.file);

  final File file;

  @override
  String get name => 'measurements.db';

  @override
  Uri get uri => file.uri;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
