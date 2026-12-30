// resolves a relative href against a base URL
Uri resolveUrl(Uri baseUrl, String href) {
  // decode HTML entities
  href = href.replaceAll('&amp;', '&');

  // handle already absolute URLs
  if (href.startsWith('http://') || href.startsWith('https://')) {
    return Uri.parse(href);
  }

  return baseUrl.resolve(href);
}

// returns true if href looks like a parent/navigation link that should be skipped during scraping
bool isNavigationLink(String href) {
  final lower = href.toLowerCase().trim();
  return lower.isEmpty ||
      lower == '../' ||
      lower == '..' ||
      lower == './' ||
      lower == '.' ||
      lower == '/' ||
      lower == '?' ||
      lower.startsWith('?') ||
      lower.startsWith('#') ||
      lower.startsWith('mailto:') ||
      lower.startsWith('javascript:') ||
      lower.startsWith('tel:') ||
      lower.startsWith('data:');
}

// returns true if the path looks like a directory listing (ends with /)
bool isDirectoryPath(String path) {
  return path.endsWith('/');
}

// Extracts the filename from a URL path, decoded
String filenameFromUrl(Uri url) {
  final segments = url.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) return '';
  return segments.last;
}

// Extracts the file extension from a filename (lowercase, no dot)
// returns null if no extension is found
String? extensionFromFilename(String filename) {
  final dotIndex = filename.lastIndexOf('.');
  if (dotIndex == -1 || dotIndex == filename.length - 1) return null;
  return filename.substring(dotIndex + 1).toLowerCase();
}

bool isSameDomain(Uri baseUrl, Uri targetUrl) {
  // extract the hosts and force lowercase
  String baseHost = baseUrl.host.toLowerCase();
  String targetHost = targetUrl.host.toLowerCase();

  // strip 'www.' so 'www.example.com' and 'example.com' are treated as identical
  if (baseHost.startsWith('www.')) baseHost = baseHost.substring(4);
  if (targetHost.startsWith('www.')) targetHost = targetHost.substring(4);

  // strict match
  return baseHost == targetHost;
}

// checks if targetUrl is a child/subpath of baseUrl
bool isSubpath(Uri baseUrl, Uri targetUrl) {
  if (!isSameDomain(baseUrl, targetUrl)) return false;

  final basePath = baseUrl.path;
  final targetPath = targetUrl.path;

  return targetPath.startsWith(basePath);
}

// checks if targetUri is equal to or nested inside directory dirUri
bool isUrlInDirectoryScope(Uri dirUri, Uri targetUri) {
  if (!isSameDomain(dirUri, targetUri)) return false;
  if (dirUri.port != targetUri.port) return false;

  final decodedDir = safeDecodeUri(dirUri.path);
  final dirPath = decodedDir.endsWith('/') ? decodedDir : '$decodedDir/';
  final targetPath = safeDecodeUri(targetUri.path);

  return targetPath.startsWith(dirPath) || '$targetPath/' == dirPath;
}

// returns true only if targetUrl sits under a directory page that actually
// loaded (succeededUris) and not under any directory page that failed (failedUris)
bool canDeleteMissingUrl(
  String targetUrl, {
  required Iterable<Uri> succeededUris,
  required Iterable<Uri> failedUris,
}) {
  final targetUri = Uri.tryParse(targetUrl);
  if (targetUri == null) return false;

  for (final failed in failedUris) {
    if (isUrlInDirectoryScope(failed, targetUri)) {
      return false;
    }
  }
  for (final succeeded in succeededUris) {
    if (isUrlInDirectoryScope(succeeded, targetUri)) {
      return true;
    }
  }
  return false;
}

bool isSystemFile(String filename) {
  final lower = filename.toLowerCase().trim();

  // matches for useless system files/folders
  const exactMatches = {
    'thumbs.db', // windows thumbnail cache
    'desktop.ini', // windows folder customization
    '.ds_store', // macOS folder metadata
    '@eadir', // synology NAS indexing folders
    '\$recycle.bin', // windows trash
  };

  if (exactMatches.contains(lower)) return true;

  // Prefix matches for variable system files
  if (lower.startsWith('._')) return true; // macOS AppleDouble files
  if (lower.startsWith('.trash')) return true; // trash directories
  if (lower.startsWith('.spotlight-')) return true; // macOS Spotlight indexing
  if (lower.startsWith('.fseventsd')) return true; // macOS filesystem events

  return false;
}

// checks if a folder is a subfolder we want to climb out of (season or special/extra content)
bool isFolderToClimb(String name) {
  if (isSeasonFolder(name)) return true;
  final clean = name.trim().toLowerCase();
  return RegExp(
    r'^(specials?|movies?|extras?|ovas?|nc|op-?ed|op|ed|s00?)$',
  ).hasMatch(clean);
}

// extracts the folder name from a file url
// climbs recursively out of season or special/extras folders
String extractShowFolder(Uri baseUri, Uri fileUri) {
  final segments = fileUri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.length < 2) return segments.lastOrNull ?? '';

  // step backwards through parents until we find a directory that isnt a season or special folder
  int idx = segments.length - 2;
  while (idx >= 0) {
    final folderName = segments[idx];
    if (!isFolderToClimb(folderName)) {
      return folderName;
    }
    idx--;
  }

  // fallback to immediate parent
  return segments[segments.length - 2];
}

final _seasonFolderStartPattern = RegExp(
  r'^(?:Season|S)[\s._-]*(\d{1,2})(?![a-zA-Z0-9])',
  caseSensitive: false,
);

// loose match for season folders
// matches: "Season 1", "Season-01", "Season_02", "S01", "S-01", "S1 1080p", "Season 2 BluRay", etc
bool isSeasonFolder(String name) =>
    _seasonFolderStartPattern.hasMatch(name.trim());

int? extractSeasonFromFolder(String name) {
  final match = _seasonFolderStartPattern.firstMatch(name.trim());
  if (match == null) return null;
  return int.tryParse(match.group(1)!);
}

// Decodes a full URI string
String safeDecodeUri(String? url) {
  if (url == null || url.isEmpty) return '';
  try {
    return Uri.decodeFull(url);
  } catch (_) {
    return url;
  }
}

// Decodes a URI component string
String safeDecodeUriComponent(String? component) {
  if (component == null || component.isEmpty) return '';
  try {
    return Uri.decodeComponent(component);
  } catch (_) {
    return component;
  }
}
