import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'package:argus/data/remote/metadata/title_matcher.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

class AnilistFetchResult<T> {
  final T? data;
  final bool isNetworkError;

  const AnilistFetchResult({this.data, this.isNetworkError = false});
}

class AnilistMetadata {
  final int id;
  final int? malId;
  final double? score;
  final String? format;
  final int? year;
  final int? episodes;
  final String? titleEnglish;
  final String? titleRomaji;
  final String? titleNative;
  final List<String> synonyms;
  final String? description;
  final String? coverImageUrl;
  final String? bannerImageUrl;

  const AnilistMetadata({
    required this.id,
    this.malId,
    this.score,
    this.format,
    this.year,
    this.episodes,
    this.titleEnglish,
    this.titleRomaji,
    this.titleNative,
    this.synonyms = const [],
    this.description,
    this.coverImageUrl,
    this.bannerImageUrl,
  });

  List<String> get allTitles => [
    if (titleEnglish != null && titleEnglish!.isNotEmpty) titleEnglish!,
    if (titleRomaji != null && titleRomaji!.isNotEmpty) titleRomaji!,
    if (titleNative != null && titleNative!.isNotEmpty) titleNative!,
    ...synonyms.where((s) => s.trim().isNotEmpty),
  ];

  factory AnilistMetadata.fromJson(Map<String, dynamic> json) {
    int? parseInt(dynamic v) {
      if (v == null) return null;
      if (v is int) return v;
      if (v is String) return int.tryParse(v);
      return null;
    }

    final id = parseInt(json['id']) ?? 0;
    final malId = parseInt(json['idMal']);
    final scoreNum = (json['averageScore'] ?? json['meanScore']) as num?;
    final score = scoreNum != null ? (scoreNum / 10.0) : null;
    final episodes = parseInt(json['episodes']);

    final startDate = json['startDate'] as Map<String, dynamic>?;
    final year = parseInt(startDate?['year']) ?? parseInt(json['seasonYear']);

    final rawFormat = (json['format'] as String?)?.toUpperCase();
    String? format;
    if (rawFormat != null) {
      switch (rawFormat) {
        case 'TV':
        case 'TV_SHORT':
          format = 'tv';
          break;
        case 'MOVIE':
          format = 'movie';
          break;
        case 'OVA':
          format = 'ova';
          break;
        case 'ONA':
          format = 'ona';
          break;
        case 'SPECIAL':
          format = 'special';
          break;
        default:
          format = rawFormat.toLowerCase();
      }
    }

    final titleObj = json['title'] as Map<String, dynamic>? ?? {};
    final titleEnglish = titleObj['english'] as String?;
    final titleRomaji = titleObj['romaji'] as String?;
    final titleNative = titleObj['native'] as String?;

    final rawSynonyms = json['synonyms'];
    final synonyms = <String>[];
    if (rawSynonyms is List) {
      for (final s in rawSynonyms) {
        final str = s?.toString().trim();
        if (str != null && str.isNotEmpty) synonyms.add(str);
      }
    }

    final rawDesc = json['description'] as String?;
    String? description = rawDesc?.replaceAll(RegExp(r'<[^>]*>'), '').trim();
    if (description != null) {
      final sourceMatch = RegExp(
        r'\(\s*source\s*:',
        caseSensitive: false,
      ).firstMatch(description);
      if (sourceMatch != null) {
        description = description.substring(0, sourceMatch.start).trim();
      }
      if (description.isEmpty) description = null;
    }

    final coverObj = json['coverImage'] as Map<String, dynamic>? ?? {};
    final coverImageUrl =
        (coverObj['extraLarge'] ?? coverObj['large']) as String?;
    final bannerImageUrl = json['bannerImage'] as String?;

    return AnilistMetadata(
      id: id,
      malId: malId,
      score: score,
      format: format,
      year: year,
      episodes: episodes,
      titleEnglish: titleEnglish,
      titleRomaji: titleRomaji,
      titleNative: titleNative,
      synonyms: synonyms,
      description: description,
      coverImageUrl: coverImageUrl,
      bannerImageUrl: bannerImageUrl,
    );
  }
}

class AnilistProvider {
  static const _endpoint = 'https://graphql.anilist.co';
  static const _timeout = Duration(seconds: 6);
  static const _defaultMaxConcurrent = 2;
  static const _defaultMaxRetryAfter = Duration(seconds: 5);
  static const _fallbackRateLimitDelay = Duration(seconds: 2);
  static const _maxCooldownCap = Duration(seconds: 60);

  final http.Client? _client;
  final int _maxConcurrent;
  final Duration _maxRetryAfter;
  final Duration _defaultRateLimitDelay;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _sleeper;

  int _inFlight = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();
  DateTime? _cooldownUntil;

  AnilistProvider({
    this._client,
    int maxConcurrent = _defaultMaxConcurrent,
    this._maxRetryAfter = _defaultMaxRetryAfter,
    this._defaultRateLimitDelay = _fallbackRateLimitDelay,
    DateTime Function()? clock,
    Future<void> Function(Duration)? sleeper,
  }) : _maxConcurrent = maxConcurrent > 0 ? maxConcurrent : 1,
       _clock = clock ?? DateTime.now,
       _sleeper = sleeper ?? Future<void>.delayed;

  static const _mediaFields = r'''
    id
    idMal
    averageScore
    meanScore
    format
    episodes
    seasonYear
    startDate {
      year
    }
    description
    synonyms
    title {
      romaji
      english
      native
    }
    coverImage {
      extraLarge
      large
    }
    bannerImage
  ''';

  static const _searchWithYearQuery =
      '''
query (\$search: String, \$year: Int) {
  Page(page: 1, perPage: 10) {
    media(search: \$search, seasonYear: \$year, type: ANIME, sort: [SEARCH_MATCH, POPULARITY_DESC]) {
      $_mediaFields
    }
  }
}
''';

  static const _searchWithoutYearQuery =
      '''
query (\$search: String) {
  Page(page: 1, perPage: 10) {
    media(search: \$search, type: ANIME, sort: [SEARCH_MATCH, POPULARITY_DESC]) {
      $_mediaFields
    }
  }
}
''';

  static const _queryById =
      '''
query (\$id: Int) {
  Media(id: \$id, type: ANIME) {
    $_mediaFields
  }
}
''';

  static const _queryByMalId =
      '''
query (\$idMal: Int) {
  Media(idMal: \$idMal, type: ANIME) {
    $_mediaFields
  }
}
''';

  static AnilistMetadata? pickBestMatch(
    List<AnilistMetadata> candidates, {
    required Set<String> targetTitles,
    int? year,
  }) {
    AnilistMetadata? best;
    int bestScore = TitleMatcher.kMinMatchScore - 1;

    for (final candidate in candidates) {
      final score = TitleMatcher.scoreCandidate(
        candidateTitles: candidate.allTitles,
        candidateYear: candidate.year,
        targetTitles: targetTitles,
        targetYear: year,
      );
      if (score >= TitleMatcher.kMinMatchScore && score > bestScore) {
        bestScore = score;
        best = candidate;
      }
    }
    return best;
  }

  Future<AnilistMetadata?> fetchAnimeById(int id) async {
    return (await fetchAnimeByIdWithStatus(id)).data;
  }

  Future<AnilistFetchResult<AnilistMetadata>> fetchAnimeByIdWithStatus(
    int id,
  ) async {
    return _executeSingleGraphQL(_queryById, {'id': id});
  }

  Future<AnilistMetadata?> fetchAnimeByMalId(int malId) async {
    return (await fetchAnimeByMalIdWithStatus(malId)).data;
  }

  Future<AnilistFetchResult<AnilistMetadata>> fetchAnimeByMalIdWithStatus(
    int malId,
  ) async {
    return _executeSingleGraphQL(_queryByMalId, {'idMal': malId});
  }

  Future<AnilistFetchResult<List<AnilistMetadata>>> searchAnimeCandidates(
    String title, {
    int? year,
  }) async {
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty) return const AnilistFetchResult(data: []);

    if (year != null) {
      return _executePageGraphQL(_searchWithYearQuery, {
        'search': cleanTitle,
        'year': year,
      });
    }

    return _executePageGraphQL(_searchWithoutYearQuery, {'search': cleanTitle});
  }

  Future<AnilistFetchResult<AnilistMetadata>> searchAnimeWithStatus(
    String title, {
    int? year,
  }) async {
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty) return const AnilistFetchResult();

    final targetTitles = {cleanTitle.toLowerCase()};
    bool hadNetworkError = false;

    if (year != null) {
      final yearRes = await searchAnimeCandidates(cleanTitle, year: year);
      if (yearRes.isNetworkError) {
        return const AnilistFetchResult(isNetworkError: true);
      }
      hadNetworkError |= yearRes.isNetworkError;
      final best = pickBestMatch(
        yearRes.data ?? const [],
        targetTitles: targetTitles,
        year: year,
      );
      if (best != null) {
        return AnilistFetchResult(data: best, isNetworkError: hadNetworkError);
      }
    }

    final res = await searchAnimeCandidates(cleanTitle);
    hadNetworkError |= res.isNetworkError;
    final best = pickBestMatch(
      res.data ?? const [],
      targetTitles: targetTitles,
      year: year,
    );

    return AnilistFetchResult(data: best, isNetworkError: hadNetworkError);
  }

  Future<AnilistMetadata?> searchAnime(String title, {int? year}) async {
    return (await searchAnimeWithStatus(title, year: year)).data;
  }

  Future<void> _acquireSlot() async {
    if (_inFlight < _maxConcurrent) {
      _inFlight++;
      return;
    }
    final completer = Completer<void>();
    _waiters.addLast(completer);
    await completer.future;
  }

  void _releaseSlot() {
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete();
    } else if (_inFlight > 0) {
      _inFlight--;
    }
  }

  Duration _parseRetryAfter(Map<String, String> headers) {
    String? raw = headers['retry-after'];
    if (raw == null) {
      for (final entry in headers.entries) {
        if (entry.key.toLowerCase() == 'retry-after') {
          raw = entry.value;
          break;
        }
      }
    }
    if (raw != null) {
      final secs = int.tryParse(raw.trim());
      if (secs != null && secs >= 0) {
        return Duration(seconds: secs);
      }
    }
    return _defaultRateLimitDelay;
  }

  void _recordCooldown(Duration delay) {
    final clamped = delay > _maxCooldownCap ? _maxCooldownCap : delay;
    final until = _clock().add(clamped);
    if (_cooldownUntil == null || until.isAfter(_cooldownUntil!)) {
      _cooldownUntil = until;
    }
  }

  Future<http.Response> _sendPost(
    Uri uri,
    Map<String, String> headers,
    String encoded,
  ) {
    final client = _client;
    if (client != null) {
      return client
          .post(uri, headers: headers, body: encoded)
          .timeout(_timeout);
    }
    return http.post(uri, headers: headers, body: encoded).timeout(_timeout);
  }

  Future<http.Response> _post(Map<String, dynamic> body) async {
    final uri = Uri.parse(_endpoint);
    final headers = {
      'Content-Type': 'application/json',
      'Accept': 'application/json',
    };
    final encoded = jsonEncode(body);

    await _acquireSlot();
    try {
      final now = _clock();
      if (_cooldownUntil != null && now.isBefore(_cooldownUntil!)) {
        final remaining = _cooldownUntil!.difference(now);
        if (remaining > _maxRetryAfter) {
          return http.Response('', 429);
        }
        await _sleeper(remaining);
      }

      var response = await _sendPost(uri, headers, encoded);
      if (response.statusCode == 429) {
        final retryAfter = _parseRetryAfter(response.headers);
        _recordCooldown(retryAfter);
        if (retryAfter <= _maxRetryAfter) {
          if (retryAfter > Duration.zero) {
            await _sleeper(retryAfter);
          }
          final afterWait = _clock();
          if (_cooldownUntil != null && afterWait.isBefore(_cooldownUntil!)) {
            final remaining = _cooldownUntil!.difference(afterWait);
            if (remaining > _maxRetryAfter) {
              return http.Response('', 429);
            }
            await _sleeper(remaining);
          }
          response = await _sendPost(uri, headers, encoded);
          if (response.statusCode == 429) {
            _recordCooldown(_parseRetryAfter(response.headers));
          }
        }
      }
      return response;
    } finally {
      _releaseSlot();
    }
  }

  Future<AnilistFetchResult<AnilistMetadata>> _executeSingleGraphQL(
    String query,
    Map<String, dynamic> variables,
  ) async {
    try {
      final response = await _post({'query': query, 'variables': variables});
      if (response.statusCode == 404) return const AnilistFetchResult();
      if (response.statusCode >= 500 || response.statusCode == 429) {
        return const AnilistFetchResult(isNetworkError: true);
      }
      if (response.statusCode != 200) return const AnilistFetchResult();

      final json = jsonDecode(response.body);
      if (json is! Map<String, dynamic>) return const AnilistFetchResult();

      final data = json['data'] as Map<String, dynamic>?;
      final media = data?['Media'] as Map<String, dynamic>?;
      if (media == null) return const AnilistFetchResult();
      return AnilistFetchResult(data: AnilistMetadata.fromJson(media));
    } catch (e) {
      debugPrint('[AniList] Error querying "$variables": $e');
      return const AnilistFetchResult(isNetworkError: true);
    }
  }

  Future<AnilistFetchResult<List<AnilistMetadata>>> _executePageGraphQL(
    String query,
    Map<String, dynamic> variables,
  ) async {
    try {
      final response = await _post({'query': query, 'variables': variables});
      if (response.statusCode >= 500 || response.statusCode == 429) {
        return const AnilistFetchResult(data: [], isNetworkError: true);
      }
      if (response.statusCode != 200) {
        return const AnilistFetchResult(data: []);
      }

      final json = jsonDecode(response.body);
      if (json is! Map<String, dynamic>) {
        return const AnilistFetchResult(data: []);
      }

      final data = json['data'] as Map<String, dynamic>?;
      final page = data?['Page'] as Map<String, dynamic>?;
      final rawList = page?['media'];
      if (rawList is! List) return const AnilistFetchResult(data: []);

      final list = rawList
          .whereType<Map<String, dynamic>>()
          .map(AnilistMetadata.fromJson)
          .toList();
      return AnilistFetchResult(data: list);
    } catch (e) {
      debugPrint('[AniList] Error searching "$variables": $e');
      return const AnilistFetchResult(data: [], isNetworkError: true);
    }
  }
}
