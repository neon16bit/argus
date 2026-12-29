import 'dart:async';
import 'package:argus/core/providers/providers.dart';
import 'package:argus/data/database/app_database.dart';
import 'package:argus/data/remote/metadata/anilist_provider.dart';
import 'package:argus/data/remote/metadata/cinemeta_provider.dart';
import 'package:argus/data/remote/metadata/metadata_provider.dart';
import 'package:argus/data/remote/metadata/simkl_provider.dart';
import 'package:argus/data/remote/metadata/tvdb_provider.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:drift/drift.dart' hide Column;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

class _MatchCandidate {
  final String provider; // 'cinemeta', 'anilist', 'tvdb', 'simkl'
  final String title;
  final String? subtitle;
  final int? year;
  final String mediaType; // 'tv', 'movie', 'anime'
  final String? posterUrl;
  final CinemetaSearchItem? cinemeta;
  final AnilistMetadata? anilist;
  final TvdbSeries? tvdb;
  final ShowMetadata? simkl;

  const _MatchCandidate({
    required this.provider,
    required this.title,
    this.subtitle,
    this.year,
    required this.mediaType,
    this.posterUrl,
    this.cinemeta,
    this.anilist,
    this.tvdb,
    this.simkl,
  });

  String get providerLabel {
    switch (provider) {
      case 'cinemeta':
        return 'Cinemeta';
      case 'anilist':
        return 'AniList';
      case 'tvdb':
        return 'TheTVDB';
      case 'simkl':
        return 'Simkl';
      default:
        return provider;
    }
  }
}

Future<bool?> showFixMatchDialog(
  BuildContext context, {
  required String groupTitle,
  required String initialQuery,
  required bool isMovie,
}) {
  return showDialog<bool>(
    context: context,
    builder: (ctx) => FixMatchDialog(
      groupTitle: groupTitle,
      initialQuery: initialQuery,
      isMovie: isMovie,
    ),
  );
}

class FixMatchDialog extends ConsumerStatefulWidget {
  final String groupTitle;
  final String initialQuery;
  final bool isMovie;

  const FixMatchDialog({
    super.key,
    required this.groupTitle,
    required this.initialQuery,
    required this.isMovie,
  });

  @override
  ConsumerState<FixMatchDialog> createState() => _FixMatchDialogState();
}

class _FixMatchDialogState extends ConsumerState<FixMatchDialog> {
  late final TextEditingController _searchController;
  List<_MatchCandidate> _results = const [];
  bool _isSearching = false;
  bool _isApplying = false;
  String? _errorMessage;
  int _searchToken = 0;

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController(text: widget.initialQuery);
    Future.microtask(() => _runSearch(widget.initialQuery));
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _runSearch(String rawQuery) async {
    final query = rawQuery.trim();
    if (query.isEmpty) {
      setState(() {
        _results = const [];
        _isSearching = false;
        _errorMessage = null;
      });
      return;
    }

    final token = ++_searchToken;
    setState(() {
      _isSearching = true;
      _errorMessage = null;
    });

    try {
      final settings = ref.read(settingsProvider);
      final simklAuth = ref.read(simklAuthProvider);
      final cinemeta = ref.read(cinemetaProvider);
      final anilist = ref.read(anilistProvider);
      final tvdb = ref.read(tvdbProvider);
      final simkl = ref.read(simklProvider);

      final futures = <Future<List<_MatchCandidate>>>[];

      if (settings.enableOnlineMetadata) {
        futures.addAll([
          _searchCinemeta(cinemeta, query, isMovie: widget.isMovie),
          _searchCinemeta(cinemeta, query, isMovie: !widget.isMovie),
          _searchAnilist(anilist, query),
        ]);
      }

      if (tvdb.isConfigured) {
        futures.add(_searchTvdb(tvdb, query));
      }

      if (simklAuth.isAuthenticated) {
        futures.add(_searchSimkl(simkl, query));
      }

      if (futures.isEmpty) {
        setState(() {
          _results = const [];
          _isSearching = false;
          _errorMessage =
              'Online metadata is disabled. Enable it in Settings to search.';
        });
        return;
      }

      final batches = await Future.wait(futures);
      if (!mounted || token != _searchToken) return;

      final combined = <_MatchCandidate>[];
      final seenKeys = <String>{};
      for (final batch in batches) {
        for (final item in batch) {
          final key =
              '${item.provider}:${item.title}:${item.year}:${item.mediaType}';
          if (seenKeys.add(key)) {
            combined.add(item);
          }
        }
      }

      setState(() {
        _results = combined;
        _isSearching = false;
      });
    } catch (e) {
      if (!mounted || token != _searchToken) return;
      setState(() {
        _isSearching = false;
        _errorMessage = 'Search failed: $e';
      });
    }
  }

  Future<List<_MatchCandidate>> _searchCinemeta(
    CinemetaProvider cinemeta,
    String query, {
    required bool isMovie,
  }) async {
    final res = await cinemeta.search(query, isMovie: isMovie);
    final list = res.data ?? const <CinemetaSearchItem>[];
    return list
        .take(8)
        .map(
          (item) => _MatchCandidate(
            provider: 'cinemeta',
            title: item.name,
            year: item.year,
            mediaType: item.type == 'movie' ? 'movie' : 'tv',
            posterUrl: item.posterUrl,
            cinemeta: item,
          ),
        )
        .toList();
  }

  Future<List<_MatchCandidate>> _searchAnilist(
    AnilistProvider anilist,
    String query,
  ) async {
    final res = await anilist.searchAnimeCandidates(query);
    final list = res.data ?? const <AnilistMetadata>[];
    return list
        .map(
          (item) => _MatchCandidate(
            provider: 'anilist',
            title: item.titleEnglish ?? item.titleRomaji ?? 'Anime #${item.id}',
            subtitle:
                (item.titleEnglish != null &&
                    item.titleRomaji != null &&
                    item.titleEnglish != item.titleRomaji)
                ? item.titleRomaji
                : null,
            year: item.year,
            mediaType: item.format == 'movie' ? 'movie' : 'anime',
            posterUrl: item.coverImageUrl,
            anilist: item,
          ),
        )
        .toList();
  }

  Future<List<_MatchCandidate>> _searchTvdb(
    TvdbProvider tvdb,
    String query,
  ) async {
    final list = await tvdb.searchSeries(query);
    return list
        .take(8)
        .map(
          (item) => _MatchCandidate(
            provider: 'tvdb',
            title: item.name,
            year: int.tryParse(item.year ?? ''),
            mediaType: item.type == 'movie' ? 'movie' : 'tv',
            posterUrl: item.posterUrl,
            tvdb: item,
          ),
        )
        .toList();
  }

  Future<List<_MatchCandidate>> _searchSimkl(
    SimklProvider simkl,
    String query,
  ) async {
    final meta = await simkl.fetchMetadata(query);
    if (meta == null) return const [];
    return [
      _MatchCandidate(
        provider: 'simkl',
        title: meta.titleEn ?? meta.title,
        subtitle: (meta.titleEn != null && meta.titleEn != meta.title)
            ? meta.title
            : null,
        year: meta.year,
        mediaType: meta.mediaType ?? 'tv',
        posterUrl: meta.posterUrl,
        simkl: meta,
      ),
    ];
  }

  Future<void> _applyCandidate(_MatchCandidate candidate) async {
    if (_isApplying) return;
    setState(() {
      _isApplying = true;
      _errorMessage = null;
    });

    try {
      final db = ref.read(databaseProvider);
      final cinemeta = ref.read(cinemetaProvider);
      final tvdb = ref.read(tvdbProvider);

      late final MediaShowsCompanion companion;
      late final Map<String, String> extIds;
      Map<(int, int), String>? episodeCache;

      if (candidate.provider == 'cinemeta' && candidate.cinemeta != null) {
        final item = candidate.cinemeta!;
        final isMov = item.type == 'movie';
        final metaRes = await cinemeta.fetchMeta(item.imdbId, isMovie: isMov);
        final meta = metaRes.data;
        final isAnime = meta != null && CinemetaProvider.isLikelyAnime(meta);
        final mediaType = isMov ? 'movie' : (isAnime ? 'anime' : 'tv');

        companion = MediaShowsCompanion(
          resolvedTitle: Value(meta?.name ?? item.name),
          titleEn: Value(meta?.name ?? item.name),
          mediaType: Value(mediaType),
          animeType: Value(isAnime ? (isMov ? 'movie' : 'tv') : null),
          year: Value(meta?.year ?? item.year),
          overview: Value(meta?.overview),
          posterPath: Value(meta?.posterUrl ?? item.posterUrl),
          fanartPath: Value(meta?.backdropUrl),
          ratingImdb: Value(meta?.imdbRating),
          imdbId: Value(item.imdbId.toLowerCase()),
          resolvedAt: Value(DateTime.now()),
          notFoundUntil: const Value(null),
          enrichedProviders: const Value('cinemeta'),
        );
        extIds = {'imdb': item.imdbId.toLowerCase()};
        if (!tvdb.isConfigured && meta != null && meta.episodes.isNotEmpty) {
          episodeCache = meta.episodes;
        }
      } else if (candidate.provider == 'anilist' && candidate.anilist != null) {
        final ani = candidate.anilist!;
        final isMov = ani.format == 'movie';
        final title = ani.titleEnglish ?? ani.titleRomaji ?? candidate.title;
        companion = MediaShowsCompanion(
          resolvedTitle: Value(title),
          titleEn: Value(title),
          mediaType: Value(isMov ? 'movie' : 'anime'),
          animeType: Value(ani.format ?? (isMov ? 'movie' : 'tv')),
          year: Value(ani.year),
          totalEpisodes: Value(ani.episodes),
          overview: Value(ani.description),
          posterPath: Value(ani.coverImageUrl),
          fanartPath: Value(ani.bannerImageUrl),
          ratingAnilist: Value(ani.score),
          anilistId: Value(ani.id),
          malId: Value(ani.malId),
          resolvedAt: Value(DateTime.now()),
          notFoundUntil: const Value(null),
          enrichedProviders: const Value('anilist'),
        );
        extIds = {
          'anilist': ani.id.toString(),
          if (ani.malId != null) 'mal': ani.malId.toString(),
        };
      } else if (candidate.provider == 'tvdb' && candidate.tvdb != null) {
        final s = candidate.tvdb!;
        final isMov = s.type == 'movie';
        final ext = isMov
            ? await tvdb.fetchMovieExtended(s.id)
            : await tvdb.fetchSeriesExtended(s.id);

        String? titleEn;
        String? overview = ext?.series.overview ?? s.overview;
        if (s.primaryLanguage != 'eng' ||
            RegExp(r'[^\x00-\x7F]').hasMatch(s.name)) {
          final trans = await tvdb.fetchSeriesTranslation(s.id, isMovie: isMov);
          if (trans != null) {
            if (trans.name != null && trans.name!.isNotEmpty) {
              titleEn = trans.name;
            }
            if (trans.overview != null && trans.overview!.isNotEmpty) {
              overview = trans.overview;
            }
          }
        }

        final isAnime =
            s.primaryLanguage == 'jpn' ||
            s.genres.any((g) => g.toLowerCase().contains('anime'));
        final posters = ext?.artworks.where((a) => a.isPoster).toList() ?? [];
        posters.sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));
        final bgs = ext?.artworks.where((a) => a.isBackground).toList() ?? [];
        bgs.sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));

        final poster = posters.firstOrNull?.fullImageUrl ?? s.posterUrl;
        final backdrop = bgs.firstOrNull?.fullImageUrl;
        final imdb = ext?.imdbId?.trim().toLowerCase();
        final tmdb = ext?.tmdbId?.trim();

        companion = MediaShowsCompanion(
          resolvedTitle: Value(titleEn ?? s.name),
          titleEn: Value(titleEn ?? s.name),
          mediaType: Value(isMov ? 'movie' : (isAnime ? 'anime' : 'tv')),
          animeType: Value(isAnime ? (isMov ? 'movie' : 'tv') : null),
          year: Value(int.tryParse(s.year ?? '')),
          overview: Value(overview),
          posterPath: Value(poster),
          fanartPath: Value(backdrop),
          tvdbId: Value(s.id),
          imdbId: Value(imdb),
          tmdbId: Value(tmdb),
          resolvedAt: Value(DateTime.now()),
          notFoundUntil: const Value(null),
          enrichedProviders: const Value('tvdb'),
        );
        extIds = {
          'tvdb': s.id.toString(),
          if (imdb != null && imdb.isNotEmpty) 'imdb': imdb,
          if (tmdb != null && tmdb.isNotEmpty) 'tmdb': tmdb,
        };
      } else if (candidate.provider == 'simkl' && candidate.simkl != null) {
        final m = candidate.simkl!;
        final imdb = m.imdbId?.trim().toLowerCase();
        companion = MediaShowsCompanion(
          resolvedTitle: Value(m.title),
          titleEn: Value(m.titleEn ?? m.title),
          mediaType: Value(m.mediaType),
          year: Value(m.year),
          overview: Value(m.overview),
          posterPath: Value(m.posterPath ?? m.posterUrl),
          fanartPath: Value(m.fanartPath ?? m.backdropUrl),
          ratingSimkl: Value(m.ratingSimkl),
          ratingMal: Value(m.ratingMal),
          ratingImdb: Value(m.ratingImdb),
          simklId: Value(m.simklId),
          simklSlug: Value(m.slug),
          imdbId: Value(imdb),
          tmdbId: Value(m.tmdbId),
          malId: Value(m.malId),
          anilistId: Value(m.anilistId),
          tvdbId: Value(m.tvdbId),
          anidbId: Value(m.anidbId),
          resolvedAt: Value(DateTime.now()),
          notFoundUntil: const Value(null),
          enrichedProviders: const Value('simkl'),
        );
        extIds = {
          if (m.simklId != null) 'simkl': m.simklId.toString(),
          if (m.tvdbId != null) 'tvdb': m.tvdbId.toString(),
          if (imdb != null && imdb.isNotEmpty) 'imdb': imdb,
          if (m.tmdbId != null && m.tmdbId!.isNotEmpty) 'tmdb': m.tmdbId!,
          if (m.malId != null) 'mal': m.malId.toString(),
          if (m.anilistId != null) 'anilist': m.anilistId.toString(),
          if (m.anidbId != null && m.anidbId!.isNotEmpty) 'anidb': m.anidbId!,
        };
      } else {
        return;
      }

      await db.rebindAliasToManualMatch(
        groupTitle: widget.groupTitle,
        data: companion,
        externalIds: extIds,
      );

      if (episodeCache != null && episodeCache.isNotEmpty) {
        await db.saveCachedEpisodes(widget.groupTitle, episodeCache);
      }

      ref.invalidate(metadataProvider(widget.groupTitle));
      ref.invalidate(episodeNamesProvider(widget.groupTitle));

      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isApplying = false;
          _errorMessage = 'Failed to apply match: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return AlertDialog(
      title: const Text('Fix Match'),
      content: SizedBox(
        width: 520,
        height: 440,
        child: Column(
          children: [
            TextField(
              controller: _searchController,
              enabled: !_isApplying,
              decoration: InputDecoration(
                labelText: 'Search show or movie title',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.search_rounded),
                  tooltip: 'Search',
                  onPressed: _isApplying
                      ? null
                      : () => _runSearch(_searchController.text),
                ),
              ),
              textInputAction: TextInputAction.search,
              onSubmitted: (value) => _runSearch(value),
            ),
            if (_errorMessage != null) ...[
              const SizedBox(height: 8),
              Text(
                _errorMessage!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.error,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Expanded(
              child: _isSearching || _isApplying
                  ? const Center(child: CircularProgressIndicator())
                  : _results.isEmpty
                  ? Center(
                      child: Text(
                        'No results found. Try adjusting the search title.',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  : ListView.separated(
                      itemCount: _results.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (ctx, index) {
                        final item = _results[index];
                        return Card(
                          clipBehavior: Clip.antiAlias,
                          margin: EdgeInsets.zero,
                          child: InkWell(
                            onTap: () => _applyCandidate(item),
                            child: Padding(
                              padding: const EdgeInsets.all(8),
                              child: Row(
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(6),
                                    child: SizedBox(
                                      width: 44,
                                      height: 64,
                                      child: item.posterUrl != null
                                          ? CachedNetworkImage(
                                              imageUrl: item.posterUrl!,
                                              fit: BoxFit.cover,
                                              errorWidget: (_, _, _) =>
                                                  _fallbackPoster(colorScheme),
                                            )
                                          : _fallbackPoster(colorScheme),
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          item.title,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.titleSmall
                                              ?.copyWith(
                                                fontWeight: FontWeight.w600,
                                              ),
                                        ),
                                        if (item.subtitle != null) ...[
                                          const SizedBox(height: 2),
                                          Text(
                                            item.subtitle!,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                                  color: colorScheme
                                                      .onSurfaceVariant,
                                                ),
                                          ),
                                        ],
                                        const SizedBox(height: 6),
                                        Wrap(
                                          spacing: 6,
                                          runSpacing: 4,
                                          children: [
                                            _Badge(
                                              label: item.providerLabel,
                                              color:
                                                  colorScheme.primaryContainer,
                                              textColor: colorScheme
                                                  .onPrimaryContainer,
                                            ),
                                            _Badge(
                                              label: item.mediaType
                                                  .toUpperCase(),
                                              color: colorScheme
                                                  .surfaceContainerHighest,
                                              textColor:
                                                  colorScheme.onSurfaceVariant,
                                            ),
                                            if (item.year != null)
                                              _Badge(
                                                label: '${item.year}',
                                                color: colorScheme
                                                    .surfaceContainerHighest,
                                                textColor: colorScheme
                                                    .onSurfaceVariant,
                                              ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isApplying
              ? null
              : () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
      ],
    );
  }

  Widget _fallbackPoster(ColorScheme colorScheme) {
    return Container(
      color: colorScheme.surfaceContainerHighest,
      child: Icon(
        Icons.movie_rounded,
        size: 20,
        color: colorScheme.onSurfaceVariant,
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  final String label;
  final Color color;
  final Color textColor;

  const _Badge({
    required this.label,
    required this.color,
    required this.textColor,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: textColor,
        ),
      ),
    );
  }
}
