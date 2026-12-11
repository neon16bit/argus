import 'package:drift/drift.dart';
import 'media_shows.dart';

// Namespaced external provider IDs pointing to a canonical MediaShows.id
// Enforces uniqueness per (provider, externalId) to avoid cross-provider collisions
class ShowExternalIds extends Table {
  TextColumn get provider => text()();
  TextColumn get externalId => text()();
  IntColumn get showId =>
      integer().references(MediaShows, #id, onDelete: KeyAction.cascade)();

  @override
  Set<Column> get primaryKey => {provider, externalId};
}
