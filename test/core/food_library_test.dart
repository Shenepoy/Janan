import 'dart:io';

import 'package:blood_pressure_app/core/database/db_export.dart';
import 'package:blood_pressure_app/core/database/db_import.dart';
import 'package:blood_pressure_app/core/database/health_write.dart';
import 'package:blood_pressure_app/features/health_tools/health_tool_kind.dart';
import 'package:blood_pressure_app/features/health_tools/health_tools_repository.dart';
import 'package:blood_pressure_app/features/nutrition/food_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:powersync/powersync.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite_async/sqlite_async.dart';
import 'package:uuid/uuid.dart';

import 'powersync_probe.dart';

class _FailCommit implements HealthWriteObserver {
  @override
  Future<Object?> beforeWrite(SqliteWriteContext transaction) async => null;
  @override
  Future<void> afterWrite(
    SqliteWriteContext transaction,
    Object? before,
  ) async => throw StateError('rollback');
}

void main() {
  late PowerSyncDatabase db;
  late String path;
  late FoodLibrary library;
  final oats = LibraryFood({
    'food': 'شوفان Oats',
    'portion': '1 bowl',
    'calories': 320,
    'protein': 12,
  });
  final coffee = LibraryFood({'food': 'Coffee', 'portion': '1 cup'});
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    (db, path) = await openTempHealthDb();
    library = FoodLibrary(db);
  });
  tearDown(() async {
    await db.close();
    File(path).deleteSync();
  });

  test(
    'portable restore remaps a JavaScript food ID and its diary link',
    () async {
      await library.setFavorite(oats, true);
      await library.logMeal(
        [FoodSelection(oats, quantity: 2)],
        DateTime(2026),
        'breakfast',
      );
      // The previous JavaScript build serialized integral doubles without .0.
      final oldWebId = const Uuid().v5(
        Namespace.url.value,
        'janan:food-portion:["شوفان oats","1 bowl",320,12,null,null]',
      );
      await db.execute(
        'INSERT INTO nutrition_foods(id,data_json,favorite,updated_unix_s) '
        'SELECT ?,data_json,favorite,updated_unix_s FROM nutrition_foods WHERE id=?',
        [oldWebId, oats.id],
      );
      await db.execute('DELETE FROM nutrition_foods WHERE id=?', [oats.id]);
      await db.execute('UPDATE food_diary SET scaled_from_food_id = ?', [
        oldWebId,
      ]);
      final current = await library.foods();
      expect(current.single.id, oats.id);
      expect(current.single.favorite, isTrue);

      final bytes = await exportHealthDatabase(db);
      await library.logMeal(
        [FoodSelection(oats, quantity: 2)],
        DateTime(2026),
        'lunch',
      );
      expect((await library.foods()).single.favorite, isTrue);
      final localDiary = await HealthToolsRepository(db)
          .list(HealthToolKind.foodDiary);
      expect(localDiary.map((row) => row[foodDiaryScaledFrom]), [
        oats.id,
        oats.id,
      ]);
      final (target, targetPath) = await openTempHealthDb();
      addTearDown(() async {
        await target.close();
        await File(targetPath).delete();
      });
      for (var attempt = 0; attempt < 2; attempt++) {
        await importMeasurementDatabase(bytes: bytes, targetDatabase: target);
      }
      final restored = await FoodLibrary(target).foods();
      expect(restored.single.portion, '1 bowl');
      expect(restored.single.favorite, isTrue);
      expect(
        (await HealthToolsRepository(target).list(HealthToolKind.foodDiary))
            .single[foodDiaryScaledFrom],
        restored.single.id,
      );
    },
  );

  test('a new portion entered through diary history stays reusable', () async {
    final small = LibraryFood({
      'food': 'Oats',
      'portion': '40 g',
      'calories': 150,
    });
    final large = LibraryFood({
      'food': 'Oats',
      'portion': '80 g',
      'calories': 300,
    });
    await library.setFavorite(small, true);
    await HealthToolsRepository(db).save(
      HealthToolKind.foodDiary,
      FoodSelection(large).values(DateTime(2026, 11, 14), 'breakfast'),
    );

    expect(
      (await library.foods()).map((food) => food.portion),
      unorderedEquals(['40 g', '80 g']),
    );
  });
  test('a manually entered multiplier-like portion stays reusable', () async {
    final small = LibraryFood({
      'food': 'Oats',
      'portion': '40 g',
      'calories': 150,
    });
    final large = LibraryFood({
      'food': 'Oats',
      'portion': '2 × 40 g',
      'calories': 300,
      'note': 'Prepared separately',
    });
    await library.setFavorite(small, true);
    await HealthToolsRepository(db).save(
      HealthToolKind.foodDiary,
      FoodSelection(large).values(DateTime(2026, 11, 14), 'breakfast'),
    );

    expect(
      (await library.foods()).map((food) => food.portion),
      unorderedEquals(['40 g', '2 × 40 g']),
    );
  });

  test(
    'different portions and nutrition of the same food keep separate favorites',
    () async {
      final small = LibraryFood({
        'food': 'Oats',
        'portion': '40 g',
        'calories': 150,
      });
      final large = LibraryFood({
        'food': 'Oats',
        'portion': '80 g',
        'calories': 300,
      });
      final different = LibraryFood({
        'food': 'Oats',
        'portion': '40 g',
        'calories': 160,
      });

      await library.setFavorite(small, true);
      await library.logMeal(
        [FoodSelection(large), FoodSelection(different)],
        DateTime(2026, 11, 14),
        'breakfast',
      );

      final saved = (await library.foods()).where(
        (food) => food.name == 'Oats',
      );
      expect(
        saved.map((food) => food.data['calories']),
        unorderedEquals([150, 300, 160]),
      );
      final favorite = saved.singleWhere((food) => food.favorite);
      expect(favorite.portion, '40 g');
      expect(favorite.data['calories'], 150);
    },
  );

  test('reuses history, persists favorites, scales known nutrition without compounding', () async {
    await HealthToolsRepository(db).save(
      HealthToolKind.foodDiary,
      FoodSelection(oats).values(DateTime(2026), 'breakfast'),
    );
    expect((await library.foods()).single.name, oats.name);
    await library.setFavorite(oats, true);
    await library.logMeal(
      [FoodSelection(oats, quantity: 1.5), FoodSelection(coffee)],
      DateTime(2026, 11, 13),
      'lunch',
      saveAs: 'Usual breakfast',
    );
    final rows = await db.getAll('SELECT * FROM food_diary WHERE meal=?', [
      'lunch',
    ]);
    final scaled = rows.firstWhere((r) => r['food'] == oats.name);
    expect(scaled['calories'], 480);
    expect(scaled['protein'], 18);
    expect(scaled['carbs'], isNull);
    expect(scaled['portion'], '1.5 × 1 bowl');
    expect(rows.firstWhere((r) => r['food'] == 'Coffee')['calories'], isNull);
    final savedOats = (await library.foods()).firstWhere(
      (f) => f.name == oats.name,
    );
    expect(savedOats.favorite, isTrue);
    expect(savedOats.data['calories'], 320);
    final meal = (await library.meals()).single;
    expect(meal.items.first.quantity, 1.5);
    await library.logMeal(meal.items, DateTime(2026, 11, 14), 'dinner');
    expect(
      (await db.getAll(
        'SELECT calories FROM food_diary WHERE meal=? AND food=?',
        ['dinner', oats.name],
      )).single['calories'],
      480,
    );
    await library.setFavorite(savedOats, false);
    expect(
      (await library.foods()).firstWhere((f) => f.name == oats.name).favorite,
      isFalse,
    );
    expect(await db.getAll('SELECT * FROM ps_crud'), isEmpty);
  });

  test(
    'invalid or interrupted basket writes never leave a partial meal',
    () async {
      final invalid = LibraryFood({'food': 'Invalid', 'calories': 100001});
      await expectLater(
        library.logMeal(
          [FoodSelection(oats), FoodSelection(invalid)],
          DateTime(2026),
          'lunch',
        ),
        throwsArgumentError,
      );
      observeHealthWrites(db, _FailCommit());
      await expectLater(
        library.logMeal(
          [FoodSelection(oats), FoodSelection(coffee)],
          DateTime(2026),
          'lunch',
          saveAs: 'Rollback',
        ),
        throwsStateError,
      );
      observeHealthWrites(db, null);
      for (final table in [
        'food_diary',
        'nutrition_foods',
        'nutrition_meals',
      ]) {
        expect(await db.getAll('SELECT * FROM $table'), isEmpty);
      }
    },
  );

  test(
    'favorites and meals survive portable backup and repeat restore',
    () async {
      await library.setFavorite(oats, true);
      await library.logMeal(
        [FoodSelection(oats, quantity: .5), FoodSelection(coffee)],
        DateTime(2026),
        'breakfast',
        saveAs: 'Morning',
      );
      final backup = File('$path.backup');
      await backup.writeAsBytes(await exportHealthDatabase(db));
      final (target, targetPath) = await openTempHealthDb();
      try {
        for (var i = 0; i < 2; i++) {
          await importMeasurementDatabase(
            path: backup.path,
            targetDatabase: target,
          );
        }
        final restored = FoodLibrary(target);
        expect(
          (await restored.foods())
              .singleWhere((f) => f.name == oats.name)
              .favorite,
          isTrue,
        );
        expect((await restored.meals()).single.items.first.quantity, .5);
        expect(await target.getAll('SELECT * FROM food_diary'), hasLength(2));
        await restored.removeMeal((await restored.meals()).single.id);
        expect(await restored.meals(), isEmpty);
        await restored.clear();
        expect(await target.getAll('SELECT * FROM nutrition_foods'), isEmpty);
        expect(await target.getAll('SELECT * FROM food_diary'), hasLength(2));
        expect(
          (await restored.foods())
              .singleWhere((f) => f.name == oats.name)
              .portion,
          '0.5 × 1 bowl',
        );
      } finally {
        await target.close();
        File(targetPath).deleteSync();
        backup.deleteSync();
      }
    },
  );
}
