import 'dart:async';
import 'dart:collection';

import 'package:argus/core/providers/database_providers.dart';
import 'package:argus/core/utils/source_session_manager.dart';
import 'package:argus/data/database/app_database.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

final _contentRangeTotalPattern = RegExp(
  r'^bytes\s+\d+-\d+/(\d+)$',
  caseSensitive: false,
);

class FileSizeProbeService {
  static const int _maxCacheEntries = 2000;

  final AppDatabase _db;
  final http.Client _client;
  final int _maxConcurrent;
  final Duration _timeout;
  final Duration _flushDelay;
  final Duration _retryCooldown;
  final DateTime Function() _now;
  final Future<Map<String, String>> Function(String url) _headersForUrl;

  final LinkedHashMap<String, int> _resolvedSizes =
      LinkedHashMap<String, int>();
  final LinkedHashSet<String> _unsupportedUrls = LinkedHashSet<String>();
  final LinkedHashMap<String, DateTime> _failedUntil =
      LinkedHashMap<String, DateTime>();
  final Set<int> _inFlightWriteIds = {};
  final Map<String, Future<int?>> _inFlight = {};
  final Map<String, Set<int>> _pendingItemIdsByUrl = {};
  final Map<int, int> _pendingWrites = {};

  int _active = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();
  Timer? _flushTimer;
  Future<void>? _microtaskFlushFuture;
  Future<void> _flushChain = Future.value();
  bool _disposed = false;

  FileSizeProbeService({
    required this._db,
    required this._client,
    int maxConcurrent = 3,
    this._timeout = const Duration(seconds: 5),
    this._flushDelay = const Duration(milliseconds: 350),
    this._retryCooldown = const Duration(seconds: 60),
    DateTime Function()? now,
    Future<Map<String, String>> Function(String url)? headersForUrl,
  }) : _maxConcurrent = maxConcurrent > 0 ? maxConcurrent : 1,
       _now = now ?? DateTime.now,
       _headersForUrl = headersForUrl ?? SourceSessionManager.getHeadersForUrl;

  static void _putBounded<K, V>(LinkedHashMap<K, V> map, K key, V value) {
    map.remove(key);
    map[key] = value;
    while (map.length > _maxCacheEntries) {
      map.remove(map.keys.first);
    }
  }

  static void _addBoundedSet(LinkedHashSet<String> set, String key) {
    set.remove(key);
    set.add(key);
    while (set.length > _maxCacheEntries) {
      set.remove(set.first);
    }
  }

  Future<int?> probeIfNeeded({required int itemId, required String url}) {
    if (_disposed) return Future.value(null);

    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return Future.value(null);
    }

    if (_resolvedSizes.containsKey(url)) {
      final size = _resolvedSizes.remove(url)!;
      _resolvedSizes[url] = size;
      if (!_inFlightWriteIds.contains(itemId)) {
        _inFlightWriteIds.add(itemId);
        _pendingWrites[itemId] = size;
        return _scheduleMicrotaskFlush().then((_) => size);
      }
      return (_microtaskFlushFuture ?? _flushChain).then((_) => size);
    }

    final existing = _inFlight[url];
    if (existing != null) {
      _pendingItemIdsByUrl.putIfAbsent(url, () => <int>{}).add(itemId);
      return existing;
    }

    if (_unsupportedUrls.contains(url)) {
      return Future.value(null);
    }

    final failedUntil = _failedUntil[url];
    if (failedUntil != null) {
      if (_now().isBefore(failedUntil)) {
        return Future.value(null);
      }
      _failedUntil.remove(url);
    }

    _pendingItemIdsByUrl.putIfAbsent(url, () => <int>{}).add(itemId);
    final future = _probe(uri, url);
    _inFlight[url] = future;
    future.whenComplete(() => _inFlight.remove(url));
    return future;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _flushTimer?.cancel();
    _flushTimer = null;
    _pendingWrites.clear();
    _pendingItemIdsByUrl.clear();
    _inFlightWriteIds.clear();
    _client.close();
  }

  void _markUnsupported(String url) {
    _failedUntil.remove(url);
    _addBoundedSet(_unsupportedUrls, url);
  }

  void _markTransientFailure(String url) {
    _putBounded(_failedUntil, url, _now().add(_retryCooldown));
  }

  Future<void> _scheduleMicrotaskFlush() {
    return _microtaskFlushFuture ??= Future.microtask(() {
      _microtaskFlushFuture = null;
      return _flushPendingWrites();
    });
  }

  Future<void> _flushPendingWrites() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_disposed || _pendingWrites.isEmpty) return _flushChain;

    final batch = Map<int, int>.from(_pendingWrites);
    _pendingWrites.clear();
    _flushChain = _flushChain.then((_) async {
      try {
        if (_disposed) return;
        await _db.updateMediaItemFileSizes(batch);
      } catch (_) {
        // Released below so future probes can retry writing
      } finally {
        for (final id in batch.keys) {
          if (!_pendingWrites.containsKey(id)) {
            _inFlightWriteIds.remove(id);
          }
        }
      }
    });
    return _flushChain;
  }

  Future<void> _acquireSlot() async {
    if (_active < _maxConcurrent) {
      _active++;
      return;
    }
    final completer = Completer<void>();
    _waiters.addLast(completer);
    await completer.future;
  }

  void _releaseSlot() {
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete();
    } else if (_active > 0) {
      _active--;
    }
  }

  String? _headerValue(Map<String, String> headers, String name) {
    final direct = headers[name];
    if (direct != null) return direct;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == name) {
        return entry.value;
      }
    }
    return null;
  }

  int? _parseContentLength(Map<String, String> headers) {
    final raw = _headerValue(headers, 'content-length');
    if (raw == null) return null;
    final size = int.tryParse(raw.trim());
    return size != null && size > 0 ? size : null;
  }

  int? _parseContentRangeTotal(Map<String, String> headers) {
    final raw = _headerValue(headers, 'content-range');
    if (raw == null) return null;
    final match = _contentRangeTotalPattern.firstMatch(raw.trim());
    if (match == null) return null;
    final size = int.tryParse(match.group(1)!);
    return size != null && size > 0 ? size : null;
  }

  Future<int?> _probeWithRange(
    Uri uri,
    String url,
    Map<String, String> headers,
  ) async {
    http.StreamedResponse? streamed;
    var abandoned = false;
    var streamCancelled = false;
    void cancelStream(http.StreamedResponse res) {
      if (streamCancelled) return;
      streamCancelled = true;
      unawaited(res.stream.listen((_) {}, onError: (_) {}).cancel());
    }

    try {
      final request = http.Request('GET', uri)
        ..headers.addAll(headers)
        ..headers['Range'] = 'bytes=0-0';
      final sendFuture = _client.send(request).then((res) {
        if (abandoned || _disposed) {
          cancelStream(res);
        }
        return res;
      });
      streamed = await sendFuture.timeout(
        _timeout,
        onTimeout: () {
          abandoned = true;
          throw TimeoutException('Range probe timed out', _timeout);
        },
      );
      if (_disposed) return null;

      final status = streamed.statusCode;
      if (status == 206) {
        final total = _parseContentRangeTotal(streamed.headers);
        if (total != null) return total;
        _markUnsupported(url);
        return null;
      }
      if (status >= 200 && status < 300) {
        final length = _parseContentLength(streamed.headers);
        if (length != null) return length;
        _markUnsupported(url);
        return null;
      }
      if (status == 405 || status == 501 || status == 416) {
        _markUnsupported(url);
        return null;
      }
      _markTransientFailure(url);
      return null;
    } catch (_) {
      if (!_disposed) {
        _markTransientFailure(url);
      }
      return null;
    } finally {
      if (streamed != null) {
        cancelStream(streamed);
      }
    }
  }

  Future<int?> _probe(Uri uri, String url) async {
    await _acquireSlot();
    int? resolvedSize;
    try {
      if (_disposed) return null;

      final headers = Map<String, String>.from(await _headersForUrl(url));
      if (_disposed) return null;
      if (_headerValue(headers, 'accept-encoding') == null) {
        headers['Accept-Encoding'] = 'identity';
      }

      final response = await _client
          .head(uri, headers: headers)
          .timeout(_timeout);
      if (_disposed) return null;
      final status = response.statusCode;

      if (status >= 200 && status < 300) {
        final headLength = _parseContentLength(response.headers);
        resolvedSize = headLength ?? await _probeWithRange(uri, url, headers);
      } else if (status == 405 || status == 501) {
        resolvedSize = await _probeWithRange(uri, url, headers);
      } else {
        _markTransientFailure(url);
      }

      if (_disposed) return null;

      if (resolvedSize != null && resolvedSize > 0) {
        _putBounded(_resolvedSizes, url, resolvedSize);
        _failedUntil.remove(url);
        _unsupportedUrls.remove(url);
        final itemIds = _pendingItemIdsByUrl.remove(url) ?? const <int>{};
        for (final id in itemIds) {
          if (_inFlightWriteIds.add(id)) {
            _pendingWrites[id] = resolvedSize;
          }
        }
        return resolvedSize;
      }

      _pendingItemIdsByUrl.remove(url);
      return null;
    } catch (_) {
      _pendingItemIdsByUrl.remove(url);
      if (!_disposed) {
        _markTransientFailure(url);
      }
      return null;
    } finally {
      _releaseSlot();
      if (!_disposed) {
        if (_active == 0 && _waiters.isEmpty) {
          await _flushPendingWrites();
        } else if (_pendingWrites.isNotEmpty) {
          _flushTimer ??= Timer(
            _flushDelay,
            () => unawaited(_flushPendingWrites()),
          );
        }
      }
    }
  }
}

final fileSizeProbeProvider = Provider<FileSizeProbeService>((ref) {
  final db = ref.watch(databaseProvider);
  final client = http.Client();
  final service = FileSizeProbeService(db: db, client: client);
  ref.onDispose(service.dispose);
  return service;
});
