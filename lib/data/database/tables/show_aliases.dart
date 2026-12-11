import 'package:drift/drift.dart';
import 'media_shows.dart';

// Maps scraped folder groupTitle strings to their canonical MediaShows.id.
class ShowAliases extends Table {
  TextColumn get groupTitle => text()();
  IntColumn get showId =>
      integer().references(MediaShows, #id, onDelete: KeyAction.cascade)();

  @override
  Set<Column> get primaryKey => {groupTitle};
}
