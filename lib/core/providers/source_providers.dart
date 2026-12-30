import 'dart:async';
import 'dart:convert';
import 'package:argus/core/constants.dart';
import 'package:argus/core/providers/database_providers.dart';
import 'package:argus/core/providers/settings_provider.dart';
import 'package:argus/core/utils/url_utils.dart';
import 'package:argus/data/database/app_database.dart';
import 'package:argus/data/scrapers/directory_scraper.dart';
import 'package:argus/data/scrapers/scrape_result.dart';
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

final sourcesProvider = StreamProvider<List<Source>>((ref) {
  final db = ref.watch(databaseProvider);
  return db.watchAllSources();
});

class ScrapedSourcesNotifier extends Notifier<Set<int>> {
  @override
  Set<int> build() {
    final prefs = ref.read(sharedPreferencesProvider);
    final keys = prefs.getKeys();
    final scrapedIds = <int>{};
    for (final key in keys) {
      if (key.startsWith('scraped_')) {
        final idStr = key.substring(8);
        final id = int.tryParse(idStr);
        if (id != null && prefs.getBool(key) == true) {
          scrapedIds.add(id);
        }
      }
    }
    return scrapedIds;
  }

  Future<void> markScraped(int sourceId) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setBool('scraped_$sourceId', true);
    state = {...state, sourceId};
  }

  Future<void> clearScraped(int sourceId) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.remove('scraped_$sourceId');
    state = {...state}..remove(sourceId);
  }
}

final scrapedSourcesProvider =
    NotifierProvider<ScrapedSourcesNotifier, Set<int>>(
      ScrapedSourcesNotifier.new,
    );

class PingingSourcesNotifier extends Notifier<Set<int>> {
  @override
  Set<int> build() => {};

  void add(int id) => state = {...state, id};
  void remove(int id) => state = {...state}..remove(id);
}

final pingingSourcesProvider =
    NotifierProvider<PingingSourcesNotifier, Set<int>>(
      PingingSourcesNotifier.new,
    );

class NewlyAddedSourcesNotifier extends Notifier<Set<int>> {
  @override
  Set<int> build() => {};

  void add(int id) => state = {...state, id};
  void remove(int id) => state = {...state}..remove(id);
}

final newlyAddedSourcesProvider =
    NotifierProvider<NewlyAddedSourcesNotifier, Set<int>>(
      NewlyAddedSourcesNotifier.new,
    );

class SourceScrapeState {
  final bool isScraping;
  final ScrapeProgress? progress;

  const SourceScrapeState({this.isScraping = false, this.progress});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SourceScrapeState &&
          runtimeType == other.runtimeType &&
          isScraping == other.isScraping &&
          progress == other.progress;

  @override
  int get hashCode => Object.hash(isScraping, progress);
}

class SourceScrapesNotifier extends Notifier<Map<int, SourceScrapeState>> {
  final Map<int, StreamSubscription<ScrapeProgress>> _subscriptions = {};
  final Map<int, Completer<ScrapeProgress?>> _completers = {};

  @override
  Map<int, SourceScrapeState> build() {
    ref.onDispose(() {
      for (final sub in _subscriptions.values) {
        sub.cancel();
      }
      _subscriptions.clear();
      _completers.clear();
    });
    return const {};
  }

  Future<ScrapeProgress?> startScrape(Source source) async {
    final current = state[source.id];
    if (current != null && current.isScraping) return null;

    _subscriptions[source.id]?.cancel();

    state = {
      ...state,
      source.id: const SourceScrapeState(
        isScraping: true,
        progress: ScrapeProgress(message: 'Starting scrape...'),
      ),
    };

    final completer = Completer<ScrapeProgress?>();
    _completers[source.id] = completer;
    final actions = ref.read(sourceActionsProvider);

    _subscriptions[source.id] = actions
        .scrapeSourceWithProgress(source, maxDepth: source.maxDepth)
        .listen(
          (progress) {
            state = {
              ...state,
              source.id: SourceScrapeState(
                isScraping: !progress.isDone,
                progress: progress,
              ),
            };
            if (progress.isDone) {
              ref.invalidate(mediaItemCountProvider);
              ref.invalidate(mediaItemsBySourceProvider(source.id));
              ref.invalidate(mediaItemsCountBySourceProvider(source.id));
              ref.invalidate(indexedFoldersCountBySourceProvider(source.id));
              if (!completer.isCompleted) completer.complete(progress);
            }
          },
          onError: (error) {
            _subscriptions.remove(source.id);
            _completers.remove(source.id);
            final errProgress = ScrapeProgress(
              message: 'Error: $error',
              isDone: true,
              error: error.toString(),
            );
            state = {
              ...state,
              source.id: SourceScrapeState(
                isScraping: false,
                progress: errProgress,
              ),
            };
            if (!completer.isCompleted) completer.complete(errProgress);
          },
          onDone: () {
            _subscriptions.remove(source.id);
            _completers.remove(source.id);
            if (!completer.isCompleted) {
              completer.complete(state[source.id]?.progress);
            }
          },
          cancelOnError: true,
        );

    return completer.future;
  }

  void abort(int sourceId) {
    if (ref.read(isRefreshingAllProvider)) {
      ref.read(isRefreshingAllProvider.notifier).cancel();
    }
    _subscriptions[sourceId]?.cancel();
    _subscriptions.remove(sourceId);
    state = {
      ...state,
      sourceId: const SourceScrapeState(
        isScraping: false,
        progress: ScrapeProgress(message: 'Scrape aborted.', isDone: true),
      ),
    };
    final completer = _completers.remove(sourceId);
    if (completer != null && !completer.isCompleted) {
      completer.complete(state[sourceId]?.progress);
    }
  }

  void clearProgress(int sourceId) {
    _subscriptions.remove(sourceId)?.cancel();
    _completers.remove(sourceId);
    state = {...state}..remove(sourceId);
  }
}

final sourceScrapesProvider =
    NotifierProvider<SourceScrapesNotifier, Map<int, SourceScrapeState>>(
      SourceScrapesNotifier.new,
    );

class RefreshAllResult {
  final bool wasCancelled;
  final int totalAdded;
  final int totalDeleted;
  final int errorCount;

  const RefreshAllResult({
    this.wasCancelled = false,
    this.totalAdded = 0,
    this.totalDeleted = 0,
    this.errorCount = 0,
  });
}

class RefreshAllNotifier extends Notifier<bool> {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;

  @override
  bool build() => false;

  void cancel() {
    _cancelled = true;
  }

  Future<RefreshAllResult> refreshAll(List<Source> sources) async {
    if (state || sources.isEmpty) return const RefreshAllResult();
    state = true;
    _cancelled = false;

    int totalAdded = 0;
    int totalDeleted = 0;
    int errorCount = 0;

    for (final source in sources) {
      if (_cancelled) break;
      final result = await ref
          .read(sourceScrapesProvider.notifier)
          .startScrape(source);
      if (result != null) {
        totalAdded += result.addedCount ?? 0;
        totalDeleted += result.deletedCount ?? 0;
        if (result.error != null) errorCount++;
      }
    }

    state = false;
    ref.invalidate(mediaItemCountProvider);

    return RefreshAllResult(
      wasCancelled: _cancelled,
      totalAdded: totalAdded,
      totalDeleted: totalDeleted,
      errorCount: errorCount,
    );
  }
}

final isRefreshingAllProvider = NotifierProvider<RefreshAllNotifier, bool>(
  RefreshAllNotifier.new,
);

final hasIndexedContentProvider = StreamProvider<bool>((ref) {
  final db = ref.watch(databaseProvider);
  return db.watchHasIndexedContent();
});

final mediaItemCountProvider = FutureProvider<int>((ref) {
  final db = ref.watch(databaseProvider);
  return db.getMediaItemCount();
});

final mediaItemsBySourceProvider = FutureProvider.family<List<MediaItem>, int>((
  ref,
  sourceId,
) {
  final db = ref.watch(databaseProvider);
  return db.getMediaItemsBySource(sourceId);
});

final indexedFoldersCountBySourceProvider = FutureProvider.family<int, int>((
  ref,
  sourceId,
) {
  final db = ref.watch(databaseProvider);
  return db.getIndexedFolderCountBySource(sourceId);
});

final mediaItemsCountBySourceProvider = FutureProvider.family<int, int>((
  ref,
  sourceId,
) {
  final db = ref.watch(databaseProvider);
  return db.getMediaItemCountBySource(sourceId);
});

final sourceActionsProvider = Provider<SourceActions>((ref) {
  return SourceActions(ref.watch(databaseProvider), ref);
});

// converts a ScrapeResult to a MediaItemsCompanion for database insertion
MediaItemsCompanion _toCompanion(ScrapeResult r, int sourceId) {
  return MediaItemsCompanion(
    sourceId: Value(sourceId),
    rawName: Value(r.rawName),
    cleanTitle: Value(r.cleanTitle),
    groupTitle: Value(r.groupTitle),
    directUrl: Value(r.directUrl),
    type: Value(r.type),
    season: Value(r.season),
    episode: Value(r.episode),
    fileExtension: Value(r.fileExtension),
    fileSize: Value(r.fileSize),
  );
}

Future<void> _syncScrapedFileSizes(
  AppDatabase db,
  Map<String, MediaItem> existingMap,
  List<ScrapeResult> results,
) async {
  final updates = <int, int>{};
  for (final r in results) {
    if (r.fileSize == null) continue;
    final existing = existingMap[r.directUrl];
    if (existing != null && existing.fileSize != r.fileSize) {
      updates[existing.id] = r.fileSize!;
    }
  }
  if (updates.isEmpty) return;
  if (updates.length <= kInsertBatchSize) {
    await db.updateMediaItemFileSizes(updates);
    return;
  }
  final entries = updates.entries.toList();
  for (var i = 0; i < entries.length; i += kInsertBatchSize) {
    final end = (i + kInsertBatchSize).clamp(0, entries.length);
    await db.updateMediaItemFileSizes(Map.fromEntries(entries.sublist(i, end)));
  }
}

Future<({int addedCount, int deletedCount})> _persistScrapedResults({
  required AppDatabase db,
  required int sourceId,
  required List<MediaItem> existingItems,
  required List<ScrapeResult> results,
  required bool deleteMissing,
  Set<String> succeededUrls = const {},
  Set<String> failedUrls = const {},
}) async {
  final existingMap = {for (final m in existingItems) m.directUrl: m};
  var deletedCount = 0;

  if (deleteMissing && succeededUrls.isNotEmpty) {
    final newUrls = {for (final r in results) r.directUrl};
    final succeededUris = [for (final u in succeededUrls) ?Uri.tryParse(u)];
    final failedUris = [for (final u in failedUrls) ?Uri.tryParse(u)];
    final idsToDelete = [
      for (final m in existingItems)
        if (!newUrls.contains(m.directUrl) &&
            canDeleteMissingUrl(
              m.directUrl,
              succeededUris: succeededUris,
              failedUris: failedUris,
            ))
          m.id,
    ];
    if (idsToDelete.isNotEmpty) {
      await db.deleteMediaItemsByIds(idsToDelete);
      deletedCount = idsToDelete.length;
    }
  }

  final companions = [
    for (final r in results)
      if (!existingMap.containsKey(r.directUrl)) _toCompanion(r, sourceId),
  ];
  for (var i = 0; i < companions.length; i += kInsertBatchSize) {
    final end = (i + kInsertBatchSize).clamp(0, companions.length);
    await db.insertMediaItemsBatch(companions.sublist(i, end));
  }

  await _syncScrapedFileSizes(db, existingMap, results);

  final yearStubs = <String, int>{};
  for (final r in results) {
    if (r.year != null) {
      yearStubs.putIfAbsent(r.groupTitle, () => r.year!);
    }
  }
  for (final entry in yearStubs.entries) {
    await db.insertShowStub(entry.key, entry.value);
  }

  return (addedCount: companions.length, deletedCount: deletedCount);
}

// source actions
class SourceActions {
  final AppDatabase db;
  final Ref ref;
  final http.Client? httpClient;
  SourceActions(this.db, this.ref, {this.httpClient});

  Future<String?> addSource(
    String name,
    String url,
    int maxDepth,
    bool autoScrape,
    int? requestDelayMs,
  ) async {
    if (!url.endsWith('/')) url = '$url/';
    if (!url.startsWith('http')) url = 'http://$url';

    final existing = await db.getSourceByUrl(url);
    if (existing != null) return 'Source already exists';

    final id = await db.insertSource(
      SourcesCompanion(
        name: Value(name),
        baseUrl: Value(url),
        isOnline: const Value(false),
        maxDepth: Value(maxDepth),
        autoScrape: Value(autoScrape),
        requestDelayMs: Value(requestDelayMs),
      ),
    );

    ref.read(newlyAddedSourcesProvider.notifier).add(id);
    ref.read(pingingSourcesProvider.notifier).add(id);

    unawaited(() async {
      try {
        final response = await http.get(Uri.parse(url)).timeout(kPingTimeout);
        final online = response.statusCode == 200;
        await db.setSourceOnline(id, online);
      } catch (_) {
        await db.setSourceOnline(id, false);
      } finally {
        ref.read(pingingSourcesProvider.notifier).remove(id);
        ref.invalidate(sourcesProvider);
      }
    }());

    return null;
  }

  Future<String?> updateSource(
    int id,
    String name,
    String url,
    int maxDepth,
    bool autoScrape,
    int? requestDelayMs,
  ) async {
    if (!url.endsWith('/')) url = '$url/';
    if (!url.startsWith('http')) url = 'http://$url';

    final current = await db.getSource(id);
    final urlChanged = current.baseUrl != url;
    final depthChanged = current.maxDepth != maxDepth;
    final dataCleared = urlChanged || depthChanged;

    if (urlChanged) {
      final existing = await db.getSourceByUrl(url);
      if (existing != null) {
        return 'Another source with this URL already exists';
      }
    }

    bool online = current.isOnline;
    if (urlChanged) {
      try {
        final response = await http.get(Uri.parse(url)).timeout(kPingTimeout);
        online = response.statusCode == 200;
      } catch (_) {
        online = false;
      }
    }

    if (dataCleared) {
      await clearSourceData(id);
    }

    await db.updateSource(
      Source(
        id: id,
        name: name,
        baseUrl: url,
        isOnline: online,
        lastScraped: dataCleared ? null : current.lastScraped,
        createdAt: current.createdAt,
        maxDepth: maxDepth,
        autoScrape: autoScrape,
        requestDelayMs: requestDelayMs,
      ),
    );

    return null;
  }

  Future<bool> pingSource(Source source) async {
    ref.read(pingingSourcesProvider.notifier).add(source.id);
    try {
      final response = await http
          .get(Uri.parse(source.baseUrl))
          .timeout(kPingTimeout);
      final online = response.statusCode == 200;
      await db.setSourceOnline(source.id, online);
      return online;
    } catch (_) {
      await db.setSourceOnline(source.id, false);
      return false;
    } finally {
      ref.read(pingingSourcesProvider.notifier).remove(source.id);
      ref.invalidate(sourcesProvider);
    }
  }

  Stream<ScrapeProgress> scrapeSourceWithProgress(
    Source source, {
    bool fullScrape = false,
    int maxDepth = 1,
  }) async* {
    final isRecursive = fullScrape || source.maxDepth == kFullScrapeDepth;
    // shallow mode: index top level folders only
    if (!isRecursive) {
      final controller = StreamController<ScrapeProgress>();
      bool isCancelled = false;
      controller.onCancel = () {
        isCancelled = true;
      };

      controller.add(
        const ScrapeProgress(
          message: 'Indexing folders...',
          urlsQueued: 1,
          isShallow: true,
        ),
      );

      final delay = source.requestDelayMs != null
          ? Duration(milliseconds: source.requestDelayMs!)
          : ref.read(settingsProvider).scrapeDelay;

      DirectoryScraper.shallowIndex(
            source.baseUrl,
            maxDepth: maxDepth,
            requestDelay: delay,
            client: httpClient,
            isCancelled: () => isCancelled,
            onProgress: (pages, folders) {
              if (isCancelled) return;
              controller.add(
                ScrapeProgress(
                  message: 'Indexing folders...',
                  urlsVisited: pages,
                  urlsQueued: 1,
                  filesFound: folders,
                  isShallow: true,
                ),
              );
            },
          )
          .then((result) async {
            if (isCancelled) return;
            if (result.isShowLevel) {
              controller.add(
                const ScrapeProgress(
                  message: 'Show level source detected, full scraping...',
                  isShallow: true,
                ),
              );
              controller.close();
              return;
            }

            if (result.succeededUrls.isEmpty && result.hasErrors) {
              await db.setSourceOnline(source.id, false);
              if (isCancelled) return;
              final err = result.lastError ?? 'Failed to reach server';
              controller.add(
                ScrapeProgress(
                  message: 'Refresh failed ($err). Existing index kept.',
                  isShallow: true,
                  isDone: true,
                  error: err,
                  failedUrls: result.failedUrls,
                ),
              );
              controller.close();
              return;
            }

            final folders = result.folders;
            final existingFolders = await db.getIndexedFoldersBySource(
              source.id,
            );
            if (isCancelled) return;
            final existingMap = {
              for (final f in existingFolders) f.folderUrl: f,
            };
            final newUrls = folders.map((f) => f.folderUrl).toSet();
            final succeededUris = [
              for (final u in result.succeededUrls) ?Uri.tryParse(u),
            ];
            final failedUris = [
              for (final u in result.failedUrls) ?Uri.tryParse(u),
            ];

            final foldersToDelete = existingFolders
                .where(
                  (f) =>
                      !newUrls.contains(f.folderUrl) &&
                      canDeleteMissingUrl(
                        f.folderUrl,
                        succeededUris: succeededUris,
                        failedUris: failedUris,
                      ),
                )
                .toList();
            final foldersToInsert = folders
                .where((f) => !existingMap.containsKey(f.folderUrl))
                .toList();

            if (isCancelled) return;
            if (foldersToDelete.isNotEmpty) {
              final idsToDelete = foldersToDelete.map((f) => f.id).toList();
              await db.deleteIndexedFoldersByIds(idsToDelete);

              // delete media items from deleted folders to keep DB clean
              for (final f in foldersToDelete) {
                if (isCancelled) return;
                await db.deleteMediaItemsByFolderUrl(source.id, f.folderUrl);
              }
            }

            if (isCancelled) return;
            final isFirstScrape = existingFolders.isEmpty;

            if (foldersToInsert.isNotEmpty) {
              await db.insertIndexedFoldersBatch(
                foldersToInsert
                    .map(
                      (f) => IndexedFoldersCompanion(
                        sourceId: Value(source.id),
                        folderName: Value(f.rawName),
                        cleanTitle: Value(f.cleanTitle),
                        folderUrl: Value(f.folderUrl),
                        year: Value(f.year),
                      ),
                    )
                    .toList(),
              );
            }

            if (isCancelled) return;
            await db.setSourceLastScraped(source.id, DateTime.now());
            await db.setSourceOnline(source.id, true);
            await ref
                .read(scrapedSourcesProvider.notifier)
                .markScraped(source.id);

            if (isCancelled) return;
            final partialError = result.hasErrors
                ? '${result.failedUrls.length} page(s) failed'
                : null;
            final message = result.hasErrors
                ? 'Done with ${result.failedUrls.length} failed page(s): added ${foldersToInsert.length}, deleted ${foldersToDelete.length}.'
                : (isFirstScrape
                      ? 'Added ${foldersToInsert.length} folders.'
                      : (foldersToInsert.isNotEmpty ||
                                foldersToDelete.isNotEmpty
                            ? 'Added ${foldersToInsert.length} new, deleted ${foldersToDelete.length} obsolete folders.'
                            : 'Already up to date.'));
            controller.add(
              ScrapeProgress(
                message: message,
                filesFound: folders.length,
                addedCount: foldersToInsert.length,
                deletedCount: foldersToDelete.length,
                isShallow: true,
                isDone: true,
                error: partialError,
                succeededUrls: result.succeededUrls,
                failedUrls: result.failedUrls,
              ),
            );
            controller.close();
          })
          .catchError((err) {
            if (isCancelled) return;
            controller.addError(err);
            controller.close();
          });

      await for (final progress in controller.stream) {
        if (progress.message ==
            'Show level source detected, full scraping...') {
          break;
        }
        yield progress;
        if (progress.isDone) {
          return;
        }
      }
    }

    final delay = source.requestDelayMs != null
        ? Duration(milliseconds: source.requestDelayMs!)
        : ref.read(settingsProvider).scrapeDelay;
    List<ScrapeResult> collectedResults = [];
    Set<String> succeededUrls = {};
    Set<String> failedUrls = {};
    String? scrapeError;

    await for (final progress in DirectoryScraper.scrapeWithProgress(
      source.baseUrl,
      requestDelay: delay,
      client: httpClient,
    )) {
      if (progress.isDone) {
        collectedResults = progress.results;
        succeededUrls = progress.succeededUrls;
        failedUrls = progress.failedUrls;
        scrapeError = progress.error;
        break;
      }
      yield progress;
    }

    if (succeededUrls.isEmpty && failedUrls.isNotEmpty) {
      await db.setSourceOnline(source.id, false);
      final err = scrapeError ?? 'Failed to reach server';
      yield ScrapeProgress(
        message: 'Refresh failed ($err). Existing index kept.',
        isDone: true,
        filesFound: 0,
        error: err,
        failedUrls: failedUrls,
      );
      return;
    }

    final existingItems = await db.getMediaItemsBySource(source.id);
    if (collectedResults.isEmpty &&
        existingItems.isEmpty &&
        failedUrls.isEmpty) {
      yield const ScrapeProgress(
        message: 'No media files found.',
        isDone: true,
        filesFound: 0,
      );
      return;
    }

    yield ScrapeProgress(
      message: 'Saving ${collectedResults.length} items to database...',
      filesFound: collectedResults.length,
    );

    final counts = await _persistScrapedResults(
      db: db,
      sourceId: source.id,
      existingItems: existingItems,
      results: collectedResults,
      deleteMissing: true,
      succeededUrls: succeededUrls,
      failedUrls: failedUrls,
    );

    final isFirstScrape = existingItems.isEmpty;

    await db.setSourceLastScraped(source.id, DateTime.now());
    await db.setSourceOnline(source.id, true);
    await ref.read(scrapedSourcesProvider.notifier).markScraped(source.id);

    final partialError = failedUrls.isNotEmpty
        ? '${failedUrls.length} page(s) failed'
        : null;
    final message = failedUrls.isNotEmpty
        ? 'Done with ${failedUrls.length} failed page(s): added ${counts.addedCount}, deleted ${counts.deletedCount}.'
        : (isFirstScrape
              ? 'Done! Saved ${counts.addedCount} items.'
              : (counts.addedCount > 0 || counts.deletedCount > 0
                    ? 'Done! Added ${counts.addedCount} new, deleted ${counts.deletedCount} obsolete files.'
                    : 'Already up to date.'));

    yield ScrapeProgress(
      message: message,
      filesFound: collectedResults.length,
      addedCount: counts.addedCount,
      deletedCount: counts.deletedCount,
      isDone: true,
      error: partialError,
      succeededUrls: succeededUrls,
      failedUrls: failedUrls,
    );
  }

  // full scrapes a single indexed folder and inserts its media items
  Future<void> deepScrapeFolder(
    IndexedFolder folder, {
    Duration requestDelay = Duration.zero,
  }) async {
    final results = <ScrapeResult>[];
    Set<String> succeededUrls = {};
    Set<String> failedUrls = {};
    await for (final p in DirectoryScraper.scrapeWithProgress(
      folder.folderUrl,
      requestDelay: requestDelay,
      groupTitle: folder.cleanTitle,
      client: httpClient,
    )) {
      if (p.isDone) {
        results.addAll(p.results);
        succeededUrls = p.succeededUrls;
        failedUrls = p.failedUrls;
        break;
      }
    }
    if (succeededUrls.isEmpty && failedUrls.isNotEmpty) {
      await db.markFolderScraped(folder.id, failedUrls: failedUrls.toList());
      return;
    }

    if (results.isNotEmpty) {
      // prevents items missing a year tag from being orphaned under a different title
      final canonicalResult = results.firstWhere(
        (r) => r.year != null,
        orElse: () => results.first,
      );
      for (var i = 0; i < results.length; i++) {
        results[i] = results[i].copyWith(
          groupTitle: canonicalResult.groupTitle,
          year: canonicalResult.year,
        );
      }
    }

    final existingItems = await db.getMediaItemsByFolderUrl(
      folder.sourceId,
      folder.folderUrl,
    );
    await _persistScrapedResults(
      db: db,
      sourceId: folder.sourceId,
      existingItems: existingItems,
      results: results,
      deleteMissing: true,
      succeededUrls: succeededUrls,
      failedUrls: failedUrls,
    );
    final String? cleanTitle = results.isNotEmpty
        ? results.first.groupTitle
        : null;
    await db.markFolderScraped(
      folder.id,
      cleanTitle: cleanTitle,
      failedUrls: failedUrls.toList(),
    );
  }

  // retries only the URLs that failed during a previous scrape
  Future<void> retryScrapeErrors(
    IndexedFolder folder, {
    Duration requestDelay = Duration.zero,
  }) async {
    if (folder.scrapeErrors == null) return;
    final List<dynamic> errorUrls;
    try {
      errorUrls = jsonDecode(folder.scrapeErrors!) as List<dynamic>;
    } catch (_) {
      return;
    }
    if (errorUrls.isEmpty) return;

    final allResults = <ScrapeResult>[];
    final succeededUrls = <String>{};
    final remainingErrors = <String>{};

    for (final errorUrl in errorUrls) {
      final url = errorUrl as String;
      await for (final p in DirectoryScraper.scrapeWithProgress(
        url,
        requestDelay: requestDelay,
        groupTitle: folder.cleanTitle,
        client: httpClient,
      )) {
        if (p.isDone) {
          allResults.addAll(p.results);
          succeededUrls.addAll(p.succeededUrls);
          remainingErrors.addAll(p.failedUrls);
          break;
        }
      }
    }

    if (succeededUrls.isNotEmpty) {
      if (allResults.isNotEmpty) {
        // normalize group title to match existing items
        final canonicalResult = allResults.firstWhere(
          (r) => r.year != null,
          orElse: () => allResults.first,
        );
        for (var i = 0; i < allResults.length; i++) {
          allResults[i] = allResults[i].copyWith(
            groupTitle: canonicalResult.groupTitle,
            year: canonicalResult.year,
          );
        }
      }

      // delete only stale files inside retried pages that actually loaded
      final existingItems = await db.getMediaItemsByFolderUrl(
        folder.sourceId,
        folder.folderUrl,
      );
      await _persistScrapedResults(
        db: db,
        sourceId: folder.sourceId,
        existingItems: existingItems,
        results: allResults,
        deleteMissing: true,
        succeededUrls: succeededUrls,
        failedUrls: remainingErrors,
      );
    }

    // update scrape errors, clear if all succeeded, or update with remaining
    await db.markFolderScraped(folder.id, failedUrls: remainingErrors.toList());
  }

  Future<void> deleteSource(int id) async {
    await clearSourceData(id);
    await db.deleteSource(id);
  }

  Future<void> clearSourceData(int id) async {
    await db.deleteMediaItemsBySource(id);
    await db.deleteIndexedFoldersBySource(id);
    await (db.update(db.sources)..where((s) => s.id.equals(id))).write(
      const SourcesCompanion(lastScraped: Value(null)),
    );
    ref.read(scrapedSourcesProvider.notifier).clearScraped(id);
    ref.read(sourceScrapesProvider.notifier).clearProgress(id);
  }
}
