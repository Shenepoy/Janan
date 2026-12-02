import 'package:blood_pressure_app/components/confirm_deletion_dialog.dart';
import 'package:blood_pressure_app/core/database/database_providers.dart';
import 'package:blood_pressure_app/core/repository/repo_context.dart';
import 'package:blood_pressure_app/core/repository/repository_providers.dart';
import 'package:blood_pressure_app/core/widgets/toast.dart';
import 'package:blood_pressure_app/domain/domain.dart';
import 'package:blood_pressure_app/features/health_tools/health_tool_kind.dart';
import 'package:blood_pressure_app/features/health_tools/health_tools_repository.dart';
import 'package:blood_pressure_app/features/health_tools/health_tools_strings.dart';
import 'package:blood_pressure_app/features/medications/medication_reminder_providers.dart';
import 'package:blood_pressure_app/features/medications/medication_reminders_screens.dart';
import 'package:blood_pressure_app/features/nutrition/food_library.dart';
import 'package:blood_pressure_app/features/nutrition/nutrition_strings.dart';
import 'package:blood_pressure_app/features/settings/app_settings.dart';
import 'package:blood_pressure_app/features/settings/edadat_prefs.dart';
import 'package:blood_pressure_app/features/settings/settings_subpage.dart';
import 'package:blood_pressure_app/logging.dart';
import 'package:blood_pressure_app/model/storage/file_settings_loader.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_settings_framework/flutter_settings_framework.dart';
import 'package:material_ui/material_ui.dart';

/// Screen that allows mass deleting data entered in the app.
class DeleteDataScreen extends StatefulWidget {
  /// Create screen that allows mass data deletion.
  const DeleteDataScreen({super.key});

  @override
  State<DeleteDataScreen> createState() => _DeleteDataScreenState();
}

class _DeleteDataScreenState extends State<DeleteDataScreen> {
  /// Confirms, removes and clears the platform reminders before showing success.
  Future<void> _deleteMedicineReminders() async {
    if (!await showConfirmDeletionDialog(
          context,
          'warnDeletionUnrecoverable'.tr(),
        ) ||
        !mounted) {
      return;
    }
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      final repository = container.read(medicationScheduleRepositoryProvider);
      final settings = container.read(appSettingsProvider);
      await repository.deleteAll();
      if (mounted) {
        container.invalidate(medicationSchedulesProvider);
        container.invalidate(todayMedicationOccurrencesProvider);
        container.invalidate(medicationDayProvider);
        container.invalidate(homeMedicationOccurrencesProvider);
        container.invalidate(medicationWidgetOccurrencesProvider);
      }
      await syncMedicationReminders(repository, settings);
      if (mounted) context.showSuccess('deletionConfirmed'.tr());
    } catch (error, stackTrace) {
      Log.warning(
        'Could not finish deleting medicine reminders',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        context.showError('error'.tr(namedArgs: {'msg': error.toString()}));
      }
    }
  }

  @override
  Widget build(BuildContext context) => SettingsSubpage(
    title: Text('delete'.tr()),
    children: [
      Padding(
        padding: const EdgeInsets.all(20),
        child: Text(
          'warnDeletionUnrecoverable'.tr(),
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      ),
      SettingsPageCard(
        sectionId: 'delete-data',
        title: 'delete'.tr(),
        icon: Icons.delete_outline,
        children: [
          ListTile(
            leading: const Icon(Icons.restaurant_outlined),
            title: Text(nutritionText(context, 'foodLibrary')),
            trailing: const Icon(Icons.delete_forever),
            onTap: () async {
              if (!await showConfirmDeletionDialog(
                    context,
                    nutritionText(context, 'foodLibraryDelete'),
                  ) ||
                  !context.mounted) {
                return;
              }
              final database = ProviderScope.containerOf(
                context,
                listen: false,
              ).read(healthDatabaseProvider);
              await FoodLibrary(database).clear();
              if (context.mounted) {
                context.showSuccess('deletionConfirmed'.tr());
              }
            },
          ),
          for (final kind in HealthToolKind.values)
            ListTile(
              leading: const Icon(Icons.health_and_safety_outlined),
              title: Text('tools.${kind.name}'.toolTr(context)),
              trailing: const Icon(Icons.delete_forever),
              onTap: () async {
                if (!await showConfirmDeletionDialog(
                      context,
                      'warnDeletionUnrecoverable'.tr(),
                    ) ||
                    !context.mounted) {
                  return;
                }
                final database = ProviderScope.containerOf(
                  context,
                  listen: false,
                ).read(healthDatabaseProvider);
                final repository = HealthToolsRepository(database);
                for (final row in await repository.list(kind)) {
                  await repository.remove(kind, row['id'] as String);
                }
                if (context.mounted) {
                  context.showSuccess('deletionConfirmed'.tr());
                }
              },
            ),

          ListTile(
            leading: const Icon(Icons.settings),
            title: Text('deleteAllSettings'.tr()),
            trailing: const Icon(Icons.delete_forever),
            onTap: () async {
              if (await showConfirmDeletionDialog(
                context,
                'warnDeletionUnrecoverable'.tr(),
              )) {
                if (!context.mounted) return;
                final loader = context.fileSettingsLoader;
                if (loader == null) {
                  // Shouldn't happen in normal app use
                  context.showError(
                    'error'.tr(namedArgs: {'msg': 'No loader object'}),
                  );
                  return;
                }
                for (final s in loader.initializedSettings) {
                  s.reset();
                }
                await FileSettingsLoader.flushWrites();
                await FileSettingsLoader.clearPreferences();
                if (!context.mounted) return;
                final controller = ProviderScope.containerOf(
                  context,
                  listen: false,
                ).read(settingsControllerProvider);
                await clearEdadatPreferences(null, controller);
                if (!context.mounted) return;
                context.showSuccess('deletionConfirmed'.tr());
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.timeline),
            title: Text('deleteAllMeasurements'.tr()),
            trailing: const Icon(Icons.delete_forever),
            onTap: () async {
              if (await showConfirmDeletionDialog(
                context,
                'warnDeletionUnrecoverable'.tr(),
              )) {
                if (!context.mounted) return;
                final repo = context.bpRepo;
                final previousRecords = await repo.get(DateRange.all());
                for (final record in previousRecords) {
                  await repo.remove(record);
                }
                if (!context.mounted) return;
                context.showToastWithAction(
                  'deletionConfirmed'.tr(),
                  actionLabel: 'btnUndo'.tr(),
                  onAction: () => Future.forEach(previousRecords, repo.add),
                );
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.notes),
            title: Text('deleteAllNotes'.tr()),
            trailing: const Icon(Icons.delete_forever),
            onTap: () async {
              if (await showConfirmDeletionDialog(
                context,
                'warnDeletionUnrecoverable'.tr(),
              )) {
                if (!context.mounted) return;
                final repo = context.noteRepo;
                final previousNotes = await repo.get(DateRange.all());
                for (final note in previousNotes) {
                  await repo.remove(note);
                }
                if (!context.mounted) return;
                context.showToastWithAction(
                  'deletionConfirmed'.tr(),
                  actionLabel: 'btnUndo'.tr(),
                  onAction: () => Future.forEach(previousNotes, repo.add),
                );
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.monitor_weight_outlined),
            title: Text('deleteAllWeights'.tr()),
            trailing: const Icon(Icons.delete_forever),
            onTap: () async {
              if (await showConfirmDeletionDialog(
                context,
                'warnDeletionUnrecoverable'.tr(),
              )) {
                if (!context.mounted) return;
                final repo = context.weightRepo;
                final previous = await repo.get(DateRange.all());
                for (final record in previous) {
                  await repo.remove(record);
                }
                if (!context.mounted) return;
                context.showToastWithAction(
                  'deletionConfirmed'.tr(),
                  actionLabel: 'btnUndo'.tr(),
                  onAction: () => Future.forEach(previous, repo.add),
                );
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.medication),
            title: Text('deleteAllMedicineIntakes'.tr()),
            trailing: const Icon(Icons.delete_forever),
            onTap: () async {
              if (await showConfirmDeletionDialog(
                context,
                'warnDeletionUnrecoverable'.tr(),
              )) {
                if (!context.mounted) return;
                final repo = context.intakeRepo;
                final allIntakes = await repo.get(DateRange.all());
                for (final intake in allIntakes) {
                  await repo.remove(intake);
                }
                if (!context.mounted) return;
                context.showSuccess('deletionConfirmed'.tr());
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.notifications_off_outlined),
            title: Text('deleteAllMedicationSchedules'.tr()),
            trailing: const Icon(Icons.delete_forever),
            onTap: _deleteMedicineReminders,
          ),
        ],
      ),
    ],
  );
}
