import 'dart:convert';
import 'dart:io';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:argus/data/scrapers/scrape_result.dart';
import 'tables/sources.dart';
import 'tables/media_items.dart';
import 'tables/media_shows.dart';
import 'tables/show_aliases.dart';
import 'tables/show_external_ids.dart';
import 'tables/indexed_folders.dart';
import 'tables/saved_shows.dart';
import 'tables/watch_history.dart';
import 'tables/show_episodes_cache.dart';

part 'app_database.g.dart';

@DriftDatabase(
  tables: [
    Sources,
    MediaItems,
    MediaShows,
    ShowAliases,
    ShowExternalIds,
    IndexedFolders,
    SavedShows,
    WatchHistory,
    ShowEpisodesCache,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase._() : super(_openConnection());

  AppDatabase.forTesting(super.e);

  static AppDatabase? _instance;
  static AppDatabase get instance => _instance ??= AppDatabase._();

  @override
  int get schemaVersion => 15;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await _createFts(m);
      await _createIndexes();
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        // add group_title column, backfill from clean_title
        await m.addColumn(mediaItems, mediaItems.groupTitle);
        await customStatement(
          "UPDATE media_items SET group_title = clean_title WHERE group_title = ''",
        );
        // create media_shows table
        await m.createTable(mediaShows);
        // rebuild FTS to use group_title instead of clean_title + raw_name
        await customStatement('DROP TRIGGER IF EXISTS media_items_ai');
        await customStatement('DROP TRIGGER IF EXISTS media_items_ad');
        await customStatement('DROP TRIGGER IF EXISTS media_items_au');
        await customStatement('DROP TABLE IF EXISTS search_index');
        await _createFts(m);
        // repopulate FTS from existing data
        await customStatement('''
          INSERT INTO search_index(rowid, group_title)
          SELECT id, group_title FROM media_items
        ''');
      }
      if (from < 3) {
        // add titleEn column to mediaShows
        await m.addColumn(mediaShows, mediaShows.titleEn);
      }
      if (from < 4) {
        // add rating columns to mediaShows
        await m.addColumn(mediaShows, mediaShows.ratingSimkl);
        await m.addColumn(mediaShows, mediaShows.ratingMal);
        await m.addColumn(mediaShows, mediaShows.ratingImdb);
      }
      if (from < 5) {
        await m.createTable(indexedFolders);
      }
      if (from < 6) {
        await m.addColumn(sources, sources.maxDepth);
      }
      if (from < 7) {
        // composite indexes for browse source pagination
        await customStatement(
          'CREATE INDEX IF NOT EXISTS idx_folders_source_title '
          'ON indexed_folders (source_id, clean_title)',
        );
        await customStatement(
          'CREATE INDEX IF NOT EXISTS idx_items_source_group '
          'ON media_items (source_id, group_title)',
        );
      }
      if (from < 8) {
        await m.addColumn(sources, sources.autoScrape);
      }
      if (from < 9) {
        await m.addColumn(sources, sources.requestDelayMs);
        await m.addColumn(indexedFolders, indexedFolders.scrapeErrors);
      }
      if (from < 10) {
        await m.createTable(savedShows);
      }
      if (from < 11) {
        await m.createTable(watchHistory);
      }
      if (from < 12) {
        try {
          await m.createTable(showEpisodesCache);
        } catch (_) {}
      }
      if (from < 13) {
        await m.addColumn(mediaShows, mediaShows.ratingAnilist);
      }
      if (from < 14) {
        await _createIndexes();
        // group_title-scoped trigger
        await customStatement('DROP TRIGGER IF EXISTS media_items_au');
        await customStatement('''
          CREATE TRIGGER IF NOT EXISTS media_items_au
          AFTER UPDATE OF group_title ON media_items
          WHEN old.group_title != new.group_title
          BEGIN
            INSERT INTO search_index(search_index, rowid, group_title)
            VALUES ('delete', old.id, old.group_title);
            INSERT INTO search_index(rowid, group_title)
            VALUES (new.id, new.group_title);
          END
        ''');
      }
      if (from < 15) {
        await m.addColumn(mediaShows, mediaShows.enrichedProviders);
        await m.addColumn(mediaShows, mediaShows.notFoundUntil);
        await m.createTable(showAliases);
        await m.createTable(showExternalIds);
        await m.addColumn(savedShows, savedShows.showId);
        await m.addColumn(watchHistory, watchHistory.showId);
        await m.addColumn(showEpisodesCache, showEpisodesCache.showId);
        await _migrateToCanonicalShows();
        await _createIndexes();
      }
    },
  );

  Future<void> _migrateToCanonicalShows() async {
    await transaction(() async {
      await customStatement('''
        INSERT OR IGNORE INTO show_aliases (group_title, show_id)
        SELECT group_title, id FROM media_shows
      ''');

      final existingShows = await (select(
        mediaShows,
      )..orderBy([(s) => OrderingTerm.asc(s.id)])).get();

      final extOwner = <(String, String), int>{};
      final absorbed = <int>{};

      for (final show in existingShows) {
        if (absorbed.contains(show.id)) continue;

        if (show.resolvedAt != null) {
          final inferred = <String>{
            if (show.simklId != null) 'simkl',
            if (show.tvdbId != null) 'tvdb',
            if (show.anilistId != null) 'anilist',
          }.toList()..sort();
          if (inferred.isNotEmpty) {
            await (update(
              mediaShows,
            )..where((s) => s.id.equals(show.id))).write(
              MediaShowsCompanion(enrichedProviders: Value(inferred.join(','))),
            );
          }
        }

        final extIds = _extractExternalIdsFromShow(show);
        final matchingOwners = <int>{show.id};
        for (final entry in extIds.entries) {
          final owner = extOwner[(entry.key, entry.value)];
          if (owner != null && !absorbed.contains(owner)) {
            matchingOwners.add(owner);
          }
        }

        final sortedOwners = matchingOwners.toList()..sort();
        final winnerId = sortedOwners.first;

        for (final loserId in sortedOwners.skip(1)) {
          await _mergeShowsInTx(winnerId, loserId);
          absorbed.add(loserId);
        }

        for (final entry in extIds.entries) {
          extOwner[(entry.key, entry.value)] = winnerId;
          await into(showExternalIds).insert(
            ShowExternalIdsCompanion.insert(
              provider: entry.key,
              externalId: entry.value,
              showId: winnerId,
            ),
            mode: InsertMode.insertOrIgnore,
          );
        }
      }

      // Backfill saved_shows.show_id and deduplicate saved entries sharing a canonical show
      await customStatement('''
        UPDATE saved_shows
        SET show_id = (
          SELECT show_id FROM show_aliases
          WHERE show_aliases.group_title = saved_shows.group_title
        )
        WHERE show_id IS NULL
      ''');
      await customStatement('''
        DELETE FROM saved_shows
        WHERE show_id IS NOT NULL
          AND id NOT IN (
            SELECT MIN(id) FROM saved_shows
            WHERE show_id IS NOT NULL
            GROUP BY show_id
          )
      ''');

      // Backfill watch_history.show_id
      await customStatement('''
        UPDATE watch_history
        SET show_id = (
          SELECT show_id FROM show_aliases
          WHERE show_aliases.group_title = watch_history.group_title
        )
        WHERE show_id IS NULL
      ''');

      // Backfill show_episodes_cache.show_id and deduplicate by show_id
      await customStatement('''
        UPDATE show_episodes_cache
        SET show_id = (
          SELECT show_id FROM show_aliases
          WHERE show_aliases.group_title = show_episodes_cache.group_title
        )
        WHERE show_id IS NULL
      ''');
      await customStatement('''
        DELETE FROM show_episodes_cache
        WHERE show_id IS NOT NULL
          AND group_title NOT IN (
            SELECT MIN(group_title) FROM show_episodes_cache
            WHERE show_id IS NOT NULL
            GROUP BY show_id
          )
      ''');
    });
  }

  Future<void> _createIndexes() async {
    // source scoped browse pagination indexes
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_folders_source_title '
      'ON indexed_folders (source_id, clean_title)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_items_source_group '
      'ON media_items (source_id, group_title)',
    );

    // title indexes for joins, search NOT EXISTS, and show lookups
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_items_group_title '
      'ON media_items (group_title)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_folders_clean_title '
      'ON indexed_folders (clean_title)',
    );

    // show canonical aliases and external ID indexes
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_show_aliases_show_id '
      'ON show_aliases (show_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_show_external_ids_show_id '
      'ON show_external_ids (show_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_saved_shows_show_id '
      'ON saved_shows (show_id) WHERE show_id IS NOT NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_watch_history_show_ep '
      'ON watch_history (show_id, season, episode)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_episodes_cache_show_id '
      'ON show_episodes_cache (show_id) WHERE show_id IS NOT NULL',
    );

    // url indexes for prefix GLOB scans and streamUrl lookups
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_items_source_url '
      'ON media_items (source_id, direct_url)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_items_direct_url '
      'ON media_items (direct_url)',
    );

    // watch history indexes for progress lookups and continue watching
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_watch_group_url '
      'ON watch_history (group_title, stream_url)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_watch_group_recent '
      'ON watch_history (group_title, last_watched_at DESC)',
    );
  }

  Future<void> _createFts(Migrator m) async {
    // only group_title for search
    await customStatement('''
      CREATE VIRTUAL TABLE IF NOT EXISTS search_index USING fts5(
        group_title,
        content='media_items',
        content_rowid='id'
      )
    ''');
    // triggers to keep FTS index in sync
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS media_items_ai AFTER INSERT ON media_items BEGIN
        INSERT INTO search_index(rowid, group_title)
        VALUES (new.id, new.group_title);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS media_items_ad AFTER DELETE ON media_items BEGIN
        INSERT INTO search_index(search_index, rowid, group_title)
        VALUES ('delete', old.id, old.group_title);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS media_items_au
      AFTER UPDATE OF group_title ON media_items
      WHEN old.group_title != new.group_title
      BEGIN
        INSERT INTO search_index(search_index, rowid, group_title)
        VALUES ('delete', old.id, old.group_title);
        INSERT INTO search_index(rowid, group_title)
        VALUES (new.id, new.group_title);
      END
    ''');
  }

  // source operations

  Future<List<Source>> getAllSources() => select(sources).get();

  Stream<List<Source>> watchAllSources() => select(sources).watch();

  Future<Source> getSource(int id) =>
      (select(sources)..where((s) => s.id.equals(id))).getSingle();

  Future<int> insertSource(SourcesCompanion source) =>
      into(sources).insert(source);

  Future<bool> updateSource(Source source) => update(sources).replace(source);

  Future<int> deleteSource(int id) =>
      (delete(sources)..where((s) => s.id.equals(id))).go();

  Future<Source?> getSourceByUrl(String url) =>
      (select(sources)..where((s) => s.baseUrl.equals(url))).getSingleOrNull();

  Future<void> setSourceOnline(int id, bool online) =>
      (update(sources)..where((s) => s.id.equals(id))).write(
        SourcesCompanion(isOnline: Value(online)),
      );

  Future<void> setSourceLastScraped(int id, DateTime time) =>
      (update(sources)..where((s) => s.id.equals(id))).write(
        SourcesCompanion(lastScraped: Value(time)),
      );

  // media item operations

  Future<List<MediaItem>> getMediaItemsBySource(int sourceId) =>
      (select(mediaItems)..where((m) => m.sourceId.equals(sourceId))).get();

  Future<void> insertMediaItemsBatch(List<MediaItemsCompanion> items) async {
    await batch(
      (b) => b.insertAll(mediaItems, items, mode: InsertMode.insertOrIgnore),
    );
  }

  Future<int> deleteMediaItemsBySource(int sourceId) =>
      (delete(mediaItems)..where((m) => m.sourceId.equals(sourceId))).go();

  Future<void> updateEpisodeNumbers(Map<int, int> itemIdToEpisode) async {
    await batch((b) {
      for (final entry in itemIdToEpisode.entries) {
        b.update(
          mediaItems,
          MediaItemsCompanion(episode: Value(entry.value)),
          where: ($MediaItemsTable m) => m.id.equals(entry.key),
        );
      }
    });
  }

  Future<void> updateMediaItemFileSizes(Map<int, int> itemIdToSize) async {
    if (itemIdToSize.isEmpty) return;
    await batch((b) {
      for (final entry in itemIdToSize.entries) {
        b.update(
          mediaItems,
          MediaItemsCompanion(fileSize: Value(entry.value)),
          where: ($MediaItemsTable m) => m.id.equals(entry.key),
        );
      }
    });
  }

  Future<int> getMediaItemCount() async {
    final count = countAll();
    final query = selectOnly(mediaItems)..addColumns([count]);
    final result = await query.getSingle();
    return result.read(count) ?? 0;
  }

  Future<int> getMediaItemCountBySource(int sourceId) async {
    final count = countAll();
    final query = selectOnly(mediaItems)
      ..addColumns([count])
      ..where(mediaItems.sourceId.equals(sourceId));
    final result = await query.getSingle();
    return result.read(count) ?? 0;
  }

  Future<int> getIndexedFolderCountBySource(int sourceId) async {
    final count = countAll();
    final query = selectOnly(indexedFolders)
      ..addColumns([count])
      ..where(indexedFolders.sourceId.equals(sourceId));
    final result = await query.getSingle();
    return result.read(count) ?? 0;
  }

  // indexed folder operations
  Future<void> insertIndexedFoldersBatch(
    List<IndexedFoldersCompanion> folders,
  ) => batch(
    (b) =>
        b.insertAll(indexedFolders, folders, mode: InsertMode.insertOrReplace),
  );

  Future<void> markFolderScraped(
    int id, {
    String? cleanTitle,
    List<String>? failedUrls,
  }) => (update(indexedFolders)..where((f) => f.id.equals(id))).write(
    IndexedFoldersCompanion(
      isScraped: const Value(true),
      lastScraped: Value(DateTime.now()),
      cleanTitle: cleanTitle != null ? Value(cleanTitle) : const Value.absent(),
      scrapeErrors: failedUrls != null && failedUrls.isNotEmpty
          ? Value(jsonEncode(failedUrls))
          : const Value(null),
    ),
  );

  Future<IndexedFolder?> getFolderByUrl(String url) => (select(
    indexedFolders,
  )..where((f) => f.folderUrl.equals(url))).getSingleOrNull();

  Future<int> deleteIndexedFoldersBySource(int sourceId) =>
      (delete(indexedFolders)..where((f) => f.sourceId.equals(sourceId))).go();

  Stream<List<IndexedFolder>> watchFoldersBySource(int sourceId) => (select(
    indexedFolders,
  )..where((f) => f.sourceId.equals(sourceId))).watch();

  Future<List<IndexedFolder>> getIndexedFoldersBySource(int sourceId) =>
      (select(indexedFolders)..where((f) => f.sourceId.equals(sourceId))).get();

  Future<void> deleteIndexedFoldersByIds(List<int> ids) =>
      (delete(indexedFolders)..where((f) => f.id.isIn(ids))).go();

  Future<void> deleteMediaItemsByIds(List<int> ids) =>
      (delete(mediaItems)..where((m) => m.id.isIn(ids))).go();

  // external ID helpers

  static Map<String, String> normalizeExternalIds(Map<String, String> raw) {
    final normalized = <String, String>{};
    for (final entry in raw.entries) {
      final p = entry.key.trim().toLowerCase();
      var v = entry.value.trim();
      if (p.isEmpty || v.isEmpty) continue;
      if (p == 'imdb') v = v.toLowerCase();
      normalized[p] = v;
    }
    return normalized;
  }

  static Map<String, String> _extractExternalIdsFromShow(MediaShow show) {
    return normalizeExternalIds({
      if (show.simklId != null) 'simkl': show.simklId.toString(),
      if (show.tvdbId != null) 'tvdb': show.tvdbId.toString(),
      if (show.imdbId != null && show.imdbId!.isNotEmpty) 'imdb': show.imdbId!,
      if (show.tmdbId != null && show.tmdbId!.isNotEmpty) 'tmdb': show.tmdbId!,
      if (show.malId != null) 'mal': show.malId.toString(),
      if (show.anilistId != null) 'anilist': show.anilistId.toString(),
      if (show.anidbId != null && show.anidbId!.isNotEmpty)
        'anidb': show.anidbId!,
    });
  }

  static Map<String, String> _extractExternalIdsFromCompanion(
    MediaShowsCompanion c,
  ) {
    return normalizeExternalIds({
      if (c.simklId.present && c.simklId.value != null)
        'simkl': c.simklId.value.toString(),
      if (c.tvdbId.present && c.tvdbId.value != null)
        'tvdb': c.tvdbId.value.toString(),
      if (c.imdbId.present && (c.imdbId.value?.isNotEmpty ?? false))
        'imdb': c.imdbId.value!,
      if (c.tmdbId.present && (c.tmdbId.value?.isNotEmpty ?? false))
        'tmdb': c.tmdbId.value!,
      if (c.malId.present && c.malId.value != null)
        'mal': c.malId.value.toString(),
      if (c.anilistId.present && c.anilistId.value != null)
        'anilist': c.anilistId.value.toString(),
      if (c.anidbId.present && (c.anidbId.value?.isNotEmpty ?? false))
        'anidb': c.anidbId.value!,
    });
  }

  static Set<String> parseProviderSet(String raw) =>
      raw.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();

  static String formatProviderSet(Iterable<String> providers) {
    final sorted =
        providers
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toSet()
            .toList()
          ..sort();
    return sorted.join(',');
  }

  // media show operations

  Future<int?> getShowIdForGroupTitle(String groupTitle) async {
    final alias = await (select(
      showAliases,
    )..where((a) => a.groupTitle.equals(groupTitle))).getSingleOrNull();
    if (alias != null) return alias.showId;

    final direct = await (select(
      mediaShows,
    )..where((s) => s.groupTitle.equals(groupTitle))).getSingleOrNull();
    return direct?.id;
  }

  Future<List<String>> getGroupTitlesForShow(int showId) async {
    final aliases = await (select(
      showAliases,
    )..where((a) => a.showId.equals(showId))).get();
    final titles = aliases.map((a) => a.groupTitle).toSet();
    final show = await (select(
      mediaShows,
    )..where((s) => s.id.equals(showId))).getSingleOrNull();
    if (show != null) titles.add(show.groupTitle);
    return titles.toList();
  }

  Future<Map<String, String>> getExternalIdsForShow(int showId) async {
    final rows = await (select(
      showExternalIds,
    )..where((e) => e.showId.equals(showId))).get();
    return {for (final r in rows) r.provider: r.externalId};
  }

  Future<List<String>> getSavedAndWatchedGroupTitles() async {
    final rows = await customSelect('''
      SELECT DISTINCT group_title FROM saved_shows
      UNION
      SELECT DISTINCT group_title FROM watch_history
    ''').get();
    return rows.map((r) => r.data['group_title'] as String).toList();
  }

  Future<MediaShow?> getShowByGroupTitle(String groupTitle) async {
    final rows = await customSelect(
      '''
      SELECT s.* FROM media_shows s
      INNER JOIN show_aliases a ON a.show_id = s.id
      WHERE a.group_title = ?1
      LIMIT 1
      ''',
      variables: [Variable.withString(groupTitle)],
      readsFrom: {mediaShows, showAliases},
    ).get();
    if (rows.isNotEmpty) {
      return mediaShows.map(rows.first.data);
    }
    return (select(
      mediaShows,
    )..where((s) => s.groupTitle.equals(groupTitle))).getSingleOrNull();
  }

  Future<void> upsertShow(MediaShowsCompanion show) async {
    final title = show.groupTitle.present ? show.groupTitle.value : null;
    if (title == null || title.isEmpty) return;
    await resolveAndLinkShow(groupTitle: title, data: show);
  }

  Future<MediaShow> resolveAndLinkShow({
    required String groupTitle,
    required MediaShowsCompanion data,
    Map<String, String> externalIds = const {},
  }) {
    return transaction(
      () => _resolveAndLinkShowInTx(
        groupTitle: groupTitle,
        data: data,
        externalIds: externalIds,
      ),
    );
  }

  Future<MediaShow> _resolveAndLinkShowInTx({
    required String groupTitle,
    required MediaShowsCompanion data,
    Map<String, String> externalIds = const {},
  }) async {
    final mergedExtIds = {
      ..._extractExternalIdsFromCompanion(data),
      ...normalizeExternalIds(externalIds),
    };

    final matchedIds = <int>{};

    final alias = await (select(
      showAliases,
    )..where((a) => a.groupTitle.equals(groupTitle))).getSingleOrNull();
    if (alias != null) matchedIds.add(alias.showId);

    final directShow = await (select(
      mediaShows,
    )..where((s) => s.groupTitle.equals(groupTitle))).getSingleOrNull();
    if (directShow != null) matchedIds.add(directShow.id);

    for (final entry in mergedExtIds.entries) {
      final extRow =
          await (select(showExternalIds)..where(
                (e) =>
                    e.provider.equals(entry.key) &
                    e.externalId.equals(entry.value),
              ))
              .getSingleOrNull();
      if (extRow != null) matchedIds.add(extRow.showId);
    }

    late final int winnerId;

    if (matchedIds.isEmpty) {
      final providersStr = formatProviderSet(
        data.enrichedProviders.present
            ? parseProviderSet(data.enrichedProviders.value)
            : const <String>[],
      );
      final rawImdb = data.imdbId.present
          ? data.imdbId.value?.trim().toLowerCase()
          : null;
      winnerId = await into(mediaShows).insert(
        data.copyWith(
          groupTitle: Value(groupTitle),
          imdbId: data.imdbId.present
              ? Value((rawImdb != null && rawImdb.isNotEmpty) ? rawImdb : null)
              : const Value.absent(),
          enrichedProviders: Value(providersStr),
        ),
      );
    } else {
      final candidates = await (select(
        mediaShows,
      )..where((s) => s.id.isIn(matchedIds))).get();
      candidates.sort((a, b) {
        final aResolved = a.resolvedAt != null ? 0 : 1;
        final bResolved = b.resolvedAt != null ? 0 : 1;
        if (aResolved != bResolved) return aResolved.compareTo(bResolved);
        return a.id.compareTo(b.id);
      });

      winnerId = candidates.first.id;
      for (final loser in candidates.skip(1)) {
        await _mergeShowsInTx(winnerId, loser.id);
      }

      final winner = await (select(
        mediaShows,
      )..where((s) => s.id.equals(winnerId))).getSingle();

      final incomingProviders = data.enrichedProviders.present
          ? parseProviderSet(data.enrichedProviders.value)
          : const <String>{};
      final combinedProviders = {
        ...parseProviderSet(winner.enrichedProviders),
        ...incomingProviders,
      };

      T? pick<T>(Value<T?> incoming, T? existing) =>
          (incoming.present && incoming.value != null)
          ? incoming.value
          : existing;

      final normalizedImdb = pick(
        data.imdbId,
        winner.imdbId,
      )?.trim().toLowerCase();

      await (update(mediaShows)..where((s) => s.id.equals(winnerId))).write(
        MediaShowsCompanion(
          resolvedTitle: Value(pick(data.resolvedTitle, winner.resolvedTitle)),
          titleEn: Value(pick(data.titleEn, winner.titleEn)),
          mediaType: Value(pick(data.mediaType, winner.mediaType)),
          animeType: Value(pick(data.animeType, winner.animeType)),
          year: Value(pick(data.year, winner.year)),
          totalEpisodes: Value(pick(data.totalEpisodes, winner.totalEpisodes)),
          posterPath: Value(pick(data.posterPath, winner.posterPath)),
          fanartPath: Value(pick(data.fanartPath, winner.fanartPath)),
          overview: Value(pick(data.overview, winner.overview)),
          ratingSimkl: Value(pick(data.ratingSimkl, winner.ratingSimkl)),
          ratingMal: Value(pick(data.ratingMal, winner.ratingMal)),
          ratingImdb: Value(pick(data.ratingImdb, winner.ratingImdb)),
          ratingAnilist: Value(pick(data.ratingAnilist, winner.ratingAnilist)),
          simklId: Value(pick(data.simklId, winner.simklId)),
          simklSlug: Value(pick(data.simklSlug, winner.simklSlug)),
          imdbId: Value(
            (normalizedImdb != null && normalizedImdb.isNotEmpty)
                ? normalizedImdb
                : null,
          ),
          tmdbId: Value(pick(data.tmdbId, winner.tmdbId)),
          malId: Value(pick(data.malId, winner.malId)),
          anilistId: Value(pick(data.anilistId, winner.anilistId)),
          tvdbId: Value(pick(data.tvdbId, winner.tvdbId)),
          anidbId: Value(pick(data.anidbId, winner.anidbId)),
          resolvedAt: Value(
            data.resolvedAt.present ? data.resolvedAt.value : winner.resolvedAt,
          ),
          notFoundUntil: Value(
            data.notFoundUntil.present
                ? data.notFoundUntil.value
                : winner.notFoundUntil,
          ),
          enrichedProviders: Value(formatProviderSet(combinedProviders)),
        ),
      );
    }

    await into(showAliases).insert(
      ShowAliasesCompanion.insert(groupTitle: groupTitle, showId: winnerId),
      mode: InsertMode.insertOrReplace,
    );

    for (final entry in mergedExtIds.entries) {
      await into(showExternalIds).insert(
        ShowExternalIdsCompanion.insert(
          provider: entry.key,
          externalId: entry.value,
          showId: winnerId,
        ),
        mode: InsertMode.insertOrReplace,
      );
    }

    await _backfillShowIdForAliasInTx(groupTitle, winnerId);

    return (select(
      mediaShows,
    )..where((s) => s.id.equals(winnerId))).getSingle();
  }

  Future<void> _mergeShowsInTx(int winnerId, int loserId) async {
    if (winnerId == loserId) return;

    final winner = await (select(
      mediaShows,
    )..where((s) => s.id.equals(winnerId))).getSingleOrNull();
    final loser = await (select(
      mediaShows,
    )..where((s) => s.id.equals(loserId))).getSingleOrNull();
    if (winner == null || loser == null) return;

    await (update(showAliases)..where((a) => a.showId.equals(loserId))).write(
      ShowAliasesCompanion(showId: Value(winnerId)),
    );
    await into(showAliases).insert(
      ShowAliasesCompanion.insert(
        groupTitle: loser.groupTitle,
        showId: winnerId,
      ),
      mode: InsertMode.insertOrIgnore,
    );

    final loserExtIds = await (select(
      showExternalIds,
    )..where((e) => e.showId.equals(loserId))).get();
    for (final ext in loserExtIds) {
      await into(showExternalIds).insert(
        ShowExternalIdsCompanion.insert(
          provider: ext.provider,
          externalId: ext.externalId,
          showId: winnerId,
        ),
        mode: InsertMode.insertOrIgnore,
      );
    }
    await (delete(
      showExternalIds,
    )..where((e) => e.showId.equals(loserId))).go();

    final combinedProviders = {
      ...parseProviderSet(winner.enrichedProviders),
      ...parseProviderSet(loser.enrichedProviders),
    };

    await (update(mediaShows)..where((s) => s.id.equals(winnerId))).write(
      MediaShowsCompanion(
        resolvedTitle: Value(winner.resolvedTitle ?? loser.resolvedTitle),
        titleEn: Value(winner.titleEn ?? loser.titleEn),
        mediaType: Value(winner.mediaType ?? loser.mediaType),
        animeType: Value(winner.animeType ?? loser.animeType),
        year: Value(winner.year ?? loser.year),
        totalEpisodes: Value(winner.totalEpisodes ?? loser.totalEpisodes),
        posterPath: Value(winner.posterPath ?? loser.posterPath),
        fanartPath: Value(winner.fanartPath ?? loser.fanartPath),
        overview: Value(winner.overview ?? loser.overview),
        ratingSimkl: Value(winner.ratingSimkl ?? loser.ratingSimkl),
        ratingMal: Value(winner.ratingMal ?? loser.ratingMal),
        ratingImdb: Value(winner.ratingImdb ?? loser.ratingImdb),
        ratingAnilist: Value(winner.ratingAnilist ?? loser.ratingAnilist),
        simklId: Value(winner.simklId ?? loser.simklId),
        simklSlug: Value(winner.simklSlug ?? loser.simklSlug),
        imdbId: Value(winner.imdbId ?? loser.imdbId),
        tmdbId: Value(winner.tmdbId ?? loser.tmdbId),
        malId: Value(winner.malId ?? loser.malId),
        anilistId: Value(winner.anilistId ?? loser.anilistId),
        tvdbId: Value(winner.tvdbId ?? loser.tvdbId),
        anidbId: Value(winner.anidbId ?? loser.anidbId),
        resolvedAt: Value(winner.resolvedAt ?? loser.resolvedAt),
        notFoundUntil: Value(
          winner.resolvedAt != null || loser.resolvedAt != null
              ? null
              : (winner.notFoundUntil ?? loser.notFoundUntil),
        ),
        enrichedProviders: Value(formatProviderSet(combinedProviders)),
      ),
    );

    // Deduplicate saved_shows
    final winnerSaved = await (select(
      savedShows,
    )..where((b) => b.showId.equals(winnerId))).get();
    final loserSaved = await (select(
      savedShows,
    )..where((b) => b.showId.equals(loserId))).get();
    if (winnerSaved.isNotEmpty) {
      await (delete(savedShows)..where((b) => b.showId.equals(loserId))).go();
    } else if (loserSaved.isNotEmpty) {
      await (update(savedShows)..where((b) => b.id.equals(loserSaved.first.id)))
          .write(SavedShowsCompanion(showId: Value(winnerId)));
      if (loserSaved.length > 1) {
        await (delete(savedShows)..where(
              (b) =>
                  b.showId.equals(loserId) &
                  b.id.isNotIn([loserSaved.first.id]),
            ))
            .go();
      }
    }

    // Merge watch_history rows from loser into winner
    final loserHistory = await (select(
      watchHistory,
    )..where((w) => w.showId.equals(loserId))).get();
    for (final lRow in loserHistory) {
      await _mergeWatchRowIntoShowInTx(lRow, winnerId);
    }

    // Merge show_episodes_cache
    final winnerCache = await (select(
      showEpisodesCache,
    )..where((c) => c.showId.equals(winnerId))).get();
    final loserCache = await (select(
      showEpisodesCache,
    )..where((c) => c.showId.equals(loserId))).get();
    if (winnerCache.isNotEmpty || loserCache.isEmpty) {
      await (delete(
        showEpisodesCache,
      )..where((c) => c.showId.equals(loserId))).go();
    } else {
      await (update(showEpisodesCache)
            ..where((c) => c.groupTitle.equals(loserCache.first.groupTitle)))
          .write(ShowEpisodesCacheCompanion(showId: Value(winnerId)));
      if (loserCache.length > 1) {
        await (delete(
          showEpisodesCache,
        )..where((c) => c.showId.equals(loserId))).go();
      }
    }

    await (delete(mediaShows)..where((s) => s.id.equals(loserId))).go();
  }

  Future<void> _mergeWatchRowIntoShowInTx(
    WatchHistoryData row,
    int targetShowId,
  ) async {
    final existing =
        await (select(watchHistory)..where((w) {
              if (row.season != null && row.episode != null) {
                return w.showId.equals(targetShowId) &
                    w.season.equals(row.season!) &
                    w.episode.equals(row.episode!);
              }
              return w.showId.equals(targetShowId) &
                  w.streamUrl.equals(row.streamUrl);
            }))
            .getSingleOrNull();

    if (existing != null && existing.id != row.id) {
      final useRowProgress = row.lastWatchedAt.isAfter(existing.lastWatchedAt);
      final maxDuration = row.durationMs > existing.durationMs
          ? row.durationMs
          : existing.durationMs;
      await (update(
        watchHistory,
      )..where((w) => w.id.equals(existing.id))).write(
        WatchHistoryCompanion(
          isCompleted: Value(existing.isCompleted || row.isCompleted),
          positionMs: Value(
            useRowProgress ? row.positionMs : existing.positionMs,
          ),
          durationMs: Value(maxDuration),
          lastWatchedAt: Value(
            useRowProgress ? row.lastWatchedAt : existing.lastWatchedAt,
          ),
          episodeTitle: Value(existing.episodeTitle ?? row.episodeTitle),
        ),
      );
      await (delete(watchHistory)..where((w) => w.id.equals(row.id))).go();
    } else {
      await (update(watchHistory)..where((w) => w.id.equals(row.id))).write(
        WatchHistoryCompanion(showId: Value(targetShowId)),
      );
    }
  }

  Future<void> _backfillShowIdForAliasInTx(
    String groupTitle,
    int showId,
  ) async {
    final unlinkedSaved = await (select(
      savedShows,
    )..where((b) => b.groupTitle.equals(groupTitle))).getSingleOrNull();
    if (unlinkedSaved != null && unlinkedSaved.showId != showId) {
      final existingSaved = await (select(
        savedShows,
      )..where((b) => b.showId.equals(showId))).getSingleOrNull();
      if (existingSaved != null && existingSaved.id != unlinkedSaved.id) {
        await (delete(
          savedShows,
        )..where((b) => b.id.equals(unlinkedSaved.id))).go();
      } else {
        await (update(savedShows)..where((b) => b.id.equals(unlinkedSaved.id)))
            .write(SavedShowsCompanion(showId: Value(showId)));
      }
    }

    final unlinkedWatch =
        await (select(watchHistory)..where(
              (w) =>
                  w.groupTitle.equals(groupTitle) &
                  (w.showId.isNull() | w.showId.equals(showId).not()),
            ))
            .get();
    for (final wRow in unlinkedWatch) {
      await _mergeWatchRowIntoShowInTx(wRow, showId);
    }

    final unlinkedCache =
        await (select(showEpisodesCache)..where(
              (c) => c.groupTitle.equals(groupTitle) & c.showId.isNull(),
            ))
            .getSingleOrNull();
    if (unlinkedCache != null) {
      final existingCache = await (select(
        showEpisodesCache,
      )..where((c) => c.showId.equals(showId))).getSingleOrNull();
      if (existingCache != null &&
          existingCache.groupTitle != unlinkedCache.groupTitle) {
        await (delete(
          showEpisodesCache,
        )..where((c) => c.groupTitle.equals(unlinkedCache.groupTitle))).go();
      } else {
        await (update(showEpisodesCache)
              ..where((c) => c.groupTitle.equals(unlinkedCache.groupTitle)))
            .write(ShowEpisodesCacheCompanion(showId: Value(showId)));
      }
    }
  }

  // Detaches all aliases of a canonical show and clears cached metadata/external IDs
  // while preserving bookmarks & watch history under original groupTitles.
  Future<List<String>> detachAndClearShow(String groupTitle) async {
    return transaction(() async {
      final showId = await getShowIdForGroupTitle(groupTitle);
      if (showId == null) {
        await clearEpisodeCache(groupTitle);
        return [groupTitle];
      }

      final aliases = await getGroupTitlesForShow(showId);

      await (delete(
            showEpisodesCache,
          )..where((c) => c.showId.equals(showId) | c.groupTitle.isIn(aliases)))
          .go();

      await (update(savedShows)..where((b) => b.showId.equals(showId))).write(
        const SavedShowsCompanion(showId: Value(null)),
      );
      await (update(watchHistory)..where((w) => w.showId.equals(showId))).write(
        const WatchHistoryCompanion(showId: Value(null)),
      );

      await (delete(
        showExternalIds,
      )..where((e) => e.showId.equals(showId))).go();
      await (delete(showAliases)..where((a) => a.showId.equals(showId))).go();
      await (delete(mediaShows)..where((s) => s.id.equals(showId))).go();

      return aliases;
    });
  }

  // Detaches only this groupTitle alias (leaving sibling aliases intact if any)
  // and rebinds it to a manually chosen match.
  Future<MediaShow> rebindAliasToManualMatch({
    required String groupTitle,
    required MediaShowsCompanion data,
    Map<String, String> externalIds = const {},
  }) async {
    return transaction(() async {
      final oldShowId = await getShowIdForGroupTitle(groupTitle);
      if (oldShowId != null) {
        await (delete(
          showAliases,
        )..where((a) => a.groupTitle.equals(groupTitle))).go();
        await (update(savedShows)
              ..where((b) => b.groupTitle.equals(groupTitle)))
            .write(const SavedShowsCompanion(showId: Value(null)));
        await (update(watchHistory)
              ..where((w) => w.groupTitle.equals(groupTitle)))
            .write(const WatchHistoryCompanion(showId: Value(null)));
        await (delete(
          showEpisodesCache,
        )..where((c) => c.groupTitle.equals(groupTitle))).go();

        final remainingAliases = await (select(
          showAliases,
        )..where((a) => a.showId.equals(oldShowId))).get();

        if (remainingAliases.isEmpty) {
          await (delete(
            showEpisodesCache,
          )..where((c) => c.showId.equals(oldShowId))).go();
          await (update(savedShows)..where((b) => b.showId.equals(oldShowId)))
              .write(const SavedShowsCompanion(showId: Value(null)));
          await (update(watchHistory)..where((w) => w.showId.equals(oldShowId)))
              .write(const WatchHistoryCompanion(showId: Value(null)));
          await (delete(
            showExternalIds,
          )..where((e) => e.showId.equals(oldShowId))).go();
          await (delete(mediaShows)..where((s) => s.id.equals(oldShowId))).go();
        } else {
          final oldShow = await (select(
            mediaShows,
          )..where((s) => s.id.equals(oldShowId))).getSingleOrNull();
          if (oldShow != null && oldShow.groupTitle == groupTitle) {
            await (update(
              mediaShows,
            )..where((s) => s.id.equals(oldShowId))).write(
              MediaShowsCompanion(
                groupTitle: Value(remainingAliases.first.groupTitle),
              ),
            );
          }
        }
      }

      return _resolveAndLinkShowInTx(
        groupTitle: groupTitle,
        data: data,
        externalIds: externalIds,
      );
    });
  }

  Future<void> clearShowCache(String groupTitle) async {
    final showId = await getShowIdForGroupTitle(groupTitle);
    if (showId != null) {
      await (update(mediaShows)..where((s) => s.id.equals(showId))).write(
        const MediaShowsCompanion(
          resolvedAt: Value(null),
          notFoundUntil: Value(null),
        ),
      );
    } else {
      await (update(
        mediaShows,
      )..where((s) => s.groupTitle.equals(groupTitle))).write(
        const MediaShowsCompanion(
          resolvedAt: Value(null),
          notFoundUntil: Value(null),
        ),
      );
    }
    await clearEpisodeCache(groupTitle);
  }

  Future<void> deleteShowCache(String groupTitle) async {
    await detachAndClearShow(groupTitle);
  }

  Future<Map<(int, int), String>?> getCachedEpisodes(String groupTitle) async {
    final row = await customSelect(
      '''
      SELECT episodes_json FROM show_episodes_cache
      WHERE group_title IN ($_kGroupTitlesSubquery)
         OR (show_id IS NOT NULL AND show_id = (
           SELECT show_id FROM show_aliases WHERE group_title = ?1
         ))
      LIMIT 1
      ''',
      variables: [Variable.withString(groupTitle)],
      readsFrom: {showEpisodesCache, showAliases},
    ).getSingleOrNull();

    if (row == null) return null;
    final jsonStr = row.data['episodes_json'] as String?;
    if (jsonStr == null || jsonStr.isEmpty) return null;

    try {
      final decoded = jsonDecode(jsonStr) as Map<String, dynamic>;
      final result = <(int, int), String>{};
      for (final entry in decoded.entries) {
        final parts = entry.key.split(':');
        if (parts.length == 2) {
          final s = int.tryParse(parts[0]);
          final e = int.tryParse(parts[1]);
          if (s != null && e != null) {
            result[(s, e)] = entry.value.toString();
          }
        }
      }
      return result;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveCachedEpisodes(
    String groupTitle,
    Map<(int, int), String> episodes,
  ) async {
    if (episodes.isEmpty) return;
    final Map<String, String> jsonMap = {
      for (final entry in episodes.entries)
        '${entry.key.$1}:${entry.key.$2}': entry.value,
    };
    final jsonStr = jsonEncode(jsonMap);
    final showId = await getShowIdForGroupTitle(groupTitle);
    String targetKey = groupTitle;
    if (showId != null) {
      final show = await (select(
        mediaShows,
      )..where((s) => s.id.equals(showId))).getSingleOrNull();
      if (show != null) targetKey = show.groupTitle;
    }

    await transaction(() async {
      if (showId != null) {
        await (delete(showEpisodesCache)..where(
              (c) =>
                  c.showId.equals(showId) &
                  c.groupTitle.equals(targetKey).not(),
            ))
            .go();
      }
      await into(showEpisodesCache).insert(
        ShowEpisodesCacheCompanion(
          groupTitle: Value(targetKey),
          showId: Value(showId),
          episodesJson: Value(jsonStr),
          cachedAt: Value(DateTime.now()),
        ),
        onConflict: DoUpdate(
          (old) => ShowEpisodesCacheCompanion(
            showId: Value(showId),
            episodesJson: Value(jsonStr),
            cachedAt: Value(DateTime.now()),
          ),
          target: [showEpisodesCache.groupTitle],
        ),
      );
    });
  }

  Future<void> clearEpisodeCache(String groupTitle) async {
    await customStatement(
      '''
      DELETE FROM show_episodes_cache
      WHERE group_title IN ($_kGroupTitlesSubquery)
         OR (show_id IS NOT NULL AND show_id = (
           SELECT show_id FROM show_aliases WHERE group_title = ?1
         ))
      ''',
      [groupTitle],
    );
  }

  Future<void> insertShowStub(String groupTitle, int year) async {
    await transaction(() async {
      final existingAlias = await (select(
        showAliases,
      )..where((a) => a.groupTitle.equals(groupTitle))).getSingleOrNull();
      if (existingAlias != null) return;

      final existingShow = await (select(
        mediaShows,
      )..where((s) => s.groupTitle.equals(groupTitle))).getSingleOrNull();

      final int showId;
      if (existingShow != null) {
        showId = existingShow.id;
      } else {
        showId = await into(mediaShows).insert(
          MediaShowsCompanion(groupTitle: Value(groupTitle), year: Value(year)),
        );
      }
      await into(showAliases).insert(
        ShowAliasesCompanion.insert(groupTitle: groupTitle, showId: showId),
        mode: InsertMode.insertOrIgnore,
      );
      await _backfillShowIdForAliasInTx(groupTitle, showId);
    });
  }

  static const _kGroupTitlesSubquery = '''
    SELECT a2.group_title FROM show_aliases a2
    WHERE a2.show_id = (
      SELECT show_id FROM show_aliases WHERE group_title = ?1
    )
    UNION
    SELECT ?1
  ''';

  Future<List<MediaItem>> getMediaItemsByGroupTitle(String groupTitle) async {
    final rows = await customSelect(
      '''
      SELECT m.* FROM media_items m
      WHERE m.group_title IN ($_kGroupTitlesSubquery)
      ORDER BY m.group_title, m.id
      ''',
      variables: [Variable.withString(groupTitle)],
      readsFrom: {mediaItems, showAliases},
    ).get();

    return rows.map((row) => mediaItems.map(row.data)).toList();
  }

  // using case sensitive GLOB for floderurl
  Future<List<MediaItem>> getMediaItemsByFolderUrl(
    int sourceId,
    String folderUrl,
  ) async {
    final escaped = folderUrl
        .replaceAll(r'\', r'\\')
        .replaceAll('[', r'\[')
        .replaceAll(']', r'\]')
        .replaceAll('*', r'\*')
        .replaceAll('?', r'\?');
    final rows = await customSelect(
      'SELECT * FROM media_items WHERE source_id = ?1 AND direct_url GLOB ?2',
      variables: [Variable.withInt(sourceId), Variable.withString('$escaped*')],
      readsFrom: {mediaItems},
    ).get();
    return rows.map((row) => mediaItems.map(row.data)).toList();
  }

  // case sensitive
  Future<void> deleteMediaItemsByFolderUrl(
    int sourceId,
    String folderUrl,
  ) async {
    final escaped = folderUrl
        .replaceAll(r'\', r'\\')
        .replaceAll('[', r'\[')
        .replaceAll(']', r'\]')
        .replaceAll('*', r'\*')
        .replaceAll('?', r'\?');
    await customStatement(
      'DELETE FROM media_items WHERE source_id = ?1 AND direct_url GLOB ?2',
      [sourceId, '$escaped*'],
    );
  }

  Future<List<MediaItem>> getMediaItemsForEpisode({
    required String groupTitle,
    int? season,
    int? episode,
  }) async {
    if (episode == null) {
      return getMediaItemsByGroupTitle(groupTitle);
    }

    final rows = await customSelect(
      '''
      SELECT m.* FROM media_items m
      WHERE m.group_title IN ($_kGroupTitlesSubquery)
        AND m.episode = ?2
        AND (?3 IS NULL OR m.season = ?3)
      ORDER BY m.group_title, m.id
      ''',
      variables: [
        Variable.withString(groupTitle),
        Variable.withInt(episode),
        Variable<int>(season),
      ],
      readsFrom: {mediaItems, showAliases},
    ).get();

    return rows.map((row) => mediaItems.map(row.data)).toList();
  }

  Stream<List<MediaItem>> watchMediaItemsByGroupTitle(String groupTitle) {
    return customSelect(
      '''
      SELECT m.* FROM media_items m
      WHERE m.group_title IN ($_kGroupTitlesSubquery)
      ORDER BY m.group_title, m.id
      ''',
      variables: [Variable.withString(groupTitle)],
      readsFrom: {mediaItems, showAliases},
    ).watch().map(
      (rows) => rows.map((row) => mediaItems.map(row.data)).toList(),
    );
  }

  // FTS5 search on titles + indexed folders
  static const _kSearchSql = '''
    WITH matched_titles AS (
      SELECT DISTINCT group_title FROM search_index WHERE search_index MATCH ?1
      UNION
      SELECT a.group_title FROM show_aliases a
      INNER JOIN media_shows s ON a.show_id = s.id
      WHERE s.resolved_title LIKE ?2 ESCAPE '\\'
         OR s.title_en LIKE ?2 ESCAPE '\\'
         OR REPLACE(s.resolved_title, '-', '') LIKE ?2 ESCAPE '\\'
         OR REPLACE(s.title_en, '-', '') LIKE ?2 ESCAPE '\\'
      UNION
      SELECT group_title FROM media_shows
      WHERE resolved_title LIKE ?2 ESCAPE '\\'
         OR title_en LIKE ?2 ESCAPE '\\'
         OR REPLACE(resolved_title, '-', '') LIKE ?2 ESCAPE '\\'
         OR REPLACE(title_en, '-', '') LIKE ?2 ESCAPE '\\'
    )
    SELECT
      COALESCE('show:' || CAST(a.show_id AS TEXT), 'title:' || m.group_title) as result_key,
      COALESCE(s.group_title, m.group_title) as group_title,
      s.resolved_title, s.title_en, s.poster_path,
      CASE
        WHEN s.mal_id IS NOT NULL OR s.anilist_id IS NOT NULL OR s.anidb_id IS NOT NULL THEN 'anime'
        WHEN s.media_type IS NOT NULL THEN s.media_type
        WHEN MAX(CASE WHEN m.season IS NOT NULL OR m.episode IS NOT NULL THEN 1 ELSE 0 END) = 1 THEN 'tv'
        ELSE 'movie'
      END as media_type,
      s.year,
      COUNT(m.id) as item_count,
      NULL as folder_url,
      1 as is_scraped,
      1 as auto_scrape
    FROM matched_titles mt
    INNER JOIN media_items m ON m.group_title = mt.group_title
    LEFT JOIN show_aliases a ON m.group_title = a.group_title
    LEFT JOIN media_shows s ON a.show_id = s.id
    GROUP BY COALESCE('show:' || CAST(a.show_id AS TEXT), 'title:' || m.group_title)

    UNION ALL

    SELECT
      f.folder_url as result_key,
      f.clean_title as group_title,
      s.resolved_title, s.title_en, s.poster_path,
      CASE
        WHEN s.mal_id IS NOT NULL OR s.anilist_id IS NOT NULL OR s.anidb_id IS NOT NULL THEN 'anime'
        WHEN s.media_type IS NOT NULL THEN s.media_type
        ELSE 'tv'
      END as media_type,
      COALESCE(s.year, f.year) as year,
      0 as item_count,
      f.folder_url as folder_url,
      f.is_scraped as is_scraped,
      src.auto_scrape as auto_scrape
    FROM indexed_folders f
    LEFT JOIN show_aliases a ON f.clean_title = a.group_title
    LEFT JOIN media_shows s ON a.show_id = s.id
    LEFT JOIN sources src ON f.source_id = src.id
    WHERE (
      f.clean_title LIKE ?2 ESCAPE '\\'
      OR REPLACE(f.clean_title, '-', '') LIKE ?2 ESCAPE '\\'
    )
    AND NOT EXISTS (
      SELECT 1 FROM media_items m3 WHERE m3.group_title = f.clean_title
    )
    AND NOT EXISTS (
      SELECT 1
      FROM show_aliases sa
      INNER JOIN media_items m4 ON m4.group_title = sa.group_title
      WHERE a.show_id IS NOT NULL AND sa.show_id = a.show_id
    )

    ORDER BY item_count DESC
    LIMIT 50
  ''';

  static final _kSearchSeparatorPattern = RegExp(
    r'''[\s\-–—_:;.'’"`/,!?()\[\]]+''',
  );

  static ({String fts, String like})? _buildSearchPatterns(String query) {
    final tokens = query
        .trim()
        .split(_kSearchSeparatorPattern)
        .where((t) => t.isNotEmpty)
        .toList();
    if (tokens.isEmpty) return null;

    final fts = tokens.map((t) => '"${t.replaceAll('"', '""')}"*').join(' ');
    final likeTokens = tokens.map(
      (t) => t
          .replaceAll('\\', '\\\\')
          .replaceAll('%', '\\%')
          .replaceAll('_', '\\_'),
    );
    final like = '%${likeTokens.join('%')}%';
    return (fts: fts, like: like);
  }

  Future<List<Map<String, dynamic>>> searchShows(String query) async {
    final patterns = _buildSearchPatterns(query);
    if (patterns == null) return [];
    final results = await customSelect(
      _kSearchSql,
      variables: [
        Variable.withString(patterns.fts),
        Variable.withString(patterns.like),
      ],
      readsFrom: {mediaItems, mediaShows, showAliases, indexedFolders},
    ).get();
    return results.map((row) => row.data).toList();
  }

  Stream<List<Map<String, dynamic>>> watchSearchShows(String query) {
    final patterns = _buildSearchPatterns(query);
    if (patterns == null) return Stream.value([]);
    return customSelect(
      _kSearchSql,
      variables: [
        Variable.withString(patterns.fts),
        Variable.withString(patterns.like),
      ],
      readsFrom: {mediaItems, mediaShows, showAliases, indexedFolders},
    ).watch().map((rows) => rows.map((row) => row.data).toList());
  }

  Future<List<IndexedFolder>> getFoldersByGroupTitle(String groupTitle) async {
    final rows = await customSelect(
      '''
      SELECT f.*
      FROM indexed_folders f
      WHERE f.clean_title IN ($_kGroupTitlesSubquery)
      ''',
      variables: [Variable.withString(groupTitle)],
      readsFrom: {indexedFolders, showAliases},
    ).get();
    return rows.map((row) => indexedFolders.map(row.data)).toList();
  }

  Stream<List<IndexedFolder>> watchFoldersByGroupTitle(String groupTitle) {
    return customSelect(
      '''
      SELECT f.*
      FROM indexed_folders f
      WHERE f.clean_title IN ($_kGroupTitlesSubquery)
      ''',
      variables: [Variable.withString(groupTitle)],
      readsFrom: {indexedFolders, showAliases},
    ).watch().map(
      (rows) => rows.map((row) => indexedFolders.map(row.data)).toList(),
    );
  }

  Stream<bool> watchHasIndexedContent() {
    return customSelect(
          '''
      SELECT (
        EXISTS (SELECT 1 FROM media_items) OR
        EXISTS (SELECT 1 FROM indexed_folders)
      ) AS has_indexed
      ''',
          readsFrom: {mediaItems, indexedFolders},
        )
        .watchSingle()
        .map((row) => (row.data['has_indexed'] as int? ?? 0) == 1)
        .distinct();
  }

  Future<List<Map<String, dynamic>>> getShowsBySource(
    int sourceId, {
    String? searchQuery,
    int limit = 100,
    int offset = 0,
  }) async {
    final hasSearch = searchQuery != null && searchQuery.trim().isNotEmpty;
    final patterns = hasSearch ? _buildSearchPatterns(searchQuery) : null;
    if (hasSearch && patterns == null) return [];

    // try indexed_folders first (grouped sources)
    final foldersResult =
        await (patterns != null
                ? customSelect(
                    '''
                SELECT clean_title, folder_url, is_scraped, year
                FROM indexed_folders
                WHERE source_id = ?1
                  AND (
                    clean_title LIKE ?2 ESCAPE '\\'
                    OR REPLACE(clean_title, '-', '') LIKE ?2 ESCAPE '\\'
                  )
                GROUP BY clean_title, folder_url
                ORDER BY clean_title ASC
                LIMIT ?3 OFFSET ?4
                ''',
                    variables: [
                      Variable.withInt(sourceId),
                      Variable.withString(patterns.like),
                      Variable.withInt(limit),
                      Variable.withInt(offset),
                    ],
                    readsFrom: {indexedFolders},
                  )
                : customSelect(
                    '''
                SELECT clean_title, folder_url, is_scraped, year
                FROM indexed_folders
                WHERE source_id = ?1
                GROUP BY clean_title, folder_url
                ORDER BY clean_title ASC
                LIMIT ?2 OFFSET ?3
                ''',
                    variables: [
                      Variable.withInt(sourceId),
                      Variable.withInt(limit),
                      Variable.withInt(offset),
                    ],
                    readsFrom: {indexedFolders},
                  ))
            .get();

    // if we got results, or we are past the first page, use folders
    if (foldersResult.isNotEmpty || offset > 0) {
      return foldersResult
          .map(
            (r) => {
              'group_title': r.read<String>('clean_title'),
              'folder_url': r.readNullable<String>('folder_url'),
              'is_scraped': r.read<bool>('is_scraped') ? 1 : 0,
              'year': r.readNullable<int>('year'),
            },
          )
          .toList();
    }

    // fallback to media_items distinct group titles (flat sources)
    final itemsResult =
        await (patterns != null
                ? customSelect(
                    '''
                SELECT group_title
                FROM media_items
                WHERE source_id = ?1
                  AND (
                    group_title LIKE ?2 ESCAPE '\\'
                    OR REPLACE(group_title, '-', '') LIKE ?2 ESCAPE '\\'
                  )
                GROUP BY group_title
                ORDER BY group_title ASC
                LIMIT ?3 OFFSET ?4
                ''',
                    variables: [
                      Variable.withInt(sourceId),
                      Variable.withString(patterns.like),
                      Variable.withInt(limit),
                      Variable.withInt(offset),
                    ],
                    readsFrom: {mediaItems},
                  )
                : customSelect(
                    '''
                SELECT group_title
                FROM media_items
                WHERE source_id = ?1
                GROUP BY group_title
                ORDER BY group_title ASC
                LIMIT ?2 OFFSET ?3
                ''',
                    variables: [
                      Variable.withInt(sourceId),
                      Variable.withInt(limit),
                      Variable.withInt(offset),
                    ],
                    readsFrom: {mediaItems},
                  ))
            .get();
    return itemsResult
        .map(
          (r) => {
            'group_title': r.read<String>('group_title'),
            'folder_url': null,
            'is_scraped': 1,
            'year': null,
          },
        )
        .toList();
  }

  Future<List<String>> getShowTitlesBySource(
    int sourceId, {
    String? searchQuery,
    int limit = 100,
    int offset = 0,
  }) async {
    final shows = await getShowsBySource(
      sourceId,
      searchQuery: searchQuery,
      limit: limit,
      offset: offset,
    );
    return shows.map((s) => s['group_title'] as String).toList();
  }

  // saved shows

  Future<bool> isShowSaved(String groupTitle) async {
    final showId = await getShowIdForGroupTitle(groupTitle);
    final row =
        await (select(savedShows)
              ..where(
                (b) => showId != null
                    ? (b.groupTitle.equals(groupTitle) |
                          b.showId.equals(showId))
                    : b.groupTitle.equals(groupTitle),
              )
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  Stream<bool> watchIsShowSaved(String groupTitle) {
    return customSelect(
          '''
      SELECT EXISTS (
        SELECT 1 FROM saved_shows b
        WHERE b.group_title IN ($_kGroupTitlesSubquery)
           OR (b.show_id IS NOT NULL AND b.show_id = (
             SELECT show_id FROM show_aliases WHERE group_title = ?1
           ))
      ) AS is_saved
      ''',
          variables: [Variable.withString(groupTitle)],
          readsFrom: {savedShows, showAliases},
        )
        .watchSingle()
        .map((row) => (row.data['is_saved'] as int? ?? 0) == 1)
        .distinct();
  }

  Future<void> saveShow(String groupTitle) async {
    await transaction(() async {
      final showId = await getShowIdForGroupTitle(groupTitle);
      if (showId != null) {
        final existing =
            await (select(savedShows)
                  ..where((b) => b.showId.equals(showId))
                  ..limit(1))
                .getSingleOrNull();
        if (existing != null) return;
      }
      await into(savedShows).insert(
        SavedShowsCompanion(
          groupTitle: Value(groupTitle),
          showId: Value(showId),
        ),
        mode: InsertMode.insertOrIgnore,
      );
    });
  }

  Future<int> removeSavedShow(String groupTitle) async {
    final showId = await getShowIdForGroupTitle(groupTitle);
    final aliases = showId != null
        ? await getGroupTitlesForShow(showId)
        : [groupTitle];
    return (delete(savedShows)..where(
          (b) => showId != null
              ? (b.groupTitle.isIn(aliases) | b.showId.equals(showId))
              : b.groupTitle.equals(groupTitle),
        ))
        .go();
  }

  Future<bool> toggleSaveShow(String groupTitle) async {
    final exists = await isShowSaved(groupTitle);
    if (exists) {
      await removeSavedShow(groupTitle);
      return false;
    } else {
      await saveShow(groupTitle);
      return true;
    }
  }

  Stream<List<Map<String, dynamic>>> watchSavedShows() {
    return customSelect(
      '''
      SELECT
        COALESCE(s.group_title, b.group_title) as group_title,
        s.resolved_title,
        s.title_en,
        s.poster_path,
        CASE
          WHEN s.mal_id IS NOT NULL OR s.anilist_id IS NOT NULL OR s.anidb_id IS NOT NULL THEN 'anime'
          WHEN s.media_type IS NOT NULL THEN s.media_type
          WHEN EXISTS (
            SELECT 1 FROM media_items m
            WHERE (
              m.group_title = b.group_title
              OR (COALESCE(b.show_id, a.show_id) IS NOT NULL AND m.group_title IN (
                SELECT sa.group_title FROM show_aliases sa WHERE sa.show_id = COALESCE(b.show_id, a.show_id)
              ))
            )
            AND (m.season IS NOT NULL OR m.episode IS NOT NULL)
          ) THEN 'tv'
          ELSE 'movie'
        END as media_type,
        s.year,
        (SELECT COUNT(m.id) FROM media_items m
         WHERE m.group_title = b.group_title
            OR (COALESCE(b.show_id, a.show_id) IS NOT NULL AND m.group_title IN (
              SELECT sa.group_title FROM show_aliases sa WHERE sa.show_id = COALESCE(b.show_id, a.show_id)
            ))) as item_count,
        (SELECT f.folder_url FROM indexed_folders f
         WHERE f.clean_title = b.group_title
            OR (COALESCE(b.show_id, a.show_id) IS NOT NULL AND f.clean_title IN (
              SELECT sa.group_title FROM show_aliases sa WHERE sa.show_id = COALESCE(b.show_id, a.show_id)
            ))
         LIMIT 1) as folder_url,
        1 as is_scraped,
        1 as auto_scrape
      FROM saved_shows b
      LEFT JOIN show_aliases a ON b.group_title = a.group_title
      LEFT JOIN media_shows s ON COALESCE(b.show_id, a.show_id) = s.id
      GROUP BY COALESCE('show:' || CAST(COALESCE(b.show_id, a.show_id) AS TEXT), 'row:' || CAST(b.id AS TEXT))
      ORDER BY MAX(b.saved_at) DESC
      ''',
      readsFrom: {
        savedShows,
        showAliases,
        mediaShows,
        mediaItems,
        indexedFolders,
      },
    ).watch().map((rows) => rows.map((row) => row.data).toList());
  }

  // callback for sync service
  void Function({
    required String groupTitle,
    int? season,
    int? episode,
    String? rawName,
    required bool isWatched,
  })?
  onWatchStatusChanged;

  Future<void> savePlaybackProgress({
    required String groupTitle,
    int? mediaItemId,
    int? season,
    int? episode,
    String? episodeTitle,
    required String streamUrl,
    required int positionMs,
    required int durationMs,
    bool? isCompleted,
  }) async {
    final completed =
        isCompleted ??
        (durationMs > 0 && positionMs >= (durationMs * 0.9).toInt());

    final showId = await getShowIdForGroupTitle(groupTitle);
    final aliases = showId != null
        ? await getGroupTitlesForShow(showId)
        : [groupTitle];

    final query = select(watchHistory)
      ..where((w) {
        final showMatch = showId != null
            ? (w.showId.equals(showId) | w.groupTitle.isIn(aliases))
            : w.groupTitle.equals(groupTitle);
        if (season != null && episode != null) {
          return showMatch &
              w.season.equals(season) &
              w.episode.equals(episode);
        } else {
          return showMatch & w.streamUrl.equals(streamUrl);
        }
      })
      ..limit(1);

    final existing = await query.getSingleOrNull();
    final wasCompleted = existing?.isCompleted ?? false;
    final isNewlyCompleted = completed && !wasCompleted;

    if (existing != null) {
      await (update(
        watchHistory,
      )..where((w) => w.id.equals(existing.id))).write(
        WatchHistoryCompanion(
          showId: Value(existing.showId ?? showId),
          mediaItemId: Value(mediaItemId ?? existing.mediaItemId),
          episodeTitle: Value(episodeTitle ?? existing.episodeTitle),
          streamUrl: Value(streamUrl),
          positionMs: Value(positionMs),
          durationMs: Value(durationMs),
          isCompleted: Value(completed || existing.isCompleted),
          lastWatchedAt: Value(DateTime.now()),
        ),
      );
    } else {
      await into(watchHistory).insert(
        WatchHistoryCompanion.insert(
          groupTitle: groupTitle,
          showId: Value(showId),
          mediaItemId: Value(mediaItemId),
          season: Value(season),
          episode: Value(episode),
          episodeTitle: Value(episodeTitle),
          streamUrl: streamUrl,
          positionMs: Value(positionMs),
          durationMs: Value(durationMs),
          isCompleted: Value(completed),
          lastWatchedAt: Value(DateTime.now()),
        ),
      );
    }

    if (isNewlyCompleted) {
      String? rawName;
      if (mediaItemId != null) {
        final item = await (select(
          mediaItems,
        )..where((i) => i.id.equals(mediaItemId))).getSingleOrNull();
        rawName = item?.rawName;
      }
      onWatchStatusChanged?.call(
        groupTitle: groupTitle,
        season: season,
        episode: episode,
        rawName: rawName,
        isWatched: true,
      );
    }
  }

  Future<void> markEpisodeWatched({
    required String groupTitle,
    int? season,
    int? episode,
    String? streamUrl,
    String? rawName,
    required bool isWatched,
  }) async {
    final showId = await getShowIdForGroupTitle(groupTitle);
    final aliases = showId != null
        ? await getGroupTitlesForShow(showId)
        : [groupTitle];

    final query = select(watchHistory)
      ..where((w) {
        final showMatch = showId != null
            ? (w.showId.equals(showId) | w.groupTitle.isIn(aliases))
            : w.groupTitle.equals(groupTitle);
        if (season != null && episode != null) {
          return showMatch &
              w.season.equals(season) &
              w.episode.equals(episode);
        } else if (streamUrl != null) {
          return showMatch & w.streamUrl.equals(streamUrl);
        } else {
          return showMatch;
        }
      })
      ..limit(1);

    final existing = await query.getSingleOrNull();
    if (existing != null) {
      await (update(
        watchHistory,
      )..where((w) => w.id.equals(existing.id))).write(
        WatchHistoryCompanion(
          showId: Value(existing.showId ?? showId),
          isCompleted: Value(isWatched),
          positionMs: Value(isWatched ? existing.durationMs : 0),
          lastWatchedAt: Value(DateTime.now()),
        ),
      );
    } else {
      await into(watchHistory).insert(
        WatchHistoryCompanion.insert(
          groupTitle: groupTitle,
          showId: Value(showId),
          season: Value(season),
          episode: Value(episode),
          streamUrl: streamUrl ?? '',
          positionMs: const Value(0),
          durationMs: const Value(0),
          isCompleted: Value(isWatched),
          lastWatchedAt: Value(DateTime.now()),
        ),
      );
    }

    String? resolvedRawName = rawName;
    if (resolvedRawName == null && streamUrl != null && streamUrl.isNotEmpty) {
      final item = await (select(
        mediaItems,
      )..where((i) => i.directUrl.equals(streamUrl))).getSingleOrNull();
      resolvedRawName = item?.rawName;
    }

    onWatchStatusChanged?.call(
      groupTitle: groupTitle,
      season: season,
      episode: episode,
      rawName: resolvedRawName,
      isWatched: isWatched,
    );
  }

  Future<void> markEpisodesUpToWatched({
    required String groupTitle,
    required int? season,
    required int episodeNumber,
    required bool isWatched,
  }) async {
    final showId = await getShowIdForGroupTitle(groupTitle);
    final aliases = showId != null
        ? await getGroupTitlesForShow(showId)
        : [groupTitle];

    final items =
        await (select(mediaItems)..where(
              (m) =>
                  m.groupTitle.isIn(aliases) &
                  (season != null
                      ? m.season.equals(season)
                      : m.season.isNull()) &
                  m.episode.isNotNull() &
                  m.episode.isSmallerOrEqualValue(episodeNumber),
            ))
            .get();

    if (items.isEmpty) return;

    final distinctItems = <MediaItem>[];
    final seenEpisodes = <int>{};
    for (final item in items) {
      final ep = item.episode;
      if (ep != null && seenEpisodes.add(ep)) {
        distinctItems.add(item);
      }
    }

    final existingRows =
        await (select(watchHistory)..where((w) {
              final showMatch = showId != null
                  ? (w.showId.equals(showId) | w.groupTitle.isIn(aliases))
                  : w.groupTitle.isIn(aliases);
              return showMatch &
                  (season != null
                      ? w.season.equals(season)
                      : w.season.isNull()) &
                  w.episode.isIn(seenEpisodes);
            }))
            .get();

    final existingByEpisode = <int, WatchHistoryData>{
      for (final row in existingRows)
        if (row.episode != null) row.episode!: row,
    };

    final now = DateTime.now();
    await batch((b) {
      for (final item in distinctItems) {
        final ep = item.episode!;
        final existing = existingByEpisode[ep];
        if (existing != null) {
          b.update(
            watchHistory,
            WatchHistoryCompanion(
              showId: Value(existing.showId ?? showId),
              isCompleted: Value(isWatched),
              positionMs: Value(isWatched ? existing.durationMs : 0),
              lastWatchedAt: Value(now),
            ),
            where: (w) => w.id.equals(existing.id),
          );
        } else {
          b.insert(
            watchHistory,
            WatchHistoryCompanion.insert(
              groupTitle: item.groupTitle,
              showId: Value(showId),
              season: Value(season),
              episode: Value(ep),
              streamUrl: item.directUrl,
              positionMs: const Value(0),
              durationMs: const Value(0),
              isCompleted: Value(isWatched),
              lastWatchedAt: Value(now),
            ),
          );
        }
      }
    });

    for (final item in distinctItems) {
      onWatchStatusChanged?.call(
        groupTitle: item.groupTitle,
        season: season,
        episode: item.episode,
        rawName: item.rawName,
        isWatched: isWatched,
      );
    }
  }

  Future<WatchHistoryData?> getPlaybackProgress(
    String groupTitle, {
    int? season,
    int? episode,
    String? streamUrl,
  }) async {
    final showId = await getShowIdForGroupTitle(groupTitle);
    final aliases = showId != null
        ? await getGroupTitlesForShow(showId)
        : [groupTitle];

    final query = select(watchHistory)
      ..where((w) {
        final showMatch = showId != null
            ? (w.showId.equals(showId) | w.groupTitle.isIn(aliases))
            : w.groupTitle.equals(groupTitle);
        if (episode != null) {
          if (season != null) {
            return showMatch &
                w.season.equals(season) &
                w.episode.equals(episode);
          } else {
            return showMatch & w.episode.equals(episode);
          }
        } else if (streamUrl != null) {
          return showMatch &
              (w.streamUrl.equals(streamUrl) |
                  w.season.isNull() & w.episode.isNull());
        } else {
          return showMatch;
        }
      })
      ..orderBy([(w) => OrderingTerm.desc(w.lastWatchedAt)])
      ..limit(1);

    final results = await query.get();
    return results.firstOrNull;
  }

  Stream<List<WatchHistoryData>> watchPlaybackProgressForShow(
    String groupTitle,
  ) {
    return customSelect(
      '''
      SELECT w.* FROM watch_history w
      WHERE w.group_title IN ($_kGroupTitlesSubquery)
         OR (w.show_id IS NOT NULL AND w.show_id = (
           SELECT show_id FROM show_aliases WHERE group_title = ?1
         ))
      ''',
      variables: [Variable.withString(groupTitle)],
      readsFrom: {watchHistory, showAliases},
    ).watch().map(
      (rows) => rows.map((row) => watchHistory.map(row.data)).toList(),
    );
  }

  Stream<List<Map<String, dynamic>>> watchContinueWatching() {
    return customSelect(
      '''
      WITH ranked AS (
        SELECT
          w.id as watch_id,
          w.group_title,
          COALESCE(w.show_id, a.show_id) as canonical_show_id,
          w.season,
          w.episode,
          w.episode_title,
          w.stream_url,
          w.position_ms,
          w.duration_ms,
          w.is_completed,
          w.last_watched_at,
          ROW_NUMBER() OVER (
            PARTITION BY COALESCE('show:' || CAST(COALESCE(w.show_id, a.show_id) AS TEXT), 'title:' || w.group_title)
            ORDER BY w.last_watched_at DESC, w.id DESC
          ) as rn
        FROM watch_history w
        LEFT JOIN show_aliases a ON w.group_title = a.group_title
        WHERE EXISTS (
          SELECT 1 FROM media_items m
          WHERE m.group_title = w.group_title
             OR (COALESCE(w.show_id, a.show_id) IS NOT NULL AND m.group_title IN (
               SELECT sa.group_title FROM show_aliases sa WHERE sa.show_id = COALESCE(w.show_id, a.show_id)
             ))
        )
      )
      SELECT
        r.watch_id,
        COALESCE(s.group_title, r.group_title) as group_title,
        r.season,
        r.episode,
        r.episode_title,
        r.stream_url,
        r.position_ms,
        r.duration_ms,
        r.is_completed,
        r.last_watched_at,
        s.resolved_title,
        s.title_en,
        s.poster_path,
        s.fanart_path,
        s.media_type,
        s.year,
        (SELECT COUNT(m.id) FROM media_items m
         WHERE m.group_title = r.group_title
            OR (r.canonical_show_id IS NOT NULL AND m.group_title IN (
              SELECT sa.group_title FROM show_aliases sa WHERE sa.show_id = r.canonical_show_id
            ))) as item_count
      FROM ranked r
      LEFT JOIN media_shows s ON r.canonical_show_id = s.id
      WHERE r.rn = 1
      ORDER BY r.last_watched_at DESC
      LIMIT 20
      ''',
      readsFrom: {watchHistory, showAliases, mediaShows, mediaItems},
    ).watch().map((rows) => rows.map((row) => row.data).toList());
  }

  static QueryExecutor _openConnection() {
    return LazyDatabase(() async {
      final dbDir = await getApplicationSupportDirectory();
      final file = File(p.join(dbDir.path, 'argus_db.sqlite'));
      final cachebase = (await getTemporaryDirectory()).path;
      sqlite3.tempDirectory = cachebase;

      return NativeDatabase.createInBackground(
        file,
        readPool: 2,
        setup: (rawDb) {
          rawDb.execute('PRAGMA journal_mode = WAL;');
          rawDb.execute('PRAGMA synchronous = NORMAL;');
          rawDb.execute('PRAGMA temp_store = MEMORY;');
          rawDb.execute('PRAGMA cache_size = -8000;');
          rawDb.execute('PRAGMA busy_timeout = 5000;');
        },
      );
    });
  }
}
