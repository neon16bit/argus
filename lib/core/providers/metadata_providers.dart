import 'package:argus/core/providers/database_providers.dart';
import 'package:argus/core/providers/settings_provider.dart';
import 'package:argus/core/providers/simkl_providers.dart';
import 'package:argus/core/utils/name_cleaner.dart';
import 'package:argus/data/database/app_database.dart';
import 'package:argus/data/remote/metadata/anilist_provider.dart';
import 'package:argus/data/remote/metadata/cinemeta_provider.dart';
import 'package:argus/data/remote/metadata/metadata_provider.dart';
import 'package:argus/data/remote/metadata/simkl_provider.dart';
import 'package:argus/data/remote/metadata/title_matcher.dart';
import 'package:argus/data/remote/metadata/tvdb_provider.dart';
import 'package:argus/data/remote/simkl/simkl_auth_service.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

final anilistProvider = Provider<AnilistProvider>((ref) {
  final client = http.Client();
  ref.onDispose(client.close);
  return AnilistProvider(client: client);
});

final cinemetaProvider = Provider<CinemetaProvider>((ref) {
  final client = http.Client();
  ref.onDispose(client.close);
  return CinemetaProvider(client: client);
});

final simklProvider = Provider<SimklProvider>((ref) {
  final packageInfo = ref.watch(packageInfoProvider);
  final authState = ref.watch(simklAuthProvider);
  return SimklProvider(
    appName: packageInfo.appName,
    appVersion: packageInfo.version,
    currentAccessToken: authState.accessToken,
    getAccessToken: () =>
        ref.read(simklAuthProvider.notifier).getValidAccessToken(),
  );
});

final tvdbProvider = Provider<TvdbProvider>((ref) {
  final packageInfo = ref.watch(packageInfoProvider);
  final settings = ref.watch(settingsProvider);
  return TvdbProvider(
    appName: packageInfo.appName,
    appVersion: packageInfo.version,
    customApiKey: settings.tvdbApiKey,
  );
});

String? resolveMetadataImageUrl(String? path, {bool isFanart = false}) {
  if (path == null || path.isEmpty) return null;
  if (path.startsWith('http://') || path.startsWith('https://')) return path;
  if (path.startsWith('/banners/')) return TvdbProvider.buildImageUrl(path);
  return isFanart
      ? SimklProvider.fanartUrl(path)
      : SimklProvider.posterUrl(path);
}

ShowMetadata _metadataFromRow(
  MediaShow row,
  String fallbackTitle, {
  List<String> genres = const [],
}) {
  return ShowMetadata(
    title: row.resolvedTitle ?? fallbackTitle,
    titleEn: row.titleEn,
    overview: row.overview,
    posterUrl: resolveMetadataImageUrl(row.posterPath),
    backdropUrl: resolveMetadataImageUrl(row.fanartPath, isFanart: true),
    posterPath: row.posterPath,
    fanartPath: row.fanartPath,
    year: row.year,
    rating:
        row.ratingImdb ?? row.ratingSimkl ?? row.ratingAnilist ?? row.ratingMal,
    ratingSimkl: row.ratingSimkl,
    ratingMal: row.ratingMal,
    ratingImdb: row.ratingImdb,
    ratingAnilist: row.ratingAnilist,
    simklId: row.simklId,
    mediaType: row.mediaType,
    slug: row.simklSlug,
    imdbId: row.imdbId,
    tmdbId: row.tmdbId,
    malId: row.malId,
    anilistId: row.anilistId,
    tvdbId: row.tvdbId,
    anidbId: row.anidbId,
    genres: genres,
  );
}

(String?, String?) _extractTvdbArtworks(
  TvdbSeriesExtended? extended,
  TvdbSeries? series,
) {
  if (extended == null && series == null) return (null, null);

  final posters = extended?.artworks.where((a) => a.isPoster).toList() ?? [];
  final engPosters = posters.where((a) => a.language == 'eng').toList()
    ..sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));
  final textlessPosters =
      posters
          .where(
            (a) =>
                a.language == null || a.language == 'zxx' || a.language == '',
          )
          .toList()
        ..sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));
  final sortedPosters = posters.toList()
    ..sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));

  final bestPoster =
      engPosters.firstOrNull ??
      textlessPosters.firstOrNull ??
      sortedPosters.firstOrNull;
  final tvdbPoster = bestPoster?.fullImageUrl ?? series?.posterUrl;

  final backgrounds =
      extended?.artworks.where((a) => a.isBackground).toList() ?? [];
  backgrounds.sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));
  final tvdbBackdrop = backgrounds.firstOrNull?.fullImageUrl;

  return (tvdbPoster, tvdbBackdrop);
}

Future<(TvdbSeries?, TvdbSeriesExtended?)> _lookupTvdb({
  required TvdbProvider tvdb,
  int? knownTvdbId,
  String? knownImdbId,
  required List<String> searchTitles,
  required String preferredType,
  required bool isMovie,
  int? year,
}) async {
  TvdbSeries? tvdbSeries;
  TvdbSeriesExtended? tvdbExtended;

  if (knownTvdbId != null) {
    tvdbExtended = isMovie
        ? await tvdb.fetchMovieExtended(knownTvdbId)
        : await tvdb.fetchSeriesExtended(knownTvdbId);
    tvdbSeries = tvdbExtended?.series ?? await tvdb.fetchSeries(knownTvdbId);
  }

  if (tvdbExtended == null && knownImdbId != null && knownImdbId.isNotEmpty) {
    final remoteMatch = await tvdb.fetchSeriesByRemoteId(knownImdbId);
    if (remoteMatch != null) {
      tvdbSeries = remoteMatch;
      final isActualMovie = tvdbSeries.type == 'movie' || isMovie;
      tvdbExtended = isActualMovie
          ? await tvdb.fetchMovieExtended(remoteMatch.id)
          : await tvdb.fetchSeriesExtended(remoteMatch.id);
    }
  }

  if (tvdbExtended == null && searchTitles.isNotEmpty) {
    final targetTitles = searchTitles
        .map((s) => s.toLowerCase().trim())
        .where((s) => s.isNotEmpty)
        .toSet();

    for (final sTitle in searchTitles) {
      if (sTitle.trim().isEmpty) continue;
      var tvdbResults = await tvdb.searchSeries(
        sTitle,
        type: preferredType,
        year: year,
      );
      if (tvdbResults.isEmpty && year != null) {
        tvdbResults = await tvdb.searchSeries(sTitle, type: preferredType);
      }
      if (tvdbResults.isEmpty) {
        tvdbResults = await tvdb.searchSeries(sTitle, year: year);
        if (tvdbResults.isEmpty && year != null) {
          tvdbResults = await tvdb.searchSeries(sTitle);
        }
      }

      if (tvdbResults.isNotEmpty) {
        TvdbSeries? bestMatch;
        int bestScore = TitleMatcher.kMinMatchScore - 1;

        for (final r in tvdbResults) {
          final candTitles = <String>{
            r.name,
            if (r.slug != null) r.slug!.replaceAll('-', ' '),
            ...r.aliases,
          };
          final score = TitleMatcher.scoreCandidate(
            candidateTitles: candTitles,
            candidateYear: int.tryParse(r.year ?? ''),
            targetTitles: targetTitles,
            targetYear: year,
          );
          if (score >= TitleMatcher.kMinMatchScore && score > bestScore) {
            bestScore = score;
            bestMatch = r;
          }
        }

        if (bestMatch != null) {
          tvdbSeries = bestMatch;
          final isActualMovie = tvdbSeries.type == 'movie' || isMovie;
          tvdbExtended = isActualMovie
              ? await tvdb.fetchMovieExtended(tvdbSeries.id)
              : await tvdb.fetchSeriesExtended(tvdbSeries.id);
          break;
        }
      }
    }
  }

  return (tvdbSeries, tvdbExtended);
}

Set<String> _activeProviders(
  AppSettings settings,
  SimklAccountState simklAuth,
  TvdbProvider tvdb,
) {
  return {
    if (settings.enableOnlineMetadata) 'cinemeta',
    if (settings.enableOnlineMetadata) 'anilist',
    if (tvdb.isConfigured) 'tvdb',
    if (simklAuth.isAuthenticated && settings.useSimklMetadata) 'simkl',
  };
}

bool _needsUpgrade(MediaShow cached, Set<String> active) {
  final enriched = AppDatabase.parseProviderSet(cached.enrichedProviders);
  final needsSimkl =
      active.contains('simkl') &&
      !enriched.contains('simkl') &&
      cached.simklId == null;
  final needsTvdb =
      active.contains('tvdb') &&
      !enriched.contains('tvdb') &&
      cached.tvdbId == null;
  final needsCinemeta =
      active.contains('cinemeta') &&
      !enriched.contains('cinemeta') &&
      cached.imdbId == null;
  final needsAnilist =
      active.contains('anilist') &&
      !enriched.contains('anilist') &&
      (cached.mediaType == 'anime' ||
          cached.anilistId != null ||
          cached.malId != null) &&
      cached.ratingAnilist == null;
  return needsSimkl || needsTvdb || needsCinemeta || needsAnilist;
}

Future<ShowMetadata?> resolveShowMetadata(Ref ref, String groupTitle) async {
  final db = ref.read(databaseProvider);
  final settings = ref.read(settingsProvider);
  final simklAuth = ref.read(simklAuthProvider);
  final tvdb = ref.read(tvdbProvider);
  final cinemeta = ref.read(cinemetaProvider);
  final anilist = ref.read(anilistProvider);

  final active = _activeProviders(settings, simklAuth, tvdb);
  final clean = NameCleaner.cleanFolderName(groupTitle);

  MediaShow? cached = await db.getShowByGroupTitle(groupTitle);

  // invalidate false match if year in folder name disagrees with cached resolution
  if (cached != null &&
      cached.resolvedAt != null &&
      clean.year != null &&
      cached.year != null &&
      clean.year != cached.year) {
    debugPrint(
      '[Metadata] Cache year mismatch for "$groupTitle": '
      'cached ${cached.year} != expected ${clean.year}. Re-resolving...',
    );
    await db.detachAndClearShow(groupTitle);
    cached = null;
  }

  // Respect negative cache TTL only if no new provider has been enabled/authenticated
  if (cached != null &&
      cached.resolvedAt == null &&
      cached.notFoundUntil != null) {
    final enriched = AppDatabase.parseProviderSet(cached.enrichedProviders);
    if (active.difference(enriched).isEmpty &&
        DateTime.now().isBefore(cached.notFoundUntil!)) {
      return null;
    }
  }

  // Return cached metadata immediately unless an additive provider upgrade applies
  final hasCachedResolution =
      cached != null &&
      cached.resolvedAt != null &&
      (cached.simklId != null ||
          cached.tvdbId != null ||
          cached.imdbId != null ||
          cached.anilistId != null ||
          cached.resolvedTitle != null);
  if (hasCachedResolution && !_needsUpgrade(cached, active)) {
    return _metadataFromRow(cached, groupTitle);
  }

  if (active.isEmpty) {
    return hasCachedResolution ? _metadataFromRow(cached, groupTitle) : null;
  }

  final items = await db.getMediaItemsByGroupTitle(groupTitle);
  if (items.isEmpty) {
    return hasCachedResolution ? _metadataFromRow(cached, groupTitle) : null;
  }

  final representative = items.cast<MediaItem?>().firstWhere(
    (i) => i!.season == 1 && i.episode == 1,
    orElse: () => items.cast<MediaItem?>().firstWhere(
      (i) => i!.season != null && i.episode != null,
      orElse: () => items.first,
    ),
  );
  if (representative == null) return null;

  int? targetYear = clean.year;
  if (targetYear == null) {
    final folders = await db.getFoldersByGroupTitle(groupTitle);
    if (folders.isNotEmpty) targetYear = folders.first.year;
  }
  targetYear ??= NameCleaner.clean(representative.rawName).year;
  targetYear ??= cached?.year;

  final filename =
      (representative.season != null && representative.episode != null)
      ? _injectSeasonTag(
          representative.rawName,
          representative.season!,
          representative.episode!,
        )
      : representative.rawName;

  final isMovieGroup = !items.any((i) => i.season != null || i.episode != null);
  final isMovie = (cached?.mediaType == 'movie') || isMovieGroup;
  final preferredType = isMovie ? 'movie' : 'series';
  final year = targetYear ?? clean.year ?? cached?.year;
  final sampleFilenames = items.take(5).map((i) => i.rawName).toList();

  bool hadNetworkError = false;
  final cleanAttempted = <String>{};

  SimklFileResult? simklResult;
  CinemetaMeta? cinemetaMeta;
  TvdbSeries? tvdbSeries;
  TvdbSeriesExtended? tvdbExtended;
  AnilistMetadata? anilistMeta;

  if (simklAuth.isAuthenticated && settings.useSimklMetadata) {
    final simkl = ref.read(simklProvider);
    final fileResult = await simkl.fetchMetadataByFilename(
      filename,
      targetYear: targetYear,
    );
    if (fileResult != null) {
      simklResult = fileResult;
    } else {
      final fullMeta = await simkl.fetchMetadata(
        clean.title,
        year: targetYear ?? clean.year,
      );
      if (fullMeta != null) {
        simklResult = SimklFileResult(
          title: fullMeta.title,
          titleEn: fullMeta.titleEn,
          year: fullMeta.year,
          posterPath: fullMeta.posterPath,
          fanartPath: fullMeta.fanartPath,
          overview: fullMeta.overview,
          ratingSimkl: fullMeta.ratingSimkl,
          ratingMal: fullMeta.ratingMal,
          ratingImdb: fullMeta.ratingImdb,
          simklId: fullMeta.simklId,
          mediaType: fullMeta.mediaType,
          slug: fullMeta.slug,
          imdbId: fullMeta.imdbId,
          tmdbId: fullMeta.tmdbId,
          malId: fullMeta.malId,
          anilistId: fullMeta.anilistId,
          tvdbId: fullMeta.tvdbId,
          anidbId: fullMeta.anidbId,
        );
      }
    }
    cleanAttempted.add('simkl');

    final effectiveIsMovie = (simklResult?.mediaType == 'movie') || isMovie;
    final effectiveType = effectiveIsMovie ? 'movie' : 'series';
    final effectiveYear = year ?? simklResult?.year;

    if (tvdb.isConfigured) {
      final tvdbTitles = <String>{
        clean.title,
        if (simklResult?.titleEn != null) simklResult!.titleEn!,
        if (simklResult?.title != null) simklResult!.title,
      }.where((s) => s.trim().isNotEmpty).toList();

      final (s, ext) = await _lookupTvdb(
        tvdb: tvdb,
        knownTvdbId: simklResult?.tvdbId ?? cached?.tvdbId,
        knownImdbId: simklResult?.imdbId ?? cached?.imdbId,
        searchTitles: tvdbTitles,
        preferredType: effectiveType,
        isMovie: effectiveIsMovie,
        year: effectiveYear,
      );
      tvdbSeries = s;
      tvdbExtended = ext;
      cleanAttempted.add('tvdb');
    }

    if (simklResult == null && settings.enableOnlineMetadata) {
      final res = (cached?.imdbId != null && cached!.imdbId!.isNotEmpty)
          ? await cinemeta.fetchMeta(cached.imdbId!, isMovie: effectiveIsMovie)
          : await cinemeta.searchBestMatch(
              clean.title,
              isMovie: effectiveIsMovie,
              year: effectiveYear,
            );
      if (res.isNetworkError) {
        hadNetworkError = true;
      } else {
        cleanAttempted.add('cinemeta');
      }
      cinemetaMeta = res.data;
    }

    if (settings.enableOnlineMetadata) {
      final knownAnilistId = simklResult?.anilistId ?? cached?.anilistId;
      final knownMalId = simklResult?.malId ?? cached?.malId;
      final isAnimeHint =
          simklResult?.mediaType == 'anime' ||
          cached?.mediaType == 'anime' ||
          TitleMatcher.looksLikeAnimeCue(
            groupTitle: groupTitle,
            sampleFilenames: sampleFilenames,
          ) ||
          (cinemetaMeta != null &&
              CinemetaProvider.isLikelyAnime(cinemetaMeta));

      AnilistFetchResult<AnilistMetadata>? aniRes;
      if (knownAnilistId != null) {
        aniRes = await anilist.fetchAnimeByIdWithStatus(knownAnilistId);
      } else if (knownMalId != null) {
        aniRes = await anilist.fetchAnimeByMalIdWithStatus(knownMalId);
      } else if (simklResult == null &&
          (isAnimeHint || (cinemetaMeta == null && tvdbSeries == null))) {
        aniRes = await anilist.searchAnimeWithStatus(
          clean.title,
          year: effectiveYear,
        );
      }

      if (aniRes != null) {
        if (aniRes.isNetworkError) {
          hadNetworkError = true;
        } else {
          cleanAttempted.add('anilist');
        }
        anilistMeta = aniRes.data;
      }
    }
  } else {
    Future<CinemetaFetchResult<CinemetaMeta>> fetchCinemeta() async {
      var cRes = cached?.imdbId != null && cached!.imdbId!.isNotEmpty
          ? await cinemeta.fetchMeta(cached.imdbId!, isMovie: isMovie)
          : await cinemeta.searchBestMatch(
              clean.title,
              isMovie: isMovie,
              year: year,
            );
      if (cached?.imdbId != null &&
          cached!.imdbId!.isNotEmpty &&
          cRes.data == null &&
          !cRes.isNetworkError &&
          cached.mediaType == null) {
        cRes = await cinemeta.fetchMeta(cached.imdbId!, isMovie: !isMovie);
      }
      return cRes;
    }

    Future<AnilistFetchResult<AnilistMetadata>> fetchAnilistPrimary() {
      if (cached?.anilistId != null) {
        return anilist.fetchAnimeByIdWithStatus(cached!.anilistId!);
      } else if (cached?.malId != null) {
        return anilist.fetchAnimeByMalIdWithStatus(cached!.malId!);
      }
      return anilist.searchAnimeWithStatus(clean.title, year: year);
    }

    final hasUpfrontAnimeCue =
        cached?.anilistId != null ||
        cached?.malId != null ||
        cached?.mediaType == 'anime' ||
        cached?.animeType != null ||
        TitleMatcher.looksLikeAnimeCue(
          groupTitle: groupTitle,
          sampleFilenames: sampleFilenames,
        );

    AnilistFetchResult<AnilistMetadata>? preFetchedAniRes;

    if (settings.enableOnlineMetadata) {
      CinemetaFetchResult<CinemetaMeta> res;
      if (hasUpfrontAnimeCue) {
        final (cRes, initialAniRes) = await (
          fetchCinemeta(),
          fetchAnilistPrimary(),
        ).wait;
        res = cRes;
        preFetchedAniRes = initialAniRes;
      } else {
        res = await fetchCinemeta();
      }

      if (res.isNetworkError) {
        hadNetworkError = true;
      } else {
        cleanAttempted.add('cinemeta');
      }
      cinemetaMeta = res.data;
    }

    if (tvdb.isConfigured) {
      final searchTitles = <String>{
        clean.title,
        if (cinemetaMeta != null) cinemetaMeta.name,
      }.where((s) => s.trim().isNotEmpty).toList();

      final (s, ext) = await _lookupTvdb(
        tvdb: tvdb,
        knownTvdbId: cached?.tvdbId,
        knownImdbId: cinemetaMeta?.imdbId ?? cached?.imdbId,
        searchTitles: searchTitles,
        preferredType: preferredType,
        isMovie: isMovie,
        year: year ?? cinemetaMeta?.year,
      );
      tvdbSeries = s;
      tvdbExtended = ext;
      cleanAttempted.add('tvdb');
    }

    final isConfirmedAnime =
        hasUpfrontAnimeCue ||
        (tvdbSeries != null &&
            (tvdbSeries.primaryLanguage == 'jpn' ||
                tvdbSeries.genres.any(
                  (g) => g.toLowerCase().contains('anime'),
                ))) ||
        (cinemetaMeta != null && CinemetaProvider.isLikelyAnime(cinemetaMeta));
    final primaryMissed = cinemetaMeta == null && tvdbSeries == null;

    if (settings.enableOnlineMetadata && (isConfirmedAnime || primaryMissed)) {
      var aniRes = preFetchedAniRes ?? await fetchAnilistPrimary();
      if (cached?.anilistId == null &&
          cached?.malId == null &&
          aniRes.data == null &&
          !aniRes.isNetworkError &&
          cinemetaMeta != null &&
          cinemetaMeta.name.toLowerCase().trim() !=
              clean.title.toLowerCase().trim()) {
        aniRes = await anilist.searchAnimeWithStatus(
          cinemetaMeta.name,
          year: year ?? cinemetaMeta.year,
        );
      }

      if (aniRes.isNetworkError) {
        hadNetworkError = true;
      } else {
        cleanAttempted.add('anilist');
      }
      anilistMeta = aniRes.data;

      // Cross-ID bridge when primary missed (e.g. Romaji anime folder matched on AniList)
      if (primaryMissed && anilistMeta != null) {
        final bridgeTitles = <String>{
          if (anilistMeta.titleEnglish != null) anilistMeta.titleEnglish!,
          if (anilistMeta.titleRomaji != null) anilistMeta.titleRomaji!,
        }.where((s) => s.trim().isNotEmpty).toList();

        final aniIsMovie = anilistMeta.format == 'movie' || isMovie;
        final aniYear = anilistMeta.year ?? year;

        for (final bTitle in bridgeTitles) {
          if (cinemetaMeta == null) {
            final cRes = await cinemeta.searchBestMatch(
              bTitle,
              isMovie: aniIsMovie,
              year: aniYear,
            );
            if (cRes.data != null) cinemetaMeta = cRes.data;
          }
          if (tvdbSeries == null && tvdb.isConfigured) {
            final (s, ext) = await _lookupTvdb(
              tvdb: tvdb,
              knownImdbId: cinemetaMeta?.imdbId,
              searchTitles: [bTitle],
              preferredType: aniIsMovie ? 'movie' : 'series',
              isMovie: aniIsMovie,
              year: aniYear,
            );
            tvdbSeries = s;
            tvdbExtended = ext;
          }
          if (cinemetaMeta != null &&
              (!tvdb.isConfigured || tvdbSeries != null)) {
            break;
          }
        }
      }
    }
  }

  // handle complete miss across all queried providers
  if (simklResult == null &&
      cinemetaMeta == null &&
      tvdbSeries == null &&
      anilistMeta == null) {
    if (hasCachedResolution) {
      if (cleanAttempted.isNotEmpty) {
        final updated = await db.resolveAndLinkShow(
          groupTitle: groupTitle,
          data: MediaShowsCompanion(
            enrichedProviders: Value(
              AppDatabase.formatProviderSet(cleanAttempted),
            ),
          ),
        );
        return _metadataFromRow(updated, groupTitle);
      }
      return _metadataFromRow(cached, groupTitle);
    }

    if (!hadNetworkError && cleanAttempted.isNotEmpty) {
      await db.resolveAndLinkShow(
        groupTitle: groupTitle,
        data: MediaShowsCompanion(
          notFoundUntil: Value(DateTime.now().add(const Duration(hours: 24))),
          enrichedProviders: Value(
            AppDatabase.formatProviderSet(cleanAttempted),
          ),
        ),
      );
    }
    return null;
  }

  // resolve English translation if TVDB returned a non-English primary record
  String? tvdbTitleEn;
  String? tvdbOverview = tvdbSeries?.overview;
  if (tvdbSeries != null &&
      (tvdbSeries.primaryLanguage != 'eng' ||
          RegExp(r'[^\x00-\x7F]').hasMatch(tvdbSeries.name))) {
    final tvdbTrans = await tvdb.fetchSeriesTranslation(
      tvdbSeries.id,
      isMovie: isMovie,
    );
    if (tvdbTrans != null) {
      if (tvdbTrans.name != null && tvdbTrans.name!.isNotEmpty) {
        tvdbTitleEn = tvdbTrans.name;
      }
      if (tvdbTrans.overview != null && tvdbTrans.overview!.isNotEmpty) {
        tvdbOverview = tvdbTrans.overview;
      }
    }
  }

  final isAnime =
      simklResult?.mediaType == 'anime' ||
      anilistMeta != null ||
      cached?.mediaType == 'anime' ||
      cached?.animeType != null ||
      (tvdbSeries != null &&
          (tvdbSeries.primaryLanguage == 'jpn' ||
              tvdbSeries.genres.any(
                (g) => g.toLowerCase().contains('anime'),
              ))) ||
      (cinemetaMeta != null && CinemetaProvider.isLikelyAnime(cinemetaMeta));

  final actualMovie =
      simklResult?.mediaType == 'movie' ||
      cinemetaMeta?.type == 'movie' ||
      tvdbSeries?.type == 'movie' ||
      (anilistMeta == null && isMovieGroup) ||
      (cached?.mediaType == 'movie' && !isAnime);

  final mediaType = actualMovie
      ? 'movie'
      : (isAnime ? 'anime' : (cached?.mediaType ?? 'tv'));

  final animeType =
      simklResult?.animeType ??
      anilistMeta?.format ??
      cached?.animeType ??
      (isAnime ? (actualMovie ? 'movie' : 'tv') : null);

  final animeTitle = anilistMeta?.titleEnglish ?? anilistMeta?.titleRomaji;
  final resolvedTitle =
      simklResult?.title ??
      (isAnime ? animeTitle : null) ??
      tvdbTitleEn ??
      tvdbSeries?.name ??
      cinemetaMeta?.name ??
      cached?.resolvedTitle ??
      groupTitle;

  final titleEn =
      (simklResult != null
          ? (simklResult.titleEn ?? simklResult.title)
          : null) ??
      (isAnime ? animeTitle : null) ??
      tvdbTitleEn ??
      tvdbSeries?.name ??
      cinemetaMeta?.name ??
      cached?.titleEn;

  final overview =
      simklResult?.overview ??
      (isAnime ? anilistMeta?.description : null) ??
      tvdbOverview ??
      cinemetaMeta?.overview ??
      cached?.overview;

  // Layered artwork precedence: TVDB > Simkl > Cinemeta > AniList > cached
  final (tvdbPoster, tvdbBackdrop) = _extractTvdbArtworks(
    tvdbExtended,
    tvdbSeries,
  );
  final simklPoster = simklResult?.posterPath != null
      ? resolveMetadataImageUrl(simklResult!.posterPath)
      : null;
  final simklBackdrop = simklResult?.fanartPath != null
      ? resolveMetadataImageUrl(simklResult!.fanartPath, isFanart: true)
      : null;

  final finalPoster =
      _nonEmpty(tvdbPoster) ??
      _nonEmpty(simklPoster) ??
      _nonEmpty(cinemetaMeta?.posterUrl) ??
      (isAnime ? _nonEmpty(anilistMeta?.coverImageUrl) : null) ??
      _nonEmpty(cached?.posterPath);

  final finalBackdrop =
      _nonEmpty(tvdbBackdrop) ??
      _nonEmpty(simklBackdrop) ??
      _nonEmpty(cinemetaMeta?.backdropUrl) ??
      (isAnime ? _nonEmpty(anilistMeta?.bannerImageUrl) : null) ??
      _nonEmpty(cached?.fanartPath);

  // Additive external IDs and ratings
  final simklId = simklResult?.simklId ?? cached?.simklId;
  final simklSlug = simklResult?.slug ?? cached?.simklSlug;
  final tvdbId = tvdbSeries?.id ?? simklResult?.tvdbId ?? cached?.tvdbId;
  final malId = simklResult?.malId ?? anilistMeta?.malId ?? cached?.malId;
  final anilistId =
      simklResult?.anilistId ?? anilistMeta?.id ?? cached?.anilistId;
  final imdbId =
      (_nonEmpty(simklResult?.imdbId) ??
              _nonEmpty(cinemetaMeta?.imdbId) ??
              _nonEmpty(tvdbExtended?.imdbId) ??
              _nonEmpty(cached?.imdbId))
          ?.toLowerCase();
  final tmdbId =
      _nonEmpty(simklResult?.tmdbId) ??
      _nonEmpty(tvdbExtended?.tmdbId) ??
      _nonEmpty(cached?.tmdbId);
  final anidbId = _nonEmpty(simklResult?.anidbId) ?? _nonEmpty(cached?.anidbId);

  final ratingSimkl = simklResult?.ratingSimkl ?? cached?.ratingSimkl;
  final ratingMal = simklResult?.ratingMal ?? cached?.ratingMal;
  final ratingImdb =
      simklResult?.ratingImdb ?? cinemetaMeta?.imdbRating ?? cached?.ratingImdb;
  final ratingAnilist = anilistMeta?.score ?? cached?.ratingAnilist;

  final finalYear =
      simklResult?.year ??
      cinemetaMeta?.year ??
      (tvdbSeries?.year != null ? int.tryParse(tvdbSeries!.year!) : null) ??
      anilistMeta?.year ??
      year ??
      cached?.year;

  final totalEpisodes =
      simklResult?.totalEpisodes ??
      anilistMeta?.episodes ??
      cached?.totalEpisodes;

  final extIds = <String, String>{
    if (simklId != null) 'simkl': simklId.toString(),
    if (tvdbId != null) 'tvdb': tvdbId.toString(),
    if (imdbId != null && imdbId.isNotEmpty) 'imdb': imdbId,
    if (tmdbId != null && tmdbId.isNotEmpty) 'tmdb': tmdbId,
    if (malId != null) 'mal': malId.toString(),
    if (anilistId != null) 'anilist': anilistId.toString(),
    if (anidbId != null && anidbId.isNotEmpty) 'anidb': anidbId,
  };

  final savedShow = await db.resolveAndLinkShow(
    groupTitle: groupTitle,
    data: MediaShowsCompanion(
      resolvedTitle: Value(resolvedTitle),
      titleEn: Value(titleEn),
      mediaType: Value(mediaType),
      animeType: Value(animeType),
      year: Value(finalYear),
      totalEpisodes: Value(totalEpisodes),
      posterPath: Value(finalPoster),
      fanartPath: Value(finalBackdrop),
      overview: Value(overview),
      simklId: Value(simklId),
      simklSlug: Value(simklSlug),
      imdbId: Value(imdbId),
      tmdbId: Value(tmdbId),
      malId: Value(malId),
      anilistId: Value(anilistId),
      tvdbId: Value(tvdbId),
      anidbId: Value(anidbId),
      ratingSimkl: Value(ratingSimkl),
      ratingMal: Value(ratingMal),
      ratingImdb: Value(ratingImdb),
      ratingAnilist: Value(ratingAnilist),
      resolvedAt: Value(DateTime.now()),
      notFoundUntil: const Value(null),
      enrichedProviders: Value(AppDatabase.formatProviderSet(cleanAttempted)),
    ),
    externalIds: extIds,
  );

  // cache cinemeta episodes when tvdb isnt configured
  if (!tvdb.isConfigured &&
      cinemetaMeta != null &&
      cinemetaMeta.episodes.isNotEmpty) {
    final existingEps = await db.getCachedEpisodes(groupTitle);
    if (existingEps == null || existingEps.isEmpty) {
      await db.saveCachedEpisodes(groupTitle, cinemetaMeta.episodes);
    }
  }

  final genres = tvdbSeries?.genres.isNotEmpty == true
      ? tvdbSeries!.genres
      : (cinemetaMeta?.genres ?? const <String>[]);

  debugPrint(
    '[Metadata] Resolved "$resolvedTitle" ($mediaType) '
    '[providers=${savedShow.enrichedProviders}, imdb=$imdbId, tvdb=$tvdbId, simkl=$simklId, anilist=$anilistId]',
  );

  return _metadataFromRow(savedShow, groupTitle, genres: genres);
}

String? _nonEmpty(String? s) =>
    (s != null && s.trim().isNotEmpty) ? s.trim() : null;

final metadataProvider = FutureProvider.family<ShowMetadata?, String>((
  ref,
  groupTitle,
) async {
  ref.watch(databaseProvider);
  ref.watch(simklAuthProvider.select((s) => s.isAuthenticated));
  ref.watch(
    settingsProvider.select(
      (s) => (s.enableOnlineMetadata, s.useSimklMetadata, s.tvdbApiKey),
    ),
  );
  return resolveShowMetadata(ref, groupTitle);
});

class MetadataBackfillNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  Future<void> runBackfill() async {
    if (state) return;
    state = true;
    try {
      final db = ref.read(databaseProvider);
      final settings = ref.read(settingsProvider);
      final simklAuth = ref.read(simklAuthProvider);
      final tvdb = ref.read(tvdbProvider);
      final active = _activeProviders(settings, simklAuth, tvdb);

      final titles = await db.getSavedAndWatchedGroupTitles();
      final visitedShowIds = <int>{};

      for (final title in titles) {
        final cached = await db.getShowByGroupTitle(title);
        if (cached != null && !visitedShowIds.add(cached.id)) continue;

        final needsWork =
            cached == null ||
            cached.resolvedAt == null ||
            _needsUpgrade(cached, active);
        if (!needsWork) continue;

        await resolveShowMetadata(ref, title);
        ref.invalidate(metadataProvider(title));
        ref.invalidate(episodeNamesProvider(title));
        await Future.delayed(const Duration(milliseconds: 150));
      }
    } catch (e) {
      debugPrint('[MetadataBackfill] Error during backfill: $e');
    } finally {
      state = false;
    }
  }
}

final metadataBackfillProvider =
    NotifierProvider<MetadataBackfillNotifier, bool>(
      MetadataBackfillNotifier.new,
    );

String _injectSeasonTag(String filename, int season, int episode) {
  final hasSeason =
      RegExp(
        r'\b[Ss]\d{1,2}\s*[Ee]\d{1,3}\b',
        caseSensitive: false,
      ).hasMatch(filename) ||
      RegExp(
        r'\bSeason\s*\d{1,2}\b',
        caseSensitive: false,
      ).hasMatch(filename) ||
      RegExp(r'\b\d{1,2}[xX]\d{2,3}\b').hasMatch(filename);
  if (hasSeason) return filename;

  final seasonStr = season.toString().padLeft(2, '0');
  final episodeStr = episode.toString().padLeft(2, '0');
  final replacement = "S${seasonStr}E$episodeStr";

  final epRegex = RegExp(
    r'\b(?:Ep(?:isode)?\.?\s*|[Ee])?0*' +
        RegExp.escape(episode.toString()) +
        r'\b',
    caseSensitive: false,
  );

  if (epRegex.hasMatch(filename)) {
    return filename.replaceFirst(epRegex, replacement);
  }

  return filename;
}

final episodeNamesProvider =
    FutureProvider.family<Map<(int, int), String>, String>((
      ref,
      groupTitle,
    ) async {
      final db = ref.watch(databaseProvider);

      final items = await db.getMediaItemsByGroupTitle(groupTitle);
      final hasEpisodes = items.any(
        (i) => i.season != null || i.episode != null,
      );
      if (items.isNotEmpty && !hasEpisodes) {
        return const {};
      }

      final meta = await ref.watch(metadataProvider(groupTitle).future);
      final isMovie =
          meta?.mediaType == 'movie' ||
          meta?.mediaType == 'movies' ||
          (items.isNotEmpty && !hasEpisodes);

      if (isMovie) {
        final cached = await db.getCachedEpisodes(groupTitle);
        if (cached != null && cached.isNotEmpty) {
          await db.clearEpisodeCache(groupTitle);
        }
        return const {};
      }

      if (meta == null) return const {};

      // check local episode cache first
      final cached = await db.getCachedEpisodes(groupTitle);
      if (cached != null && cached.isNotEmpty) {
        return cached;
      }

      final enableOnlineMetadata = ref.watch(
        settingsProvider.select((s) => s.enableOnlineMetadata),
      );
      final tvdb = ref.watch(tvdbProvider);
      final cinemeta = ref.watch(cinemetaProvider);

      Map<(int, int), String> map = {};

      // prefer TVDB episode names if user configured a TVDB API key
      if (tvdb.isConfigured) {
        int? tvdbId = meta.tvdbId;
        if (tvdbId == null && meta.imdbId != null && meta.imdbId!.isNotEmpty) {
          final series = await tvdb.fetchSeriesByRemoteId(meta.imdbId!);
          if (series != null) {
            tvdbId = series.id;
            await db.resolveAndLinkShow(
              groupTitle: groupTitle,
              data: MediaShowsCompanion(tvdbId: Value(series.id)),
              externalIds: {'tvdb': series.id.toString()},
            );
          }
        }

        if (tvdbId != null) {
          final episodes = await tvdb.fetchEpisodes(tvdbId);
          for (final ep in episodes) {
            if (ep.seasonNumber != null &&
                ep.number != null &&
                ep.name.isNotEmpty) {
              map[(ep.seasonNumber!, ep.number!)] = ep.name;
            }
          }
        }
      }

      // fallback to cinemeta episode list via IMDb ID
      if (enableOnlineMetadata &&
          map.isEmpty &&
          meta.imdbId != null &&
          meta.imdbId!.isNotEmpty) {
        final res = await cinemeta.fetchMeta(meta.imdbId!, isMovie: false);
        if (res.data != null && res.data!.episodes.isNotEmpty) {
          map = res.data!.episodes;
        }
      }

      if (map.isNotEmpty) {
        await db.saveCachedEpisodes(groupTitle, map);
      }

      return map;
    });

class AbsoluteEpisodeIndex {
  final Map<int, String> namesByAbsolute;
  final Map<int, int> maxEpisodeBySeason;
  final List<(int season, int count)> _seasonCounts;

  const AbsoluteEpisodeIndex({
    required this.namesByAbsolute,
    required this.maxEpisodeBySeason,
    required this._seasonCounts,
  });

  static const empty = AbsoluteEpisodeIndex(
    namesByAbsolute: {},
    maxEpisodeBySeason: {},
    seasonCounts: [],
  );

  int priorEpisodeCountFor(int season) {
    var total = 0;
    for (final entry in _seasonCounts) {
      if (entry.$1 < season) total += entry.$2;
    }
    return total;
  }
}

AbsoluteEpisodeIndex buildAbsoluteEpisodeIndex(
  Map<(int, int), String> episodeNames,
) {
  if (episodeNames.isEmpty) return AbsoluteEpisodeIndex.empty;

  final regularEntries =
      episodeNames.entries.where((e) => e.key.$1 >= 1 && e.key.$2 >= 1).toList()
        ..sort((a, b) {
          final s = a.key.$1.compareTo(b.key.$1);
          return s != 0 ? s : a.key.$2.compareTo(b.key.$2);
        });

  final namesByAbsolute = <int, String>{};
  final maxBySeason = <int, int>{};
  final countsBySeason = <int, int>{};

  for (var i = 0; i < regularEntries.length; i++) {
    final entry = regularEntries[i];
    final season = entry.key.$1;
    final ep = entry.key.$2;
    namesByAbsolute[i + 1] = entry.value;
    countsBySeason[season] = (countsBySeason[season] ?? 0) + 1;
    final prevMax = maxBySeason[season];
    if (prevMax == null || ep > prevMax) {
      maxBySeason[season] = ep;
    }
  }

  final seasonCounts =
      countsBySeason.entries.map((e) => (e.key, e.value)).toList()
        ..sort((a, b) => a.$1.compareTo(b.$1));

  return AbsoluteEpisodeIndex(
    namesByAbsolute: namesByAbsolute,
    maxEpisodeBySeason: maxBySeason,
    seasonCounts: seasonCounts,
  );
}

String? resolveEpisodeName({
  required Map<(int, int), String> episodeNames,
  required AbsoluteEpisodeIndex absoluteIndex,
  required int? season,
  required int? episode,
}) {
  if (episode == null) return null;
  if (season == null) {
    return absoluteIndex.namesByAbsolute[episode];
  }

  final direct = episodeNames[(season, episode)];
  if (direct != null) return direct;

  // never fall back to regular episodes for Specials (season 0) or Season 1
  if (season < 2) return null;

  // hybrid long running numbering (darn it one piece) only fall back
  // when the show has >= 25 prior regular episodes and the episode number
  // exceeds both the prior cumulative count and the season's max episode.
  final priorCount = absoluteIndex.priorEpisodeCountFor(season);
  final seasonMax = absoluteIndex.maxEpisodeBySeason[season];
  if (priorCount >= 25 &&
      episode > priorCount &&
      (seasonMax == null || episode > seasonMax)) {
    return absoluteIndex.namesByAbsolute[episode];
  }
  return null;
}

final absoluteEpisodeIndexProvider =
    Provider.family<AbsoluteEpisodeIndex, String>((ref, groupTitle) {
      final episodeNames = ref.watch(episodeNamesProvider(groupTitle)).value;
      if (episodeNames == null || episodeNames.isEmpty) {
        return AbsoluteEpisodeIndex.empty;
      }
      return buildAbsoluteEpisodeIndex(episodeNames);
    });
