import 'dart:convert';
import 'package:argus/core/constants.dart';
import 'package:argus/data/remote/metadata/title_matcher.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

class CinemetaFetchResult<T> {
  final T? data;
  final bool isNetworkError;

  const CinemetaFetchResult({this.data, this.isNetworkError = false});
}

class CinemetaSearchItem {
  final String imdbId;
  final String name;
  final String type; // 'series' or 'movie'
  final int? year;
  final String? posterUrl;

  const CinemetaSearchItem({
    required this.imdbId,
    required this.name,
    required this.type,
    this.year,
    this.posterUrl,
  });
}

class CinemetaMeta {
  final String imdbId;
  final String name;
  final String type; // 'series' or 'movie'
  final int? year;
  final String? overview;
  final String? posterUrl;
  final String? backdropUrl;
  final double? imdbRating;
  final List<String> genres;
  final String? country;
  final Map<(int, int), String> episodes;

  const CinemetaMeta({
    required this.imdbId,
    required this.name,
    required this.type,
    this.year,
    this.overview,
    this.posterUrl,
    this.backdropUrl,
    this.imdbRating,
    this.genres = const [],
    this.country,
    this.episodes = const {},
  });
}

class CinemetaProvider {
  static const _timeout = Duration(seconds: 8);
  final http.Client? _client;

  CinemetaProvider({this._client});

  static int? parseYear(dynamic raw) {
    if (raw == null) return null;
    if (raw is int) return (raw >= 1900 && raw <= 2100) ? raw : null;
    final match = RegExp(r'\b((?:19|20)\d{2})\b').firstMatch(raw.toString());
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  static List<CinemetaSearchItem> parseSearchJson(
    Map<String, dynamic> json, {
    required String fallbackType,
  }) {
    final rawMetas = json['metas'];
    if (rawMetas is! List) return const [];

    final results = <CinemetaSearchItem>[];
    for (final item in rawMetas) {
      if (item is! Map<String, dynamic>) continue;
      final rawId = (item['id'] ?? item['imdb_id'])?.toString().trim();
      if (rawId == null || !rawId.toLowerCase().startsWith('tt')) continue;

      final imdbId = rawId.toLowerCase();
      final name = (item['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;

      final type = (item['type']?.toString().trim().isNotEmpty ?? false)
          ? item['type'].toString().trim().toLowerCase()
          : fallbackType;
      final year = parseYear(item['releaseInfo'] ?? item['year']);
      final poster = (item['poster'] as String?)?.trim();

      results.add(
        CinemetaSearchItem(
          imdbId: imdbId,
          name: name,
          type: type,
          year: year,
          posterUrl: (poster != null && poster.isNotEmpty) ? poster : null,
        ),
      );
    }
    return results;
  }

  static CinemetaMeta? parseMetaJson(
    Map<String, dynamic> json, {
    required String fallbackType,
  }) {
    final meta = json['meta'];
    if (meta is! Map<String, dynamic>) return null;

    final rawId = (meta['id'] ?? meta['imdb_id'])?.toString().trim();
    if (rawId == null || !rawId.toLowerCase().startsWith('tt')) return null;

    final imdbId = rawId.toLowerCase();
    final name = (meta['name'] ?? '').toString().trim();
    if (name.isEmpty) return null;

    final type = (meta['type']?.toString().trim().isNotEmpty ?? false)
        ? meta['type'].toString().trim().toLowerCase()
        : fallbackType;
    final year = parseYear(meta['releaseInfo'] ?? meta['year']);
    final overview = (meta['description'] as String?)?.trim();
    final poster = (meta['poster'] as String?)?.trim();
    final backdrop = (meta['background'] as String?)?.trim();

    double? imdbRating;
    final rawRating = meta['imdbRating'];
    if (rawRating is num) {
      imdbRating = rawRating.toDouble();
    } else if (rawRating is String) {
      imdbRating = double.tryParse(rawRating.trim());
    }

    final genres = <String>[];
    final rawGenres = meta['genres'] ?? meta['genre'];
    if (rawGenres is List) {
      for (final g in rawGenres) {
        final s = g.toString().trim();
        if (s.isNotEmpty) genres.add(s);
      }
    }

    final country = (meta['country'] as String?)?.trim();

    final episodes = <(int, int), String>{};
    final rawVideos = meta['videos'];
    if (rawVideos is List) {
      for (final v in rawVideos) {
        if (v is! Map<String, dynamic>) continue;
        final s = v['season'] is int
            ? v['season'] as int
            : int.tryParse(v['season']?.toString() ?? '');
        final e = (v['episode'] ?? v['number']) is int
            ? (v['episode'] ?? v['number']) as int
            : int.tryParse((v['episode'] ?? v['number'])?.toString() ?? '');
        final epName = (v['name'] ?? v['title'])?.toString().trim();
        if (s != null && e != null && epName != null && epName.isNotEmpty) {
          episodes[(s, e)] = epName;
        }
      }
    }

    return CinemetaMeta(
      imdbId: imdbId,
      name: name,
      type: type,
      year: year,
      overview: (overview != null && overview.isNotEmpty) ? overview : null,
      posterUrl: (poster != null && poster.isNotEmpty) ? poster : null,
      backdropUrl: (backdrop != null && backdrop.isNotEmpty) ? backdrop : null,
      imdbRating: imdbRating,
      genres: genres,
      country: (country != null && country.isNotEmpty) ? country : null,
      episodes: episodes,
    );
  }

  static bool isLikelyAnime(CinemetaMeta meta) {
    final lowerGenres = meta.genres.map((g) => g.toLowerCase()).toList();
    if (lowerGenres.any((g) => g.contains('anime'))) return true;

    final isAnimation = lowerGenres.any((g) => g.contains('animation'));
    if (!isAnimation) return false;

    final lowerCountry = (meta.country ?? '').toLowerCase();
    return lowerCountry.contains('japan') || lowerCountry == 'jp';
  }

  Future<http.Response> _get(Uri uri) {
    final client = _client;
    if (client != null) {
      return client.get(uri).timeout(_timeout);
    }
    return http.get(uri).timeout(_timeout);
  }

  Future<CinemetaFetchResult<List<CinemetaSearchItem>>> search(
    String query, {
    required bool isMovie,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const CinemetaFetchResult(data: []);

    final type = isMovie ? 'movie' : 'series';
    final uri = Uri.parse(
      '$kCinemetaBaseUrl/catalog/$type/top/search=${Uri.encodeComponent(trimmed)}.json',
    );

    try {
      final response = await _get(uri);
      if (response.statusCode == 404) {
        return const CinemetaFetchResult(data: []);
      }
      if (response.statusCode >= 500 || response.statusCode != 200) {
        debugPrint(
          '[Cinemeta] Search error ${response.statusCode} for "$trimmed"',
        );
        return CinemetaFetchResult(
          isNetworkError: response.statusCode >= 500,
          data: const [],
        );
      }

      final json = jsonDecode(response.body);
      if (json is! Map<String, dynamic>) {
        return const CinemetaFetchResult(data: []);
      }

      return CinemetaFetchResult(
        data: parseSearchJson(json, fallbackType: type),
      );
    } catch (e) {
      debugPrint('[Cinemeta] Search exception for "$trimmed": $e');
      return const CinemetaFetchResult(isNetworkError: true);
    }
  }

  Future<CinemetaFetchResult<CinemetaMeta>> fetchMeta(
    String imdbId, {
    required bool isMovie,
  }) async {
    final cleanId = imdbId.trim().toLowerCase();
    if (cleanId.isEmpty) return const CinemetaFetchResult();

    final type = isMovie ? 'movie' : 'series';
    final uri = Uri.parse('$kCinemetaBaseUrl/meta/$type/$cleanId.json');

    try {
      final response = await _get(uri);
      if (response.statusCode == 404) {
        return const CinemetaFetchResult();
      }
      if (response.statusCode >= 500 || response.statusCode != 200) {
        debugPrint('[Cinemeta] Meta error ${response.statusCode} for $cleanId');
        return CinemetaFetchResult(isNetworkError: response.statusCode >= 500);
      }

      final json = jsonDecode(response.body);
      if (json is! Map<String, dynamic>) return const CinemetaFetchResult();

      return CinemetaFetchResult(data: parseMetaJson(json, fallbackType: type));
    } catch (e) {
      debugPrint('[Cinemeta] Meta exception for $cleanId: $e');
      return const CinemetaFetchResult(isNetworkError: true);
    }
  }

  Future<CinemetaFetchResult<CinemetaMeta>> searchBestMatch(
    String title, {
    required bool isMovie,
    int? year,
  }) async {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return const CinemetaFetchResult();

    final targetTitles = {trimmed.toLowerCase()};
    bool hadNetworkError = false;

    final primary = await search(trimmed, isMovie: isMovie);
    hadNetworkError |= primary.isNetworkError;

    var candidates = primary.data ?? const <CinemetaSearchItem>[];
    CinemetaSearchItem? best = _pickBestCandidate(
      candidates,
      targetTitles: targetTitles,
      year: year,
    );

    // If inferred as movie (no episode files in group) and movie search missed, check series
    if (best == null && isMovie) {
      final secondary = await search(trimmed, isMovie: false);
      hadNetworkError |= secondary.isNetworkError;
      candidates = secondary.data ?? const <CinemetaSearchItem>[];
      best = _pickBestCandidate(
        candidates,
        targetTitles: targetTitles,
        year: year,
      );
    }

    if (best == null) {
      return CinemetaFetchResult(isNetworkError: hadNetworkError);
    }

    final metaRes = await fetchMeta(best.imdbId, isMovie: best.type == 'movie');
    return CinemetaFetchResult(
      data: metaRes.data,
      isNetworkError: hadNetworkError || metaRes.isNetworkError,
    );
  }

  static CinemetaSearchItem? _pickBestCandidate(
    List<CinemetaSearchItem> candidates, {
    required Set<String> targetTitles,
    int? year,
  }) {
    CinemetaSearchItem? best;
    int bestScore = TitleMatcher.kMinMatchScore - 1;

    for (final c in candidates) {
      final score = TitleMatcher.scoreCandidate(
        candidateTitles: [c.name],
        candidateYear: c.year,
        targetTitles: targetTitles,
        targetYear: year,
      );
      if (score >= TitleMatcher.kMinMatchScore && score > bestScore) {
        bestScore = score;
        best = c;
      }
    }
    return best;
  }
}
