import 'package:argus/core/constants.dart';
import 'package:material_ui/material_ui.dart';
import 'package:argus/data/database/app_database.dart';
import 'package:argus/features/sources/widgets/source_tile.dart';
import 'package:argus/features/settings/settings_screen.dart';
import 'package:argus/core/providers/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:argus/features/sources/widgets/source_form_dialog.dart';

class SourcesScreen extends ConsumerStatefulWidget {
  const SourcesScreen({super.key});

  @override
  ConsumerState<SourcesScreen> createState() => _SourcesScreenState();
}

class _SourcesScreenState extends ConsumerState<SourcesScreen> {
  @override
  Widget build(BuildContext context) {
    final sourcesAsync = ref.watch(sourcesProvider);
    final isWide = !context.isCompact;
    final isDesktop = context.isDesktop;
    final sources = sourcesAsync.asData?.value ?? const [];
    final isRefreshingAll = ref.watch(isRefreshingAllProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Sources'),
        actions: [
          if (sources.isNotEmpty) ...[
            if (isWide)
              OutlinedButton.icon(
                onPressed: isRefreshingAll
                    ? null
                    : () => _handleRefreshAll(sources),
                icon: isRefreshingAll
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.sync_rounded, size: 18),
                label: Text(isRefreshingAll ? 'Refreshing...' : 'Refresh All'),
              )
            else
              IconButton(
                key: ValueKey(isRefreshingAll),
                icon: isRefreshingAll
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.sync_rounded),
                tooltip: isRefreshingAll
                    ? 'Refreshing sources...'
                    : 'Refresh All Sources',
                onPressed: isRefreshingAll
                    ? null
                    : () => _handleRefreshAll(sources),
              ),
            const SizedBox(width: 8),
          ],
          if (isWide)
            FilledButton.icon(
              onPressed: () => _showAddDialog(context),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: const Text('Add Source'),
            )
          else
            IconButton(
              icon: const Icon(Icons.add_rounded),
              tooltip: 'Add Source',
              onPressed: () => _showAddDialog(context),
            ),
          if (!isDesktop) ...[
            const SizedBox(width: 4),
            IconButton(
              icon: const Icon(Icons.settings_rounded),
              tooltip: 'Settings',
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const SettingsScreen()),
              ),
            ),
          ],
          const SizedBox(width: 8),
        ],
      ),
      body: sourcesAsync.when(
        data: (sourcesList) {
          if (sourcesList.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.dns_rounded,
                    size: 64,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(height: 16),
                  const Text('No sources yet'),
                  const SizedBox(height: 8),
                  Text(
                    'Add an open directory URL to get started',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    onPressed: () => _showAddDialog(context),
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: const Text('Add Source'),
                  ),
                ],
              ),
            );
          }
          return RefreshIndicator(
            onRefresh: () => _handleRefreshAll(sourcesList),
            child: ListView.builder(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(16),
              itemCount: sourcesList.length,
              itemBuilder: (context, index) => SourceTile(
                key: ValueKey(sourcesList[index].id),
                source: sourcesList[index],
              ),
            ),
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('Error: $e')),
      ),
    );
  }

  Future<void> _handleRefreshAll(List<Source> sources) async {
    final isRunning = ref.read(isRefreshingAllProvider);
    if (isRunning || sources.isEmpty) return;

    final hasRecursive = sources.any((s) => s.maxDepth == kFullScrapeDepth);
    if (hasRecursive) {
      final recursiveSources = sources
          .where((s) => s.maxDepth == kFullScrapeDepth)
          .toList();
      final names = recursiveSources.map((s) => s.name).join(', ');
      final proceed = await showDialog<bool>(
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
          content: Text(
            'You are about to refresh ${sources.length} sources.\n\n'
            'The following source(s) are configured with Recursive scraping:\n'
            '• $names\n\n'
            'Recursive scraping inspects all folders deeply, which may take considerable time.\n\n'
            'Do you want to proceed?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Refresh All'),
            ),
          ],
        ),
      );
      if (proceed != true) return;
    }

    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text('Refreshing ${sources.length} sources...'),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
      ),
    );

    final result = await ref
        .read(isRefreshingAllProvider.notifier)
        .refreshAll(sources);

    if (!mounted) return;
    messenger.hideCurrentSnackBar();
    if (result.wasCancelled) {
      messenger.showSnackBar(
        const SnackBar(
          content: Text('Source refresh stopped.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } else {
      final added = result.totalAdded;
      final deleted = result.totalDeleted;
      final errors = result.errorCount;
      final String summary;
      if (errors > 0) {
        final changes = (added > 0 || deleted > 0)
            ? ' (+$added added, -$deleted removed)'
            : '';
        summary = 'Refreshed with $errors error(s)$changes.';
      } else if (added > 0 && deleted > 0) {
        summary = 'Refresh complete: +$added added, -$deleted removed.';
      } else if (added > 0) {
        summary = 'Refresh complete: +$added added.';
      } else if (deleted > 0) {
        summary = 'Refresh complete: -$deleted removed.';
      } else {
        summary = 'Refresh complete: Already up to date.';
      }

      messenger.showSnackBar(
        SnackBar(content: Text(summary), behavior: SnackBarBehavior.floating),
      );
    }
  }

  void _showAddDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) => SourceFormDialog(
        onSave: (name, url, maxDepth, autoScrape, requestDelayMs) async {
          final actions = ref.read(sourceActionsProvider);
          final result = await actions.addSource(
            name,
            url,
            maxDepth,
            autoScrape,
            requestDelayMs,
          );
          if (mounted) {
            ref.invalidate(sourcesProvider);
            ref.invalidate(mediaItemCountProvider);
          }
          return result;
        },
      ),
    );
  }
}
