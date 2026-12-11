import 'package:drift/drift.dart';

// Canonical show metadata table (one row per logical show/movie).
// Aliases in show_aliases map folder groupTitles -> media_shows.id,
// and show_external_ids links namespaced provider IDs -> media_shows.id.
class MediaShows extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get groupTitle => text().unique()();
  TextColumn get resolvedTitle => text().nullable()();
  TextColumn get titleEn => text().nullable()();
  TextColumn get mediaType => text().nullable()(); // 'tv', 'anime', 'movie'
  TextColumn get animeType =>
      text().nullable()(); // 'tv', 'movie', 'ova', 'ona', 'special'
  IntColumn get year => integer().nullable()();
  IntColumn get totalEpisodes => integer().nullable()();
  TextColumn get posterPath => text().nullable()();
  TextColumn get fanartPath => text().nullable()();
  TextColumn get overview => text().nullable()();
  RealColumn get ratingSimkl => real().nullable()();
  RealColumn get ratingMal => real().nullable()();
  RealColumn get ratingImdb => real().nullable()();
  RealColumn get ratingAnilist => real().nullable()();

  // external IDs (kept synced with show_external_ids for direct reads)
  IntColumn get simklId => integer().nullable()();
  TextColumn get simklSlug => text().nullable()();
  TextColumn get imdbId => text().nullable()();
  TextColumn get tmdbId => text().nullable()();
  IntColumn get malId => integer().nullable()();
  IntColumn get anilistId => integer().nullable()();
  IntColumn get tvdbId => integer().nullable()();
  TextColumn get anidbId => text().nullable()();

  DateTimeColumn get resolvedAt => dateTime().nullable()();

  // comma separated sorted provider keys that attempted enrichment
  TextColumn get enrichedProviders => text().withDefault(const Constant(''))();

  // retry deadline for genuine not found results, never set on transient network errors
  DateTimeColumn get notFoundUntil => dateTime().nullable()();
}
