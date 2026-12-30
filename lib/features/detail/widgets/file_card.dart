import 'package:argus/core/providers/providers.dart';
import 'package:argus/core/utils/audio_tag_helper.dart';
import 'package:argus/core/utils/file_size_utils.dart';
import 'package:argus/core/utils/player_launcher.dart';
import 'package:argus/data/database/app_database.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

bool _isItemDub(MediaItem item, Map<String, bool?> dubOverrides) {
  bool? itemOverride;
  final lowerUrl = item.directUrl.toLowerCase();
  for (final entry in dubOverrides.entries) {
    if (entry.value != null && lowerUrl.contains(entry.key.toLowerCase())) {
      itemOverride = entry.value;
      break;
    }
  }
  return AudioTagHelper.isDub(item.directUrl, override: itemOverride) ||
      (itemOverride == null && AudioTagHelper.isDub(item.rawName));
}

WatchHistoryData? _matchWatchHistory(
  List<WatchHistoryData> historyList,
  List<MediaItem> group,
) {
  if (group.isEmpty || historyList.isEmpty) return null;
  final item = group.first;
  for (final w in historyList) {
    if (item.season != null && item.episode != null) {
      if (w.season == item.season && w.episode == item.episode) {
        return w;
      }
    } else if (group.any((g) => g.directUrl == w.streamUrl)) {
      return w;
    }
  }
  return null;
}

class _FileSizeSnapshot {
  final Map<int, int?> sizes;

  const _FileSizeSnapshot(this.sizes);

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _FileSizeSnapshot || other.sizes.length != sizes.length) {
      return false;
    }
    for (final entry in sizes.entries) {
      if (!other.sizes.containsKey(entry.key) ||
          other.sizes[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAllUnordered(
    sizes.entries.map((e) => Object.hash(e.key, e.value)),
  );
}

class FileCard extends ConsumerStatefulWidget {
  final List<MediaItem> group;
  final String? preferredFolderUrl;

  const FileCard({super.key, required this.group, this.preferredFolderUrl});

  @override
  ConsumerState<FileCard> createState() => _FileCardState();
}

class _FileCardState extends ConsumerState<FileCard> {
  @override
  void initState() {
    super.initState();
    _maybeProbeFileSize();
  }

  @override
  void didUpdateWidget(covariant FileCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldShowSingle =
        oldWidget.group.length == 1 || oldWidget.preferredFolderUrl != null;
    final newShowSingle =
        widget.group.length == 1 || widget.preferredFolderUrl != null;
    final oldItem = oldWidget.group.isNotEmpty ? oldWidget.group.first : null;
    final newItem = widget.group.isNotEmpty ? widget.group.first : null;
    if (oldShowSingle != newShowSingle ||
        oldItem?.id != newItem?.id ||
        oldItem?.fileSize != newItem?.fileSize) {
      _maybeProbeFileSize();
    }
  }

  void _maybeProbeFileSize() {
    if (widget.group.isEmpty) return;
    final showSingle =
        widget.group.length == 1 || widget.preferredFolderUrl != null;
    if (!showSingle) return;
    final item = widget.group.first;
    if (item.fileSize != null) return;
    ref
        .read(fileSizeProbeProvider)
        .probeIfNeeded(itemId: item.id, url: item.directUrl);
  }

  @override
  Widget build(BuildContext context) {
    final group = widget.group;
    if (group.isEmpty) return const SizedBox.shrink();

    final item = group.first;
    final isMulti = group.length > 1;
    final hasPreference = widget.preferredFolderUrl != null;
    final showSingle = !isMulti || hasPreference;

    final String? epName;
    if (item.episode != null) {
      final episodeNames = ref
          .watch(episodeNamesProvider(item.groupTitle))
          .value;
      if (episodeNames != null && episodeNames.isNotEmpty) {
        final absoluteIndex = ref.watch(
          absoluteEpisodeIndexProvider(item.groupTitle),
        );
        epName = resolveEpisodeName(
          episodeNames: episodeNames,
          absoluteIndex: absoluteIndex,
          season: item.season,
          episode: item.episode,
        );
      } else {
        epName = null;
      }
    } else {
      epName = null;
    }

    final titleStr = item.episode != null
        ? (epName != null
              ? 'Episode ${item.episode}: $epName'
              : 'Episode ${item.episode}')
        : item.rawName;
    final subtitleStr = showSingle
        ? item.rawName
        : 'Multiple versions available (${group.length})';

    final showDubBadge =
        showSingle &&
        ref.watch(dubOverrideProvider.select((m) => _isItemDub(item, m)));
    final itemFileSize = item.fileSize;
    final showItemFileSize = showSingle && itemFileSize != null;

    final history = ref.watch(
      showWatchHistoryProvider(
        item.groupTitle,
      ).select((v) => _matchWatchHistory(v.value ?? const [], group)),
    );

    final isWatched = history?.isCompleted ?? false;
    final hasProgress =
        history != null &&
        !isWatched &&
        history.durationMs > 0 &&
        history.positionMs > 0;
    final progressPercent = hasProgress
        ? (history.positionMs / history.durationMs).clamp(0.0, 1.0)
        : 0.0;

    void openSheet() {
      _showPlayOptionsBottomSheet(context, titleStr, group);
    }

    final colorScheme = Theme.of(context).colorScheme;

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            onSecondaryTap: openSheet,
            child: ListTile(
              dense: true,
              leading: Icon(
                isWatched
                    ? Icons.check_circle_rounded
                    : (showSingle
                          ? Icons.play_circle_rounded
                          : Icons.video_library_rounded),
                color: colorScheme.primary,
              ),
              title: Text(
                titleStr,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: isWatched ? FontWeight.normal : FontWeight.w600,
                  color: isWatched
                      ? colorScheme.onSurface.withValues(alpha: 0.7)
                      : null,
                ),
              ),
              subtitle: Row(
                children: [
                  if (showDubBadge) ...[
                    const DubBadge(),
                    const SizedBox(width: 6),
                  ],
                  if (showItemFileSize) ...[
                    Text(
                      formatFileSize(itemFileSize),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                    Text(
                      ' • ',
                      style: TextStyle(
                        fontSize: 11,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  Flexible(
                    child: Text(
                      subtitleStr,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11),
                    ),
                  ),
                ],
              ),
              trailing: IconButton(
                icon: Icon(
                  isWatched
                      ? Icons.check_circle_rounded
                      : Icons.check_circle_outline_rounded,
                  color: isWatched
                      ? colorScheme.primary
                      : colorScheme.onSurfaceVariant,
                  size: 20,
                ),
                tooltip: isWatched ? 'Mark as unwatched' : 'Mark as watched',
                onPressed: () {
                  final db = ref.read(databaseProvider);
                  final historyList =
                      ref
                          .read(showWatchHistoryProvider(item.groupTitle))
                          .value ??
                      const <WatchHistoryData>[];
                  _handleCheckmarkTap(
                    context,
                    db,
                    item,
                    isWatched,
                    historyList,
                  );
                },
              ),
              onTap: () {
                if (showSingle) {
                  PlayerLauncher.playMedia(
                    context,
                    ref,
                    url: item.directUrl,
                    title: epName != null
                        ? 'Episode ${item.episode}: $epName'
                        : item.cleanTitle,
                    groupTitle: item.groupTitle,
                    season: item.season,
                    episode: item.episode,
                    mediaItemId: item.id,
                  );
                } else {
                  openSheet();
                }
              },
              onLongPress: openSheet,
            ),
          ),
          if (hasProgress)
            LinearProgressIndicator(
              value: progressPercent,
              minHeight: 2.5,
              backgroundColor: Colors.transparent,
              valueColor: AlwaysStoppedAnimation<Color>(colorScheme.primary),
            ),
        ],
      ),
    );
  }

  Future<void> _handleCheckmarkTap(
    BuildContext context,
    AppDatabase db,
    MediaItem item,
    bool isWatched,
    List<WatchHistoryData> historyList,
  ) async {
    if (isWatched) {
      db.markEpisodeWatched(
        groupTitle: item.groupTitle,
        season: item.season,
        episode: item.episode,
        streamUrl: item.directUrl,
        rawName: item.rawName,
        isWatched: false,
      );
      return;
    }

    final epNum = item.episode;
    bool hasUnwatchedPrevious = false;
    if (epNum != null && epNum > 1) {
      for (int i = 1; i < epNum; i++) {
        final isPrevCompleted = historyList.any(
          (w) => w.season == item.season && w.episode == i && w.isCompleted,
        );
        if (!isPrevCompleted) {
          hasUnwatchedPrevious = true;
          break;
        }
      }
    }

    if (!hasUnwatchedPrevious || epNum == null || epNum <= 1) {
      db.markEpisodeWatched(
        groupTitle: item.groupTitle,
        season: item.season,
        episode: item.episode,
        streamUrl: item.directUrl,
        rawName: item.rawName,
        isWatched: true,
      );
      return;
    }

    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Mark previous episodes?'),
        content: const Text(
          'Previous episodes are currently unwatched. Would you like to mark all previous episodes as watched as well?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'single'),
            child: Text('Only Episode $epNum'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'all'),
            child: const Text('Mark all previous episodes'),
          ),
        ],
      ),
    );

    if (result == 'all') {
      await db.markEpisodesUpToWatched(
        groupTitle: item.groupTitle,
        season: item.season,
        episodeNumber: epNum,
        isWatched: true,
      );
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Marked previous episodes as watched'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } else if (result == 'single') {
      await db.markEpisodeWatched(
        groupTitle: item.groupTitle,
        season: item.season,
        episode: item.episode,
        streamUrl: item.directUrl,
        rawName: item.rawName,
        isWatched: true,
      );
    }
  }

  void _showPlayOptionsBottomSheet(
    BuildContext context,
    String title,
    List<MediaItem> items,
  ) {
    final firstItem = items.first;
    final targetIds = {for (final it in items) it.id};
    final probeService = ref.read(fileSizeProbeProvider);
    for (final it in items) {
      if (it.fileSize == null) {
        probeService.probeIfNeeded(itemId: it.id, url: it.directUrl);
      }
    }

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => Consumer(
        builder: (ctx, sheetRef, _) {
          final liveSizes = sheetRef.watch(
            showItemsProvider(firstItem.groupTitle).select((v) {
              final list = v.value;
              if (list == null) return const _FileSizeSnapshot({});
              return _FileSizeSnapshot({
                for (final m in list)
                  if (targetIds.contains(m.id)) m.id: m.fileSize,
              });
            }),
          );
          final sheetIsWatched = sheetRef.watch(
            showWatchHistoryProvider(firstItem.groupTitle).select(
              (v) =>
                  _matchWatchHistory(v.value ?? const [], items)?.isCompleted ??
                  false,
            ),
          );
          final dubOverrides = sheetRef.watch(dubOverrideProvider);
          final useExternal = sheetRef
              .watch(settingsProvider)
              .useExternalPlayer;
          final rootContext = Navigator.of(ctx, rootNavigator: true).context;

          void launchItem(MediaItem item, {required bool external}) {
            final actionContext = context.mounted ? context : rootContext;
            final db = external ? sheetRef.read(databaseProvider) : null;
            Navigator.pop(ctx);
            if (external) {
              PlayerLauncher.launchExternalPlayerWithDb(
                actionContext,
                db!,
                url: item.directUrl,
                title: item.cleanTitle,
                groupTitle: item.groupTitle,
                season: item.season,
                episode: item.episode,
                mediaItemId: item.id,
              );
            } else {
              PlayerLauncher.playInApp(
                actionContext,
                url: item.directUrl,
                title: item.cleanTitle,
                groupTitle: item.groupTitle,
                season: item.season,
                episode: item.episode,
                mediaItemId: item.id,
              );
            }
          }

          return Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Play: $title',
                        style: Theme.of(ctx).textTheme.titleLarge,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    TextButton.icon(
                      icon: Icon(
                        sheetIsWatched
                            ? Icons.check_circle_rounded
                            : Icons.check_circle_outline_rounded,
                        size: 18,
                      ),
                      label: Text(sheetIsWatched ? 'Watched' : 'Mark Watched'),
                      onPressed: () {
                        final actionContext = context.mounted
                            ? context
                            : rootContext;
                        final db = sheetRef.read(databaseProvider);
                        final historyList =
                            sheetRef
                                .read(
                                  showWatchHistoryProvider(
                                    firstItem.groupTitle,
                                  ),
                                )
                                .value ??
                            const <WatchHistoryData>[];
                        Navigator.pop(ctx);
                        _handleCheckmarkTap(
                          actionContext,
                          db,
                          firstItem,
                          sheetIsWatched,
                          historyList,
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: items.map<Widget>((item) {
                        final isItemDub = _isItemDub(item, dubOverrides);
                        final host = Uri.tryParse(item.directUrl)?.host ?? '';
                        final size = liveSizes.sizes[item.id] ?? item.fileSize;
                        final subtitleText = size != null
                            ? '$host • ${formatFileSize(size)}'
                            : host;
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.play_arrow_rounded),
                          title: Text(
                            item.rawName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  subtitleText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (isItemDub) ...[
                                const SizedBox(width: 8),
                                const DubBadge(),
                              ],
                            ],
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: const Icon(Icons.copy_rounded),
                                tooltip: 'Copy URL',
                                onPressed: () {
                                  final messenger = ScaffoldMessenger.of(
                                    context.mounted ? context : rootContext,
                                  );
                                  Navigator.pop(ctx);
                                  Clipboard.setData(
                                    ClipboardData(text: item.directUrl),
                                  );
                                  messenger.showSnackBar(
                                    const SnackBar(
                                      content: Text('URL copied to clipboard'),
                                    ),
                                  );
                                },
                              ),
                              IconButton(
                                icon: Icon(
                                  useExternal
                                      ? Icons.smart_display_outlined
                                      : Icons.open_in_new_rounded,
                                ),
                                tooltip: useExternal
                                    ? 'Play in App'
                                    : 'Open in External Player',
                                onPressed: () =>
                                    launchItem(item, external: !useExternal),
                              ),
                            ],
                          ),
                          onTap: () => launchItem(item, external: useExternal),
                        );
                      }).toList(),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
