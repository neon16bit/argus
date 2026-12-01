import 'dart:async';
import 'package:argus/core/constants.dart';
import 'package:argus/core/providers/providers.dart';
import 'package:argus/data/database/app_database.dart';
import 'package:argus/features/sources/widgets/confirm_clear_source_dialog.dart';
import 'package:argus/features/sources/widgets/source_form_dialog.dart';
import 'package:argus/features/sources/source_items_screen.dart';
import 'package:argus/theme/app_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class SourceTile extends ConsumerStatefulWidget {
  final Source source;
  final bool? initiallyExpanded;
  const SourceTile({super.key, required this.source, this.initiallyExpanded});

  @override
  ConsumerState<SourceTile> createState() => _SourceTileState();
}

class _SourceTileState extends ConsumerState<SourceTile> {
  Future<void> _pingSource() async {
    final source = widget.source;
    if (ref.read(pingingSourcesProvider).contains(source.id)) return;
    final messenger = ScaffoldMessenger.of(context);
    final actions = ref.read(sourceActionsProvider);
    final online = await actions.pingSource(source);
    if (mounted) {
      messenger.showSnackBar(
        SnackBar(
          content: Text('${source.name} is ${online ? "online" : "offline"}'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final source = widget.source;
    final folderCountAsync = ref.watch(
      indexedFoldersCountBySourceProvider(source.id),
    );
    final mediaItemsCountAsync = ref.watch(
      mediaItemsCountBySourceProvider(source.id),
    );
    final hasBeenScraped =
        ref.watch(
          scrapedSourcesProvider.select((s) => s.contains(source.id)),
        ) ||
        source.lastScraped != null;
    final isPinging = ref.watch(
      pingingSourcesProvider.select((s) => s.contains(source.id)),
    );
    final isNewlyAdded = ref.watch(
      newlyAddedSourcesProvider.select((s) => s.contains(source.id)),
    );
    final scrapeState = ref.watch(
      sourceScrapesProvider.select(
        (s) => s[source.id] ?? const SourceScrapeState(),
      ),
    );
    final isScraping = scrapeState.isScraping;
    final progress = scrapeState.progress;
    final isRefreshingAll = ref.watch(isRefreshingAllProvider);
    final isBusy = isRefreshingAll || isScraping;
    final shouldExpand = widget.initiallyExpanded ?? isNewlyAdded;
    final isWide = context.isMedium;

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ExpansionTile(
        key: PageStorageKey('source_${source.id}'),
        initiallyExpanded: shouldExpand,
        shape: const Border(),
        collapsedShape: const Border(),
        leading: Tooltip(
          key: ValueKey(isPinging),
          message: isPinging
              ? 'Checking online status...'
              : 'Tap to check online status (${source.isOnline ? "online" : "offline"})',
          child: InkWell(
            onTap: isPinging ? null : _pingSource,
            customBorder: const CircleBorder(),
            child: Padding(
              padding: const EdgeInsets.all(8.0),
              child: isPinging
                  ? _PulsingDot(color: Theme.of(context).colorScheme.tertiary)
                  : Icon(
                      Icons.circle,
                      size: 12,
                      color: source.isOnline
                          ? AppTheme.online
                          : Theme.of(context).colorScheme.error,
                    ),
            ),
          ),
        ),
        title: Text(source.name),
        subtitle: Text(
          isScraping ? (progress?.message ?? 'Scraping...') : source.baseUrl,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: isScraping ? Theme.of(context).colorScheme.primary : null,
          ),
        ),
        trailing: isScraping
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : null,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!hasBeenScraped)
                  Text(
                    'Not indexed yet, tap Scrape to get started',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.secondary,
                    ),
                  )
                else ...[
                  folderCountAsync.when(
                    data: (foldersCount) {
                      if (foldersCount > 0) {
                        return Text('$foldersCount folders indexed');
                      }
                      return mediaItemsCountAsync.when(
                        data: (itemsCount) => Text('$itemsCount items indexed'),
                        loading: () => const Text('Loading items...'),
                        error: (err, stack) => const Text('0 folders indexed'),
                      );
                    },
                    loading: () => const Text('Loading...'),
                    error: (e, st) => mediaItemsCountAsync.when(
                      data: (itemsCount) => Text('$itemsCount items indexed'),
                      loading: () => const Text('Loading items...'),
                      error: (err, stack) => const Text('0 folders indexed'),
                    ),
                  ),
                  if (source.lastScraped != null)
                    Tooltip(
                      message: _formatAbsoluteDate(source.lastScraped!),
                      child: Text(
                        'Last scraped: ${_formatRelativeTime(source.lastScraped!)}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                ],
                if (progress != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Theme.of(
                        context,
                      ).colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: Theme.of(context).colorScheme.outlineVariant,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            if (!progress.isDone)
                              const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            else if (progress.error != null)
                              Icon(
                                Icons.error_outline_rounded,
                                color: Theme.of(context).colorScheme.error,
                                size: 16,
                              )
                            else
                              Icon(
                                Icons.check_circle_rounded,
                                color: AppTheme.online,
                                size: 16,
                              ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                progress.message,
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                            if (progress.isDone)
                              InkWell(
                                onTap: () => ref
                                    .read(sourceScrapesProvider.notifier)
                                    .clearProgress(source.id),
                                borderRadius: BorderRadius.circular(12),
                                child: Padding(
                                  padding: const EdgeInsets.all(4.0),
                                  child: Icon(
                                    Icons.close_rounded,
                                    size: 16,
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        if (!progress.isDone) ...[
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              _StatChip(
                                Icons.language,
                                '${progress.urlsVisited} pages',
                              ),
                              const SizedBox(width: 8),
                              _StatChip(
                                Icons.queue,
                                '${progress.urlsQueued} queued',
                              ),
                              const SizedBox(width: 8),
                              _StatChip(
                                progress.isShallow
                                    ? Icons.folder_open_outlined
                                    : Icons.movie,
                                '${progress.filesFound} ${progress.isShallow ? "folders" : "files"}',
                              ),
                            ],
                          ),
                          if (progress.currentUrl != null) ...[
                            const SizedBox(height: 6),
                            Text(
                              progress.currentUrl!,
                              style: TextStyle(
                                fontSize: 10,
                                color: Theme.of(
                                  context,
                                ).colorScheme.onSurfaceVariant,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ],
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    if (isWide) ...[
                      OutlinedButton.icon(
                        onPressed: _pingSource,
                        icon: const Icon(Icons.wifi_find_rounded, size: 18),
                        label: const Text('Ping'),
                      ),
                      const SizedBox(width: 8),
                    ],
                    if (isScraping)
                      FilledButton.icon(
                        onPressed: () {
                          if (isRefreshingAll) {
                            ref.read(isRefreshingAllProvider.notifier).cancel();
                          }
                          ref
                              .read(sourceScrapesProvider.notifier)
                              .abort(source.id);
                        },
                        style: FilledButton.styleFrom(
                          backgroundColor: Theme.of(context).colorScheme.error,
                          foregroundColor: Theme.of(
                            context,
                          ).colorScheme.onError,
                        ),
                        icon: const Icon(Icons.cancel_rounded, size: 18),
                        label: const Text('Abort'),
                      )
                    else
                      FilledButton.icon(
                        onPressed: isRefreshingAll
                            ? null
                            : () => _startScrapeFlow(source),
                        icon: Icon(
                          hasBeenScraped
                              ? Icons.refresh_rounded
                              : Icons.downloading_outlined,
                          size: 18,
                        ),
                        label: Text(hasBeenScraped ? 'Refresh' : 'Scrape'),
                      ),
                    const Spacer(),
                    IconButton(
                      tooltip: 'Browse items',
                      icon: const Icon(Icons.folder_shared_outlined),
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (context) =>
                                SourceItemsScreen(source: source),
                          ),
                        );
                      },
                    ),
                    if (isWide) ...[
                      IconButton(
                        onPressed: isBusy
                            ? null
                            : () => _showEditDialog(source),
                        tooltip: 'Edit source',
                        icon: const Icon(Icons.edit_note_rounded),
                      ),
                      IconButton(
                        onPressed: isBusy ? null : () => _confirmClear(source),
                        icon: const Icon(Icons.delete_sweep_rounded),
                        tooltip: 'Clear indexed folders',
                      ),
                      IconButton(
                        onPressed: isBusy ? null : () => _confirmDelete(source),
                        icon: Icon(
                          Icons.delete_rounded,
                          color: isBusy
                              ? Theme.of(context).disabledColor
                              : Theme.of(context).colorScheme.error,
                        ),
                        tooltip: 'Delete source',
                      ),
                    ] else
                      PopupMenuButton<String>(
                        tooltip: 'More actions',
                        icon: const Icon(Icons.more_vert_rounded),
                        onSelected: (value) {
                          if (value == 'ping') {
                            _pingSource();
                          } else if (value == 'edit' && !isBusy) {
                            _showEditDialog(source);
                          } else if (value == 'clear' && !isBusy) {
                            _confirmClear(source);
                          } else if (value == 'delete' && !isBusy) {
                            _confirmDelete(source);
                          }
                        },
                        itemBuilder: (context) => [
                          const PopupMenuItem(
                            value: 'ping',
                            child: Row(
                              children: [
                                Icon(Icons.wifi_find_rounded, size: 20),
                                SizedBox(width: 8),
                                Text('Ping status'),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'edit',
                            enabled: !isBusy,
                            child: const Row(
                              children: [
                                Icon(Icons.edit_note_rounded, size: 20),
                                SizedBox(width: 8),
                                Text('Edit source'),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'clear',
                            enabled: !isBusy,
                            child: const Row(
                              children: [
                                Icon(Icons.delete_sweep_rounded, size: 20),
                                SizedBox(width: 8),
                                Text('Clear indexed folders'),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'delete',
                            enabled: !isBusy,
                            child: Row(
                              children: [
                                Icon(
                                  Icons.delete_forever_rounded,
                                  color: isBusy
                                      ? Theme.of(context).disabledColor
                                      : Theme.of(context).colorScheme.error,
                                  size: 20,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  'Delete source',
                                  style: TextStyle(
                                    color: isBusy
                                        ? Theme.of(context).disabledColor
                                        : Theme.of(context).colorScheme.error,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _confirmClear(Source source) {
    showConfirmClearSourceDialog(context, ref, source);
  }

  void _confirmDelete(Source source) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Source'),
        content: Text('Remove "${source.name}" and all its indexed items?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirm == true) {
      final actions = ref.read(sourceActionsProvider);
      await actions.deleteSource(source.id);
      if (mounted) {
        ref.invalidate(sourcesProvider);
        ref.invalidate(mediaItemCountProvider);
      }
    }
  }

  void _startScrapeFlow(Source source) async {
    final isRecursive = source.maxDepth == kFullScrapeDepth;
    if (isRecursive) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Row(
            children: [
              Icon(
                Icons.warning_amber_rounded,
                color: Theme.of(context).colorScheme.tertiary,
              ),
              const SizedBox(width: 8),
              const Text('Recursive Scrape Warning'),
            ],
          ),
          content: const Text(
            'This source is configured with a Recursive directory structure.\n\n'
            '• This will scrape all media files recursively, which can take considerable time and network requests.\n'
            '• The server may rate-limit or temporarily block your IP.\n'
            '• Grouping and show hierarchies may be less accurate depending on the server\'s directory layout.\n\n'
            'Do you want to proceed?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
                foregroundColor: Theme.of(context).colorScheme.onError,
              ),
              child: const Text('Proceed'),
            ),
          ],
        ),
      );
      if (confirm != true) return;
      if (!mounted) return;
    }
    ref.read(sourceScrapesProvider.notifier).startScrape(source);
  }

  void _showEditDialog(Source source) {
    showDialog(
      context: context,
      builder: (ctx) => SourceFormDialog(
        source: source,
        onSave: (name, url, maxDepth, autoScrape, requestDelayMs) async {
          final actions = ref.read(sourceActionsProvider);
          final warning = await actions.updateSource(
            source.id,
            name,
            url,
            maxDepth,
            autoScrape,
            requestDelayMs,
          );
          if (mounted) {
            ref.invalidate(sourcesProvider);
            ref.invalidate(mediaItemCountProvider);
            ref.invalidate(mediaItemsBySourceProvider(source.id));
            ref.invalidate(indexedFoldersCountBySourceProvider(source.id));
          }
          return warning;
        },
      ),
    );
  }

  String _formatRelativeTime(DateTime dt) {
    final now = DateTime.now();
    final difference = now.difference(dt);

    if (difference.isNegative || difference.inSeconds < 45) {
      return 'just a moment ago';
    } else if (difference.inMinutes < 60) {
      return '${difference.inMinutes}m ago';
    } else if (difference.inHours < 24) {
      return '${difference.inHours}h ago';
    } else if (difference.inDays < 7) {
      return '${difference.inDays}d ago';
    } else if (difference.inDays < 30) {
      final weeks = (difference.inDays / 7).floor();
      return '${weeks}w ago';
    } else if (difference.inDays < 365) {
      final months = (difference.inDays / 30).floor();
      return '${months}mo ago';
    } else {
      final years = (difference.inDays / 365).floor();
      return '${years}y ago';
    }
  }

  String _formatAbsoluteDate(DateTime dt) {
    return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')} '
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }
}

class _StatChip extends StatelessWidget {
  final IconData icon;
  final String label;
  const _StatChip(this.icon, this.label);

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14),
          const SizedBox(width: 4),
          Text(label, style: const TextStyle(fontSize: 12)),
        ],
      ),
    );
  }
}

class _PulsingDot extends StatefulWidget {
  final Color color;
  const _PulsingDot({required this.color});

  @override
  State<_PulsingDot> createState() => _PulsingDotState();
}

class _PulsingDotState extends State<_PulsingDot>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 600),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: Tween<double>(begin: 0.2, end: 1.0).animate(_controller),
      child: Icon(Icons.circle, size: 12, color: widget.color),
    );
  }
}
