import 'package:html/dom.dart' as dom;

final _sizePattern = RegExp(
  r'^(\d[\d,.]*)\s*(tib|tb|ti|t|gib|gb|gi|g|mib|mb|mi|m|kib|kb|ki|k|bytes?|b)?$',
  caseSensitive: false,
);

final _plainNumberPattern = RegExp(r'^\d+(?:\.\d+)?$');
final _thousandsNumberPattern = RegExp(r'^\d{1,3}(?:,\d{3})+(?:\.\d+)?$');
final _commaDecimalPattern = RegExp(r'^\d+,\d{1,2}$');

final _whitespacePattern = RegExp(r'\s+');

final _trailingSizePattern = RegExp(
  r'(?:^|\s)(\d[\d,.]*(?:\s*(?:TiB|GiB|MiB|KiB|TB|GB|MB|KB|Ti|Gi|Mi|Ki|Bytes?|T|G|M|K|B))?)\s*$',
  caseSensitive: false,
);

const _blockTags = {
  'a',
  'br',
  'div',
  'hr',
  'li',
  'p',
  'table',
  'td',
  'th',
  'tr',
};

const _minBareByteSize = 10000;

int? parseFileSize(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;

  final match = _sizePattern.firstMatch(trimmed);
  if (match == null) return null;

  final rawNum = match.group(1)!;
  final unit = match.group(2)?.toLowerCase();
  final hasUnit = unit != null;

  final String numStr;
  if (_plainNumberPattern.hasMatch(rawNum)) {
    numStr = rawNum;
  } else if (_thousandsNumberPattern.hasMatch(rawNum)) {
    numStr = rawNum.replaceAll(',', '');
  } else if (hasUnit && _commaDecimalPattern.hasMatch(rawNum)) {
    numStr = rawNum.replaceFirst(',', '.');
  } else {
    return null;
  }

  final value = double.tryParse(numStr);
  if (value == null || !value.isFinite || value <= 0) return null;

  final double multiplier;
  switch (unit) {
    case null:
      // Unitless values must be integers >= 10000 to avoid years/resolutions/episode numbers
      if (numStr.contains('.') || value < _minBareByteSize) return null;
      multiplier = 1;
      break;
    case 'b':
    case 'byte':
    case 'bytes':
      multiplier = 1;
      break;
    case 'k':
    case 'ki':
    case 'kb':
    case 'kib':
      multiplier = 1024;
      break;
    case 'm':
    case 'mi':
    case 'mb':
    case 'mib':
      multiplier = 1024 * 1024;
      break;
    case 'g':
    case 'gi':
    case 'gb':
    case 'gib':
      multiplier = 1024 * 1024 * 1024;
      break;
    case 't':
    case 'ti':
    case 'tb':
    case 'tib':
      multiplier = 1024 * 1024 * 1024 * 1024;
      break;
    default:
      return null;
  }

  final bytes = (value * multiplier).round();
  return bytes > 0 ? bytes : null;
}

bool _containsElement(dom.Element ancestor, dom.Element target) {
  dom.Element? cur = target;
  while (cur != null) {
    if (identical(cur, ancestor)) return true;
    cur = cur.parent;
  }
  return false;
}

bool _isSingleItemContainer(dom.Element container, dom.Element link) {
  final targetHref = link.attributes['href'];
  for (final a in container.querySelectorAll('a[href]')) {
    if (identical(a, link)) continue;
    final href = a.attributes['href'];
    if (href != null && href.isNotEmpty && href != targetHref) {
      return false;
    }
  }
  return true;
}

int? _parseSizeElement(dom.Element el, {bool allowDataSort = false}) {
  final attrs = allowDataSort
      ? const ['data-size', 'data-bytes', 'data-sort']
      : const ['data-size', 'data-bytes'];
  for (final attr in attrs) {
    final val = el.attributes[attr];
    if (val != null) {
      final parsed = parseFileSize(val);
      if (parsed != null) return parsed;
    }
  }
  return parseFileSize(el.text);
}

bool _hasSizeClass(dom.Element el, {bool includeShortS = false}) {
  final cls = el.className.toLowerCase();
  if (cls.isEmpty) return false;
  if (cls.contains('size') || cls.contains('fb-s')) {
    return true;
  }
  if (includeShortS && cls.split(_whitespacePattern).contains('s')) {
    return true;
  }
  return false;
}

int? extractFileSizeFromLink(dom.Element link) {
  // Table row (h5ai, Apache HTMLTable, Nginx fancyindex, Caddy)
  dom.Element? tr;
  dom.Element? cur = link.parent;
  for (var i = 0; i < 4 && cur != null; i++) {
    if (cur.localName == 'tr') {
      tr = cur;
      break;
    }
    cur = cur.parent;
  }

  if (tr != null) {
    final cells = tr
        .querySelectorAll('td')
        .where((td) => !_containsElement(td, link))
        .toList();

    for (final td in cells) {
      if (_hasSizeClass(td, includeShortS: true)) {
        final size = _parseSizeElement(td, allowDataSort: true);
        if (size != null) return size;
      }
    }

    for (var i = cells.length - 1; i >= 0; i--) {
      final size = _parseSizeElement(cells[i], allowDataSort: false);
      if (size != null) return size;
    }
    return null;
  }

  // List / div row containers
  dom.Element? row;
  cur = link.parent;
  for (var i = 0; i < 3 && cur != null; i++) {
    final tag = cur.localName;
    if (tag == 'body' || tag == 'html' || tag == 'pre' || tag == 'table') {
      break;
    }
    if (tag == 'li' || tag == 'div' || tag == 'p') {
      if (_isSingleItemContainer(cur, link)) {
        row = cur;
      }
      break;
    }
    cur = cur.parent;
  }

  if (row != null) {
    for (final el in row.querySelectorAll('*')) {
      if (_containsElement(el, link)) continue;
      if (_hasSizeClass(el)) {
        final size = _parseSizeElement(el, allowDataSort: true);
        if (size != null) return size;
      }
    }
  }

  // Plain <pre> / inline text listings (Nginx autoindex, Apache default)
  final parent = link.parent;
  if (parent != null) {
    final nodes = parent.nodes;
    final startIdx = nodes.indexOf(link);
    if (startIdx >= 0) {
      final buf = StringBuffer();
      for (var i = startIdx + 1; i < nodes.length; i++) {
        final node = nodes[i];
        final String text;
        if (node is dom.Text) {
          text = node.text;
        } else if (node is dom.Element) {
          if (_blockTags.contains(node.localName)) break;
          text = node.text;
        } else {
          continue;
        }
        final nl = text.indexOf('\n');
        if (nl >= 0) {
          buf.write(text.substring(0, nl));
          break;
        }
        buf.write(text);
      }

      final line = buf.toString().trim();
      if (line.isNotEmpty) {
        final match = _trailingSizePattern.firstMatch(line);
        if (match != null) {
          return parseFileSize(match.group(1));
        }
      }
    }
  }

  return null;
}

String formatFileSize(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1023.5) {
    return '${kb.toStringAsFixed(0)} KB';
  }
  final mb = bytes / (1024 * 1024);
  if (mb < 99.95) {
    return '${mb.toStringAsFixed(1)} MB';
  }
  if (mb < 1023.5) {
    return '${mb.toStringAsFixed(0)} MB';
  }
  final gb = bytes / (1024 * 1024 * 1024);
  if (gb < 9.995) {
    return '${gb.toStringAsFixed(2)} GB';
  }
  if (gb < 1023.95) {
    return '${gb.toStringAsFixed(1)} GB';
  }
  final tb = bytes / (1024 * 1024 * 1024 * 1024);
  return '${tb.toStringAsFixed(2)} TB';
}
