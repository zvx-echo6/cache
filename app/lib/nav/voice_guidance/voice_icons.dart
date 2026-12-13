import 'package:flutter/widgets.dart' show IconData;
import 'package:material_symbols_icons/symbols.dart';

import '../../maps/poi_chips.dart';

/// The map icon for a landmark's kind (the kind table's id: "fuel", "fast_food_restaurant"...), from the icon set the map's place
/// chips use (maps/poi_chips.dart). A kind with no map icon (church, school) gets a plain place glyph.
IconData landmarkIcon(String kindId) {
  if (kindId.isEmpty) return Symbols.place;
  String? found(String k) {
    for (final i in poiIcons) {
      if (i.kinds.contains(k)) return i.id;
    }
    return null;
  }

  // The table says "grocery_store" and "convenience_store" where the map's tiles say "supermarket" and "convenience".
  final id = found(kindId) ??
      found(kindId.replaceFirst(RegExp(r'_(restaurant|store|shop)$'), '')) ??
      switch (kindId) {
        'grocery_store' || 'convenience_store' => 'groceries',
        'gas_station' => 'fuel',
        'coffee_shop' => 'cafe',
        _ => null,
      };
  for (final i in poiIcons) {
    if (i.id == id) return i.symbol;
  }
  return Symbols.place;
}
