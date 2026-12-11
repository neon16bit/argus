class TitleMatcher {
  static const int kMinMatchScore = 60;

  static const _charReplacements = {
    'á': 'a',
    'à': 'a',
    'â': 'a',
    'ä': 'a',
    'ã': 'a',
    'å': 'a',
    'é': 'e',
    'è': 'e',
    'ê': 'e',
    'ë': 'e',
    'í': 'i',
    'ì': 'i',
    'î': 'i',
    'ï': 'i',
    'ó': 'o',
    'ò': 'o',
    'ô': 'o',
    'ö': 'o',
    'õ': 'o',
    'ú': 'u',
    'ù': 'u',
    'û': 'u',
    'ü': 'u',
    'ñ': 'n',
    'ç': 'c',
    '’': '',
    '\'': '',
    '`': '',
  };

  static final _cjkOrKana = RegExp(r'[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff]');
  static final _fansubTag = RegExp(
    r'\[(?:subsplease|erai-raws|horriblesubs|judas|ember|asw|commie|golumpa|dkb|varyg|anime\s*time|animerg|toonshub)[^\]]*\]',
    caseSensitive: false,
  );
  static final _ovaOna = RegExp(r'\b(ova|ona|bdmv)\b', caseSensitive: false);
  static final _japaneseMarkers = RegExp(
    r'\b(no|wa|ga|wo|ni|kara|made|dake|desu|sama|chan|kun|san|sensei|sekai|monogatari|gakuen|mahou|shoujo|shounen|kyojin|kimetsu|jujutsu|sousou|shingeki)\b',
    caseSensitive: false,
  );
  static final _distinctiveJapanese = RegExp(
    r'\b(desu|sama|chan|kun|sensei|sekai|monogatari|gakuen|mahou|shoujo|shounen|kyojin|kimetsu|jujutsu|sousou|shingeki)\b',
    caseSensitive: false,
  );

  static String normalize(String input) {
    final lower = input.toLowerCase();
    final buffer = StringBuffer();
    for (final rune in lower.runes) {
      final ch = String.fromCharCode(rune);
      buffer.write(_charReplacements[ch] ?? ch);
    }
    var s = buffer.toString().replaceAll('&', ' and ');
    s = s.replaceAll(RegExp(r'[:\x27"!?.,\-_/\\()\[\]{}|~+]'), ' ');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s;
  }

  static String _stripLeadingArticle(String normalized) {
    for (final article in const ['the ', 'a ', 'an ']) {
      if (normalized.startsWith(article) &&
          normalized.length > article.length) {
        return normalized.substring(article.length).trim();
      }
    }
    return normalized;
  }

  static int _scoreTitlePair(String target, String candidate) {
    if (target.isEmpty || candidate.isEmpty) return 0;
    if (target == candidate) return 100;

    final targetNoArt = _stripLeadingArticle(target);
    final candNoArt = _stripLeadingArticle(candidate);
    if (targetNoArt.length >= 4 && targetNoArt == candNoArt) {
      return 100;
    }

    // Word-boundary containment (guarded against short/single-word hijacks)
    final shorter = target.length <= candidate.length ? target : candidate;
    final longer = target.length <= candidate.length ? candidate : target;
    if (shorter.length >= 4 && (shorter.length / longer.length) >= 0.5) {
      final boundary = RegExp(
        r'\b' + RegExp.escape(shorter) + r'\b',
        caseSensitive: false,
      );
      if (boundary.hasMatch(longer)) {
        return 65;
      }
    }

    // Token Jaccard similarity
    final tTokens = target.split(' ').where((w) => w.isNotEmpty).toSet();
    final cTokens = candidate.split(' ').where((w) => w.isNotEmpty).toSet();
    if (tTokens.isEmpty || cTokens.isEmpty) return 0;

    final intersection = tTokens.intersection(cTokens);
    final unionCount = tTokens.union(cTokens).length;
    if (unionCount == 0) return 0;

    final jaccard = intersection.length / unionCount;
    final hasSubstantialOverlap =
        intersection.length >= 2 ||
        (intersection.length == 1 && intersection.first.length >= 5);

    if (jaccard >= 0.6 && hasSubstantialOverlap) {
      return 45 + (jaccard * 30).round();
    }

    return 0;
  }

  static int scoreCandidate({
    required Iterable<String> candidateTitles,
    int? candidateYear,
    required Set<String> targetTitles,
    int? targetYear,
  }) {
    final normTargets = targetTitles
        .map(normalize)
        .where((s) => s.isNotEmpty)
        .toSet();
    final normCandidates = candidateTitles
        .map(normalize)
        .where((s) => s.isNotEmpty)
        .toSet();

    if (normTargets.isEmpty || normCandidates.isEmpty) return -1;

    int bestTitleScore = 0;
    for (final t in normTargets) {
      for (final c in normCandidates) {
        final s = _scoreTitlePair(t, c);
        if (s > bestTitleScore) bestTitleScore = s;
        if (bestTitleScore == 100) break;
      }
      if (bestTitleScore == 100) break;
    }

    if (bestTitleScore == 0) return -1;

    int totalScore = bestTitleScore;
    if (targetYear != null && candidateYear != null) {
      final diff = (candidateYear - targetYear).abs();
      if (diff == 0) {
        totalScore += 50;
      } else if (diff == 1) {
        totalScore += 20;
      } else if (diff == 2) {
        totalScore -= 40;
      } else {
        if (bestTitleScore < 100) return -1;
        totalScore -= 50;
      }
    }

    return totalScore;
  }

  static bool looksLikeAnimeCue({
    required String groupTitle,
    Iterable<String> sampleFilenames = const [],
  }) {
    final inputs = [groupTitle, ...sampleFilenames];
    for (final raw in inputs) {
      if (raw.isEmpty) continue;
      if (_cjkOrKana.hasMatch(raw)) return true;
      if (_fansubTag.hasMatch(raw)) return true;
      if (_ovaOna.hasMatch(raw)) return true;
      if (_distinctiveJapanese.hasMatch(raw)) return true;

      final markerMatches = _japaneseMarkers.allMatches(raw).length;
      if (markerMatches >= 2) return true;
    }
    return false;
  }
}
