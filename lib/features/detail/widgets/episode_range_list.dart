import 'dart:ui';

import 'package:argus/core/providers/providers.dart';
import 'package:argus/data/database/app_database.dart';
import 'package:argus/features/detail/widgets/file_card.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

const int kEpisodeRangeChunkSize = 100;

final _episodePrefixPattern = RegExp(r'^(?:#|ep\.?\s*|episode\s*)');
final _digitsOnlyPattern = RegExp(r'^\d+$');

class EpisodeRangeChunk {
  final int startIndex;
  final int endIndex;
  final String label;

  const EpisodeRangeChunk({
    required this.startIndex,
    required this.endIndex,
    required this.label,
  });
}

List<EpisodeRangeChunk> buildEpisodeRangeChunks(
  List<List<MediaItem>> groups, {
  int chunkSize = kEpisodeRangeChunkSize,
}) {
  if (groups.length <= chunkSize) return const [];

  final hasAnyNumbered = groups.any((g) => g.first.episode != null);
  if (!hasAnyNumbered) {
    final chunks = <EpisodeRangeChunk>[];
    for (var start = 0; start < groups.length; start += chunkSize) {
      final end = (start + chunkSize).clamp(0, groups.length);
      chunks.add(
        EpisodeRangeChunk(
          startIndex: start,
          endIndex: end,
          label: '${start + 1}–$end',
        ),
      );
    }
    return chunks;
  }

  final slices = <({int bucket, int startIndex, int endIndex, int? lastEp})>[];
  int? currentBucket;
  var sliceStart = 0;
  int? sliceLastEp;

  for (var i = 0; i < groups.length; i++) {
    final ep = groups[i].first.episode;
    final bucket = ep == null ? -1 : (ep <= 1 ? 0 : (ep - 1) ~/ chunkSize);
    if (currentBucket == null) {
      currentBucket = bucket;
      sliceStart = i;
      sliceLastEp = ep;
    } else if (bucket != currentBucket) {
      slices.add((
        bucket: currentBucket,
        startIndex: sliceStart,
        endIndex: i,
        lastEp: sliceLastEp,
      ));
      currentBucket = bucket;
      sliceStart = i;
      sliceLastEp = ep;
    } else if (ep != null) {
      sliceLastEp = ep;
    }
  }
  if (currentBucket != null) {
    slices.add((
      bucket: currentBucket,
      startIndex: sliceStart,
      endIndex: groups.length,
      lastEp: sliceLastEp,
    ));
  }

  if (slices.length <= 1) return const [];

  final lastNumberedIndex = slices.lastIndexWhere((s) => s.bucket != -1);
  final chunks = <EpisodeRangeChunk>[];
  for (var i = 0; i < slices.length; i++) {
    final slice = slices[i];
    final String label;
    if (slice.bucket == -1) {
      label = 'Other';
    } else {
      final rangeStart = slice.bucket * chunkSize + 1;
      final rangeEnd = (slice.bucket + 1) * chunkSize;
      final actualEnd =
          (i == lastNumberedIndex &&
              slice.lastEp != null &&
              slice.lastEp! < rangeEnd)
          ? slice.lastEp!
          : rangeEnd;
      label = rangeStart >= actualEnd ? '$actualEnd' : '$rangeStart–$actualEnd';
    }
    chunks.add(
      EpisodeRangeChunk(
        startIndex: slice.startIndex,
        endIndex: slice.endIndex,
        label: label,
      ),
    );
  }
  return chunks;
}

int findInitialEpisodeRangeIndex({
  required List<List<MediaItem>> groups,
  required List<EpisodeRangeChunk> chunks,
  required List<WatchHistoryData> watchHistory,
  required int? season,
}) {
  if (chunks.isEmpty || watchHistory.isEmpty) return 0;

  WatchHistoryData? latest;
  for (final entry in watchHistory) {
    if (entry.season != season) continue;
    if (latest == null || entry.lastWatchedAt.isAfter(latest.lastWatchedAt)) {
      latest = entry;
    }
  }
  if (latest == null) return 0;

  var matchIdx = -1;
  if (latest.episode != null) {
    matchIdx = groups.indexWhere((g) => g.first.episode == latest!.episode);
  }
  if (matchIdx < 0) {
    matchIdx = groups.indexWhere(
      (g) => g.any((item) => item.directUrl == latest!.streamUrl),
    );
  }
  if (matchIdx < 0) return 0;

  if (latest.isCompleted && matchIdx + 1 < groups.length) {
    matchIdx++;
  }

  final chunkIdx = chunks.indexWhere(
    (c) => matchIdx >= c.startIndex && matchIdx < c.endIndex,
  );
  return chunkIdx >= 0 ? chunkIdx : 0;
}

List<List<MediaItem>> filterEpisodeGroups({
  required List<List<MediaItem>> groups,
  required String query,
  required Map<(int, int), String> episodeNames,
  required AbsoluteEpisodeIndex absoluteIndex,
}) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return groups;

  final numQuery = q.replaceFirst(_episodePrefixPattern, '');
  final isPureNumber = _digitsOnlyPattern.hasMatch(numQuery);

  return groups.where((group) {
    final first = group.first;
    final ep = first.episode;
    final season = first.season;

    if (ep != null) {
      final epStr = ep.toString();
      if ((isPureNumber && epStr == numQuery) || epStr.contains(q)) {
        return true;
      }
    }

    if (episodeNames.isNotEmpty && ep != null) {
      final title = resolveEpisodeName(
        episodeNames: episodeNames,
        absoluteIndex: absoluteIndex,
        season: season,
        episode: ep,
      );
      if (title != null && title.toLowerCase().contains(q)) {
        return true;
      }
    }

    return group.any((item) => item.rawName.toLowerCase().contains(q));
  }).toList();
}

mixin _EpisodeRangeStateMixin<T extends ConsumerStatefulWidget>
    on ConsumerState<T> {
  int? _userSelectedRangeIndex;
  bool _showFilter = false;
  String _filterQuery = '';
  bool _hasAutoScrolledChips = false;
  String? _lastGroupTitle;
  int? _lastSeason;
  late List<EpisodeRangeChunk> _chunks;
  final TextEditingController _filterController = TextEditingController();
  final ScrollController _chipScrollController = ScrollController();

  String get _groupTitle;
  int? get _season;
  List<List<MediaItem>> get _groups;
  String? get _preferredFolderUrl;
  double get _maxContentWidth;

  @override
  void initState() {
    super.initState();
    _lastGroupTitle = _groupTitle;
    _lastSeason = _season;
    _chunks = buildEpisodeRangeChunks(_groups);
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    _chunks = buildEpisodeRangeChunks(_groups);
    if (_groupTitle != _lastGroupTitle || _season != _lastSeason) {
      _lastGroupTitle = _groupTitle;
      _lastSeason = _season;
      _userSelectedRangeIndex = null;
      _hasAutoScrolledChips = false;
      _showFilter = false;
      _filterQuery = '';
      _filterController.clear();
      return;
    }
    if (_userSelectedRangeIndex != null &&
        _userSelectedRangeIndex! >= _chunks.length) {
      _userSelectedRangeIndex = _chunks.isEmpty ? null : _chunks.length - 1;
    }
  }

  @override
  void dispose() {
    _filterController.dispose();
    _chipScrollController.dispose();
    super.dispose();
  }

  void _selectRange(int index) {
    setState(() {
      _userSelectedRangeIndex = index;
      _filterQuery = '';
      _filterController.clear();
    });
  }

  void _toggleFilter() {
    setState(() {
      if (_showFilter || _filterQuery.isNotEmpty) {
        _showFilter = false;
        _filterQuery = '';
        _filterController.clear();
      } else {
        _showFilter = true;
      }
    });
  }

  ({
    List<EpisodeRangeChunk> chunks,
    int activeRangeIndex,
    bool isFiltering,
    List<List<MediaItem>> visibleGroups,
  })
  _computeViewData() {
    final chunks = _chunks;
    if (chunks.isEmpty) {
      return (
        chunks: chunks,
        activeRangeIndex: 0,
        isFiltering: false,
        visibleGroups: _groups,
      );
    }

    final watchHistory =
        ref.watch(showWatchHistoryProvider(_groupTitle)).value ?? const [];
    final autoRangeIndex = findInitialEpisodeRangeIndex(
      groups: _groups,
      chunks: chunks,
      watchHistory: watchHistory,
      season: _season,
    );

    final activeRangeIndex = (_userSelectedRangeIndex ?? autoRangeIndex).clamp(
      0,
      chunks.length - 1,
    );

    if (!_hasAutoScrolledChips &&
        _userSelectedRangeIndex == null &&
        autoRangeIndex > 0) {
      _hasAutoScrolledChips = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_chipScrollController.hasClients) return;
        final targetOffset = (activeRangeIndex * 88.0).clamp(
          0.0,
          _chipScrollController.position.maxScrollExtent,
        );
        _chipScrollController.jumpTo(targetOffset);
      });
    }

    final isFiltering = _filterQuery.trim().isNotEmpty;
    final List<List<MediaItem>> visibleGroups;
    if (isFiltering) {
      final episodeNames =
          ref.watch(episodeNamesProvider(_groupTitle)).value ?? const {};
      final absoluteIndex = ref.watch(
        absoluteEpisodeIndexProvider(_groupTitle),
      );
      visibleGroups = filterEpisodeGroups(
        groups: _groups,
        query: _filterQuery,
        episodeNames: episodeNames,
        absoluteIndex: absoluteIndex,
      );
    } else {
      final chunk = chunks[activeRangeIndex];
      visibleGroups = _groups.sublist(chunk.startIndex, chunk.endIndex);
    }

    return (
      chunks: chunks,
      activeRangeIndex: activeRangeIndex,
      isFiltering: isFiltering,
      visibleGroups: visibleGroups,
    );
  }

  List<Widget> _buildRangeSlivers() {
    final data = _computeViewData();
    final isFiltering = data.isFiltering;
    final visibleGroups = data.visibleGroups;

    return [
      if (data.chunks.isNotEmpty)
        SliverToBoxAdapter(
          child: _EpisodeRangeHeader(
            chunks: data.chunks,
            activeRangeIndex: data.activeRangeIndex,
            isFiltering: isFiltering,
            showFilter: _showFilter,
            filterQuery: _filterQuery,
            visibleCount: visibleGroups.length,
            filterController: _filterController,
            chipScrollController: _chipScrollController,
            maxContentWidth: _maxContentWidth,
            onToggleFilter: _toggleFilter,
            onSelectRange: _selectRange,
            onFilterChanged: (value) {
              setState(() {
                _filterQuery = value;
              });
            },
            onClearFilter: () {
              setState(() {
                _filterController.clear();
                _filterQuery = '';
              });
            },
          ),
        ),
      if (isFiltering && visibleGroups.isEmpty)
        SliverToBoxAdapter(
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: _maxContentWidth),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 48,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.search_off_rounded,
                      size: 40,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'No episodes match "${_filterQuery.trim()}"',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        )
      else
        SliverPadding(
          padding: const EdgeInsets.only(top: 4, bottom: 32),
          sliver: SliverList.builder(
            itemCount: visibleGroups.length,
            itemBuilder: (context, index) {
              final group = visibleGroups[index];
              return Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: _maxContentWidth),
                  child: FileCard(
                    group: group,
                    preferredFolderUrl: _preferredFolderUrl,
                  ),
                ),
              );
            },
          ),
        ),
    ];
  }
}

class _EpisodeRangeHeader extends StatelessWidget {
  final List<EpisodeRangeChunk> chunks;
  final int activeRangeIndex;
  final bool isFiltering;
  final bool showFilter;
  final String filterQuery;
  final int visibleCount;
  final TextEditingController filterController;
  final ScrollController chipScrollController;
  final double maxContentWidth;
  final VoidCallback onToggleFilter;
  final ValueChanged<int> onSelectRange;
  final ValueChanged<String> onFilterChanged;
  final VoidCallback onClearFilter;

  const _EpisodeRangeHeader({
    required this.chunks,
    required this.activeRangeIndex,
    required this.isFiltering,
    required this.showFilter,
    required this.filterQuery,
    required this.visibleCount,
    required this.filterController,
    required this.chipScrollController,
    required this.maxContentWidth,
    required this.onToggleFilter,
    required this.onSelectRange,
    required this.onFilterChanged,
    required this.onClearFilter,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final filterActive = showFilter || filterQuery.isNotEmpty;
    final platform = Theme.of(context).platform;
    final isDesktop =
        platform == TargetPlatform.windows ||
        platform == TargetPlatform.macOS ||
        platform == TargetPlatform.linux;

    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxContentWidth),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Padding(
                    padding: EdgeInsets.only(bottom: isDesktop ? 10 : 0),
                    child: IconButton(
                      tooltip: 'Filter episodes',
                      onPressed: onToggleFilter,
                      icon: Icon(
                        filterActive
                            ? Icons.search_off_rounded
                            : Icons.search_rounded,
                        color: filterActive ? colorScheme.primary : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: ScrollConfiguration(
                      behavior: ScrollConfiguration.of(context).copyWith(
                        scrollbars: false,
                        dragDevices: {
                          PointerDeviceKind.touch,
                          PointerDeviceKind.mouse,
                          PointerDeviceKind.trackpad,
                          PointerDeviceKind.stylus,
                        },
                      ),
                      child: Scrollbar(
                        controller: chipScrollController,
                        thumbVisibility: isDesktop,
                        interactive: true,
                        child: SingleChildScrollView(
                          controller: chipScrollController,
                          scrollDirection: Axis.horizontal,
                          padding: EdgeInsets.only(bottom: isDesktop ? 10 : 0),
                          child: Row(
                            children: [
                              for (var i = 0; i < chunks.length; i++)
                                Padding(
                                  padding: EdgeInsets.only(
                                    right: i == chunks.length - 1 ? 0 : 8,
                                  ),
                                  child: ChoiceChip(
                                    showCheckmark: false,
                                    selected:
                                        !isFiltering && i == activeRangeIndex,
                                    label: Text(chunks[i].label),
                                    onSelected: (_) => onSelectRange(i),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (showFilter) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: filterController,
                  onChanged: onFilterChanged,
                  decoration: InputDecoration(
                    hintText: 'Filter by episode # or title...',
                    isDense: true,
                    prefixIcon: const Icon(Icons.search_rounded, size: 18),
                    suffixIcon: filterQuery.isNotEmpty
                        ? IconButton(
                            tooltip: 'Clear',
                            icon: const Icon(Icons.close_rounded, size: 18),
                            onPressed: onClearFilter,
                          )
                        : null,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
                if (filterQuery.trim().isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    '$visibleCount matching ${visibleCount == 1 ? 'episode' : 'episodes'}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class EpisodeRangeList extends ConsumerStatefulWidget {
  final String groupTitle;
  final int? season;
  final List<List<MediaItem>> groups;
  final String? preferredFolderUrl;
  final double maxContentWidth;

  const EpisodeRangeList({
    super.key,
    required this.groupTitle,
    required this.season,
    required this.groups,
    required this.preferredFolderUrl,
    required this.maxContentWidth,
  });

  @override
  ConsumerState<EpisodeRangeList> createState() => _EpisodeRangeListState();
}

class _EpisodeRangeListState extends ConsumerState<EpisodeRangeList>
    with _EpisodeRangeStateMixin<EpisodeRangeList> {
  @override
  String get _groupTitle => widget.groupTitle;

  @override
  int? get _season => widget.season;

  @override
  List<List<MediaItem>> get _groups => widget.groups;

  @override
  String? get _preferredFolderUrl => widget.preferredFolderUrl;

  @override
  double get _maxContentWidth => widget.maxContentWidth;

  @override
  Widget build(BuildContext context) {
    if (widget.groups.length <= kEpisodeRangeChunkSize) {
      return ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
        child: ListView.builder(
          key: PageStorageKey('season_${widget.groupTitle}_${widget.season}'),
          primary: true,
          padding: const EdgeInsets.only(top: 8, bottom: 32),
          itemCount: widget.groups.length,
          itemBuilder: (context, index) {
            final group = widget.groups[index];
            return Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: widget.maxContentWidth),
                child: FileCard(
                  group: group,
                  preferredFolderUrl: widget.preferredFolderUrl,
                ),
              ),
            );
          },
        ),
      );
    }

    return ScrollConfiguration(
      behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
      child: CustomScrollView(
        key: PageStorageKey('season_${widget.groupTitle}_${widget.season}'),
        primary: true,
        slivers: _buildRangeSlivers(),
      ),
    );
  }
}

class FlatEpisodeScrollView extends ConsumerStatefulWidget {
  final List<Widget> commonSlivers;
  final String groupTitle;
  final List<List<MediaItem>> groups;
  final String? preferredFolderUrl;
  final double maxContentWidth;

  const FlatEpisodeScrollView({
    super.key,
    required this.commonSlivers,
    required this.groupTitle,
    required this.groups,
    required this.preferredFolderUrl,
    required this.maxContentWidth,
  });

  @override
  ConsumerState<FlatEpisodeScrollView> createState() =>
      _FlatEpisodeScrollViewState();
}

class _FlatEpisodeScrollViewState extends ConsumerState<FlatEpisodeScrollView>
    with _EpisodeRangeStateMixin<FlatEpisodeScrollView> {
  @override
  String get _groupTitle => widget.groupTitle;

  @override
  int? get _season => null;

  @override
  List<List<MediaItem>> get _groups => widget.groups;

  @override
  String? get _preferredFolderUrl => widget.preferredFolderUrl;

  @override
  double get _maxContentWidth => widget.maxContentWidth;

  @override
  Widget build(BuildContext context) {
    final hasEpisodes = widget.groups.any((g) => g.first.episode != null);

    return CustomScrollView(
      slivers: [
        ...widget.commonSlivers,
        SliverToBoxAdapter(
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: widget.maxContentWidth),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Text(
                  hasEpisodes ? 'Episodes' : 'Available Files',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
            ),
          ),
        ),
        ..._buildRangeSlivers(),
      ],
    );
  }
}
