import 'dart:convert';
import 'dart:typed_data';

import 'package:blood_pressure_app/core/database/health_write.dart';
import 'package:blood_pressure_app/features/health_tools/health_tool_kind.dart';
import 'package:blood_pressure_app/features/health_tools/health_tools_repository.dart';
import 'package:powersync/powersync.dart';
import 'package:sqlite_async/sqlite_async.dart';
import 'package:uuid/uuid.dart';

const foodDetails = [...foodPortionFields, 'note'];
const _foodIdVersion = 2;

/// A reusable portion. Nutrition belongs to this portion, never to 100 g
/// unless the user explicitly entered a 100 g portion.
class LibraryFood {
  LibraryFood(Map<String, Object?> data, {this.favorite = false})
    : data = Map.unmodifiable({for (final key in foodDetails) key: data[key]});

  final Map<String, Object?> data;
  final bool favorite;
  String get name => data['food'] as String;
  String get portion => data['portion'] as String? ?? '';
  String get _nameKey => name.trim().toLowerCase();

  late final String id = const Uuid().v5(
    Namespace.url.value,
    'janan:food-portion:v$_foodIdVersion:${jsonEncode([_nameKey, portion.trim().toLowerCase(), for (final key in foodNutrients) _nutrientKey(data[key] as num?)])}',
  );

  // IEEE-754 bytes avoid runtime-dependent JSON number formatting.
  String? _nutrientKey(num? value) {
    if (value == null) return null;
    final bytes = ByteData(8)
      ..setFloat64(0, value == 0 ? 0.0 : value.toDouble());
    return base64UrlEncode(bytes.buffer.asUint8List());
  }
}

class FoodSelection {
  factory FoodSelection.fromJson(Map<String, Object?> json) => FoodSelection(
    LibraryFood(Map<String, Object?>.from(json['food'] as Map)),
    quantity: (json['quantity'] as num).toDouble(),
  );
  FoodSelection(this.food, {this.quantity = 1});
  final LibraryFood food;
  double quantity;

  Map<String, Object?> values(DateTime time, String meal) {
    if (!quantity.isFinite || quantity <= 0 || quantity > 100) {
      throw ArgumentError('Invalid portion multiplier');
    }
    final multiplier = quantity == quantity.roundToDouble()
        ? quantity.toInt().toString()
        : quantity.toString();
    return {
      ...food.data,
      'timestamp_unix_s': time.millisecondsSinceEpoch ~/ 1000,
      'meal': meal,
      if (quantity != 1)
        'portion': '$multiplier × ${food.portion.isEmpty ? '1' : food.portion}',
      for (final key in foodNutrients)
        key: (food.data[key] as num?) == null
            ? null
            : (food.data[key] as num) * quantity,
    };
  }

  Map<String, Object?> toJson() => {'food': food.data, 'quantity': quantity};
}

class SavedFoodMeal {
  SavedFoodMeal(this.id, this.name, this.items);
  final String id;
  final String name;
  final List<FoodSelection> items;
}

class FoodLibrary {
  FoodLibrary(this.database);
  final PowerSyncDatabase database;
  HealthToolsRepository get _tools => HealthToolsRepository(database);

  Future<List<LibraryFood>> foods() async {
    final saved = await database.getAll(
      'SELECT * FROM nutrition_foods ORDER BY updated_unix_s DESC, id',
    );
    final byId = <String, LibraryFood>{};
    for (final row in saved) {
      final food = _foodFromStorage(row);
      if (row['id'] == food.id || !byId.containsKey(food.id)) {
        byId[food.id] = food;
      }
    }
    final savedIds = {...byId.keys, for (final row in saved) row['id']};
    for (final row in await _tools.list(HealthToolKind.foodDiary)) {
      if (savedIds.contains(row[foodDiaryScaledFrom])) continue;
      final food = LibraryFood(row);
      byId.putIfAbsent(food.id, () => food);
    }
    return byId.values.toList();
  }

  Future<List<SavedFoodMeal>> meals() async => [
    for (final row in await database.getAll(
      'SELECT * FROM nutrition_meals ORDER BY updated_unix_s DESC, id',
    ))
      SavedFoodMeal(
        row['id'] as String,
        row['name'] as String,
        decodeItems(row['items_json'] as String),
      ),
  ];

  List<FoodSelection> decodeItems(String source) => [
    for (final item in jsonDecode(source) as List)
      FoodSelection.fromJson(Map<String, Object?>.from(item as Map)),
  ];

  void _validateFood(LibraryFood food) => _tools.validate(
    HealthToolKind.foodDiary,
    FoodSelection(food).values(DateTime(2026), 'breakfast'),
  );

  /// Replaces older portion and name IDs without losing favorites or lineage.
  Future<void> _normalizeStoredFoodIds(SqliteWriteContext tx) async {
    final rows = await tx.getAll(
      'SELECT id, data_json FROM nutrition_foods WHERE id_version IS NULL '
      'ORDER BY updated_unix_s DESC, id',
    );
    for (final row in rows) {
      final oldId = row['id'] as String;
      final food = _foodFromStorage(row);
      if (oldId == food.id) {
        await tx.execute('UPDATE nutrition_foods SET id_version=? WHERE id=?', [
          _foodIdVersion,
          oldId,
        ]);
        continue;
      }
      await tx.execute(
        'INSERT INTO nutrition_foods(id,data_json,favorite,updated_unix_s,id_version) '
        'SELECT ?,data_json,favorite,updated_unix_s,? FROM nutrition_foods WHERE id=? '
        'AND NOT EXISTS (SELECT 1 FROM nutrition_foods WHERE id=?)',
        [food.id, _foodIdVersion, oldId, food.id],
      );
      await tx.execute(
        'UPDATE food_diary SET $foodDiaryScaledFrom=? WHERE $foodDiaryScaledFrom=?',
        [food.id, oldId],
      );
      await tx.execute('DELETE FROM nutrition_foods WHERE id=?', [oldId]);
    }
  }

  LibraryFood _foodFromStorage(Map<String, Object?> row) => LibraryFood(
    Map<String, Object?>.from(jsonDecode(row['data_json'] as String) as Map),
    favorite: row['favorite'] == 1,
  );

  Future<void> _storeFood(SqliteWriteContext tx, LibraryFood food) async {
    await tx.execute(
      'INSERT OR REPLACE INTO nutrition_foods(id,data_json,favorite,updated_unix_s,id_version) '
      'VALUES(?,?,COALESCE((SELECT favorite FROM nutrition_foods WHERE id=?),?),?,?)',
      [
        food.id,
        jsonEncode(food.data),
        food.id,
        if (food.favorite) 1 else 0,
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
        _foodIdVersion,
      ],
    );
  }

  Future<void> setFavorite(LibraryFood food, bool favorite) {
    _validateFood(food);
    return writeHealthTransaction(database, (tx) async {
      await _normalizeStoredFoodIds(tx);
      await _storeFood(tx, food);
      await tx.execute('UPDATE nutrition_foods SET favorite=? WHERE id=?', [
        if (favorite) 1 else 0,
        food.id,
      ]);
    });
  }

  /// Validate everything before writing; a failed item cannot leave half a meal.
  Future<void> logMeal(
    List<FoodSelection> items,
    DateTime time,
    String meal, {
    String? saveAs,
  }) async {
    if (items.isEmpty) throw ArgumentError('Empty meal');
    final values = [
      for (final item in items)
        {
          ...item.values(time, meal),
          if (item.quantity != 1) foodDiaryScaledFrom: item.food.id,
        },
    ];
    for (final item in items) {
      _validateFood(item.food);
    }
    for (final row in values) {
      _tools.validate(HealthToolKind.foodDiary, row);
    }
    if (saveAs != null && (saveAs.trim().isEmpty || saveAs.length > 200)) {
      throw ArgumentError('Meal name required');
    }
    await writeHealthTransaction(database, (tx) async {
      await _normalizeStoredFoodIds(tx);
      final columns = HealthToolKind.foodDiary.storageFields.toList();
      for (var i = 0; i < values.length; i++) {
        await tx.execute(
          'INSERT INTO food_diary(id,${columns.join(',')}) VALUES(${List.filled(columns.length + 1, '?').join(',')})',
          [const Uuid().v4(), ...columns.map((key) => values[i][key])],
        );
        await _storeFood(tx, items[i].food);
      }
      if (saveAs != null) {
        await tx.execute(
          'INSERT INTO nutrition_meals(id,name,items_json,updated_unix_s) VALUES(?,?,?,?)',
          [
            const Uuid().v4(),
            saveAs.trim(),
            jsonEncode(items.map((i) => i.toJson()).toList()),
            DateTime.now().millisecondsSinceEpoch ~/ 1000,
          ],
        );
      }
    });
  }

  Future<void> removeMeal(String id) =>
      writeHealthTransaction(database, (tx) async {
        await tx.execute('DELETE FROM nutrition_meals WHERE id=?', [id]);
      });

  Future<void> clear() => writeHealthTransaction(database, (tx) async {
    await tx.execute('DELETE FROM nutrition_foods');
    await tx.execute('DELETE FROM nutrition_meals');
  });

  /// Restores saved bases and returns the identities used by their diary rows.
  Future<Map<String, String>> restoreFoods(
    List<Map<String, Object?>> rows, {
    SqliteWriteContext? transaction,
  }) async {
    if (rows.isEmpty) return {};
    return writeHealthTransaction(transaction ?? database, (tx) async {
      await _normalizeStoredFoodIds(tx);
      final ids = <String, String>{};
      for (final row in rows) {
        final food = _foodFromStorage(row);
        _validateFood(food);
        if (row['favorite'] != 0 && row['favorite'] != 1) {
          throw ArgumentError('favorite');
        }
        await _storeFood(tx, food);
        await tx.execute('UPDATE nutrition_foods SET favorite=? WHERE id=?', [
          row['favorite'],
          food.id,
        ]);
        ids[row['id'] as String] = food.id;
      }
      return ids;
    });
  }

  Future<void> restoreMeal(
    Map<String, Object?> row, {
    SqliteWriteContext? transaction,
  }) async {
    final items = decodeItems(row['items_json'] as String);
    final name = row['name'] as String;
    if (items.isEmpty || name.trim().isEmpty || name.length > 200) {
      throw ArgumentError('meal');
    }
    for (final item in items) {
      _tools.validate(
        HealthToolKind.foodDiary,
        item.values(DateTime(2026), 'breakfast'),
      );
    }
    await writeHealthTransaction(transaction ?? database, (tx) async {
      await tx.execute(
        'INSERT OR REPLACE INTO nutrition_meals(id,name,items_json,updated_unix_s) VALUES(?,?,?,?)',
        [row['id'], name, row['items_json'], row['updated_unix_s']],
      );
    });
  }
}
