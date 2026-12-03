import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../state.dart';
import '../theme.dart';
import '../util/city_fun_fact.dart';
import '../util/home_news.dart';

/// Fixed bottom "For you" news band on the desktop weather home.
class HomeNewsDock extends StatefulWidget {
  const HomeNewsDock({
    super.key,
    required this.state,
    this.twoRows = false,
  });

  final PrivetState state;
  final bool twoRows;

  @override
  State<HomeNewsDock> createState() => _HomeNewsDockState();
}

class _HomeNewsDockState extends State<HomeNewsDock> {
  List<HomeNewsItem> _items = const [];
  CityFunFact? _cityFact;
  bool _loading = true;
  String? _error;
  int _gen = 0;
  String? _lastCityKey;
  final _addTagCtrl = TextEditingController();

  int get _newsLimit {
    final total = widget.twoRows ? 8 : 4;
    final reserveCity = !widget.state.cityFactDismissedThisSession;
    return reserveCity ? total - 1 : total;
  }

  int get _citySlotIndex => (widget.twoRows ? 8 : 4) - 1;

  bool get _showCityFact =>
      !widget.state.cityFactDismissedThisSession && _cityFact != null;

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_onStateChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    _addTagCtrl.dispose();
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    final place = widget.state.weatherPlace;
    final key =
        place == null ? null : '${place.name}|${place.country ?? ''}';
    if (key != null &&
        key != _lastCityKey &&
        !widget.state.cityFactDismissedThisSession) {
      _lastCityKey = key;
      unawaited(_reloadCityFact());
    }
  }

  Future<void> _reloadCityFact() async {
    final place = widget.state.weatherPlace;
    if (place == null || place.name.trim().isEmpty) return;
    final fact = await CityFunFactService.load(
      city: place.name,
      country: place.country,
    );
    if (!mounted || widget.state.cityFactDismissedThisSession) return;
    setState(() => _cityFact = fact);
    if (_items.length < _newsLimit) unawaited(_topUp());
  }

  @override
  void didUpdateWidget(covariant HomeNewsDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.twoRows != widget.twoRows &&
        _items.length < _newsLimit &&
        !_loading) {
      unawaited(_load());
    }
  }

  Future<void> _load({bool forceRefresh = false}) async {
    final gen = ++_gen;
    final exclude =
        forceRefresh ? _items.map((e) => e.id).toSet() : <String>{};
    final place = widget.state.weatherPlace;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final prefs = widget.state.homeNewsPrefs;
      final storiesFut = HomeNewsService.loadStories(
        prefs: prefs,
        limit: _newsLimit,
        forceRefresh: forceRefresh,
        excludeIds: exclude,
        enrich: false,
        cityName: place?.name,
        country: place?.country,
      );
      final cityFut = (!widget.state.cityFactDismissedThisSession &&
              place != null &&
              place.name.trim().isNotEmpty)
          ? CityFunFactService.load(
              city: place.name,
              country: place.country,
            )
          : Future<CityFunFact?>.value(null);

      final items = await storiesFut;
      final cityFact = await cityFut;
      if (!mounted || gen != _gen) return;
      final placeKey =
          place == null ? null : '${place.name}|${place.country ?? ''}';
      if (placeKey != null) _lastCityKey = placeKey;
      setState(() {
        _items = items;
        _cityFact = cityFact ?? _cityFact;
        _loading = false;
        _error = items.isEmpty && cityFact == null
            ? 'No stories right now'
            : null;
      });
      if (items.isEmpty) return;
      final enriched = await HomeNewsService.enrichImages(items);
      if (!mounted || gen != _gen) return;
      setState(() => _items = enriched);
    } catch (e) {
      if (!mounted || gen != _gen) return;
      setState(() {
        _loading = false;
        _error = 'Could not load stories';
      });
    }
  }

  Future<void> _selectTag(String? tagId) async {
    await widget.state.setHomeNewsSelectedTag(tagId);
    await _load(forceRefresh: true);
  }

  Future<void> _removeTag(String tagId) async {
    await widget.state.removeHomeNewsTag(tagId);
    await _load(forceRefresh: true);
  }

  Future<void> _addCustomTag() async {
    final label = _addTagCtrl.text.trim();
    if (label.isEmpty) return;
    _addTagCtrl.clear();
    await widget.state.addHomeNewsTag(label);
    await _load(forceRefresh: true);
  }

  Future<void> _addBuiltInTag(String id) async {
    await widget.state.addHomeNewsBuiltInTag(id);
    await _load(forceRefresh: true);
  }

  Future<void> _open(HomeNewsItem item) async {
    await widget.state.recordHomeNewsOpen(item);
    final uri = Uri.tryParse(item.url);
    if (uri == null) return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  Future<void> _like(HomeNewsItem item) async {
    await widget.state.recordHomeNewsLike(item);
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _dislike(HomeNewsItem item) async {
    // Dislike = learn against + close + replace.
    await widget.state.recordHomeNewsHide(item);
    if (!mounted) return;
    setState(() {
      _items = _items.where((e) => e.id != item.id).toList();
    });
    unawaited(_topUp());
  }

  Future<void> _close(HomeNewsItem item) async {
    // Close without strong dislike — still dismiss id so it won't rebound.
    await widget.state.recordHomeNewsHide(item);
    if (!mounted) return;
    setState(() {
      _items = _items.where((e) => e.id != item.id).toList();
    });
    unawaited(_topUp());
  }

  void _dismissCityFact() {
    widget.state.dismissCityFactForSession();
    setState(() {});
    unawaited(_topUp());
  }

  Future<void> _openCityFact() async {
    final fact = _cityFact;
    if (fact == null) return;
    final uri = Uri.tryParse(fact.pageUrl);
    if (uri == null) return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  Future<void> _topUp() async {
    if (_items.length >= _newsLimit) return;
    final prefs = widget.state.homeNewsPrefs;
    final place = widget.state.weatherPlace;
    final more = await HomeNewsService.loadStories(
      prefs: prefs,
      limit: _newsLimit + 12,
      excludeIds: _items.map((e) => e.id).toSet(),
      cityName: place?.name,
      country: place?.country,
    );
    if (!mounted) return;
    final seen = _items.map((e) => e.id).toSet();
    final usedSources = _items.map((e) => e.source.toLowerCase()).toSet();
    final extras = <HomeNewsItem>[];
    for (final item in more) {
      if (seen.contains(item.id)) continue;
      if (usedSources.contains(item.source.toLowerCase())) continue;
      extras.add(item);
      usedSources.add(item.source.toLowerCase());
      if (_items.length + extras.length >= _newsLimit) break;
    }
    if (extras.isEmpty) return;
    setState(
      () => _items = [..._items, ...extras].take(_newsLimit).toList(),
    );
  }

  Future<void> _promptAddTag() async {
    final active = widget.state.homeNewsPrefs.activeTagIds.toSet();
    final suggestions = [
      for (final id in HomeNewsTag.plusSuggestIds)
        if (!active.contains(id))
          HomeNewsTag.builtIn(id),
    ].whereType<HomeNewsTag>().toList();
    final result = await showDialog<Object>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: PrivetTheme.panelElevated,
          title: Text(
            'Add tag',
            style: TextStyle(color: PrivetTheme.paper),
          ),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (suggestions.isNotEmpty) ...[
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final tag in suggestions)
                        ActionChip(
                          label: Text(tag.label),
                          onPressed: () => Navigator.pop(ctx, tag.id),
                        ),
                    ],
                  ),
                  const SizedBox(height: 14),
                ],
                TextField(
                  controller: _addTagCtrl,
                  autofocus: true,
                  decoration: const InputDecoration(
                    hintText: 'Custom topic (e.g. chess, Arduino)',
                    isDense: true,
                  ),
                  onSubmitted: (_) => Navigator.pop(ctx, '__custom__'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, '__custom__'),
              child: const Text('Add'),
            ),
          ],
        );
      },
    );
    if (!mounted || result == null) return;
    if (result == '__custom__') {
      await _addCustomTag();
    } else if (result is String) {
      await _addBuiltInTag(result);
    }
  }

  Widget _tileAt(int index) {
    if (_showCityFact && index == _citySlotIndex) {
      return _CityFactCard(
        fact: _cityFact!,
        onOpen: () => unawaited(_openCityFact()),
        onDismiss: _dismissCityFact,
      );
    }
    if (index < 0 || index >= _items.length) {
      return const SizedBox.shrink();
    }
    final item = _items[index];
    return _NewsCard(
      key: ValueKey(item.id),
      item: item,
      liked: widget.state.homeNewsPrefs.likedIds.contains(item.id),
      onOpen: () => unawaited(_open(item)),
      onLike: () => unawaited(_like(item)),
      onDislike: () => unawaited(_dislike(item)),
      onClose: () => unawaited(_close(item)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.twoRows ? 2 : 1;
    final empty = _items.isEmpty && !_showCityFact;
    final prefs = widget.state.homeNewsPrefs;
    final selectedId = prefs.selectedTagId;
    final forYouSelected = selectedId == null || selectedId == 'forYou';

    return Material(
      color: PrivetTheme.panel,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 4, 24, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _TagChip(
                          label: 'For you',
                          selected: forYouSelected,
                          onTap: () => unawaited(_selectTag(null)),
                        ),
                        const SizedBox(width: 6),
                        for (final tag in prefs.activeTags) ...[
                          _TagChip(
                            label: tag.label,
                            selected: selectedId == tag.id,
                            onTap: () => unawaited(_selectTag(tag.id)),
                            onRemove: () => unawaited(_removeTag(tag.id)),
                          ),
                          const SizedBox(width: 6),
                        ],
                        _TagChip(
                          label: '+',
                          selected: false,
                          dense: true,
                          onTap: () => unawaited(_promptAddTag()),
                        ),
                      ],
                    ),
                  ),
                ),
                MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: IconButton(
                    tooltip: 'Refresh stories',
                    visualDensity: VisualDensity.compact,
                    onPressed: _loading
                        ? null
                        : () => unawaited(_load(forceRefresh: true)),
                    icon: _loading
                        ? SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: PrivetTheme.mist,
                            ),
                          )
                        : Icon(
                            Icons.refresh_rounded,
                            size: 18,
                            color: PrivetTheme.mist,
                          ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: _loading && empty
                  ? _NewsGrid(
                      rows: rows,
                      cols: 4,
                      gap: 10,
                      builder: (index) => const _SkeletonCard(),
                    )
                  : _error != null && empty
                      ? Center(
                          child: Text(
                            _error!,
                            style: TextStyle(
                              color: PrivetTheme.mist,
                              fontSize: 12,
                            ),
                          ),
                        )
                      : Stack(
                          fit: StackFit.expand,
                          children: [
                            _NewsGrid(
                              rows: rows,
                              cols: 4,
                              gap: 10,
                              builder: _tileAt,
                            ),
                            if (_loading)
                              ColoredBox(
                                color: PrivetTheme.panel
                                    .withValues(alpha: 0.35),
                                child: const Center(
                                  child: SizedBox(
                                    width: 22,
                                    height: 22,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.2,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TagChip extends StatelessWidget {
  const _TagChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.onRemove,
    this.dense = false,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onRemove;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final bg = selected
        ? PrivetTheme.signal.withValues(alpha: 0.22)
        : PrivetTheme.panelElevated;
    final border = selected
        ? PrivetTheme.signal.withValues(alpha: 0.55)
        : PrivetTheme.line.withValues(alpha: 0.5);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: Material(
        color: bg,
        shape: StadiumBorder(side: BorderSide(color: border)),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          mouseCursor: SystemMouseCursors.click,
          child: Padding(
            padding: EdgeInsets.only(
              left: dense ? 10 : 10,
              right: onRemove == null ? (dense ? 10 : 10) : 4,
              top: 5,
              bottom: 5,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    color: selected ? PrivetTheme.paper : PrivetTheme.mist,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (onRemove != null) ...[
                  const SizedBox(width: 2),
                  InkWell(
                    customBorder: const CircleBorder(),
                    onTap: onRemove,
                    mouseCursor: SystemMouseCursors.click,
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: Icon(
                        Icons.close_rounded,
                        size: 13,
                        color: PrivetTheme.mist,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NewsGrid extends StatelessWidget {
  const _NewsGrid({
    required this.rows,
    required this.cols,
    required this.gap,
    required this.builder,
  });

  final int rows;
  final int cols;
  final double gap;
  final Widget Function(int index) builder;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        for (var r = 0; r < rows; r++) ...[
          if (r > 0) SizedBox(height: gap),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var c = 0; c < cols; c++) ...[
                  if (c > 0) SizedBox(width: gap),
                  Expanded(
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: builder(r * cols + c),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _SkeletonCard extends StatelessWidget {
  const _SkeletonCard();

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: PrivetTheme.panelElevated,
        borderRadius: BorderRadius.circular(12),
      ),
    );
  }
}

class _CityFactCard extends StatefulWidget {
  const _CityFactCard({
    required this.fact,
    required this.onOpen,
    required this.onDismiss,
  });

  final CityFunFact fact;
  final VoidCallback onOpen;
  final VoidCallback onDismiss;

  @override
  State<_CityFactCard> createState() => _CityFactCardState();
}

class _CityFactCardState extends State<_CityFactCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(12);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        transform: Matrix4.translationValues(0, _hover ? -2 : 0, 0),
        decoration: BoxDecoration(
          color: PrivetTheme.panelElevated,
          borderRadius: radius,
          border: Border.all(
            color: _hover
                ? PrivetTheme.signal.withValues(alpha: 0.45)
                : PrivetTheme.signal.withValues(alpha: 0.22),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: widget.onOpen,
            mouseCursor: SystemMouseCursors.click,
            child: Stack(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 10, 28, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Did you know?',
                        style: TextStyle(
                          color: PrivetTheme.signal,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w800,
                          height: 1.1,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Expanded(
                        child: Text(
                          widget.fact.fact,
                          maxLines: 8,
                          softWrap: true,
                          overflow: TextOverflow.fade,
                          style: TextStyle(
                            color: PrivetTheme.paper,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            height: 1.28,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Positioned(
                  top: 4,
                  right: 4,
                  child: _MiniAction(
                    tooltip: 'Hide until next launch',
                    icon: Icons.close_rounded,
                    emphasized: true,
                    onTap: widget.onDismiss,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NewsCard extends StatefulWidget {
  const _NewsCard({
    super.key,
    required this.item,
    required this.liked,
    required this.onOpen,
    required this.onLike,
    required this.onDislike,
    required this.onClose,
  });

  final HomeNewsItem item;
  final bool liked;
  final VoidCallback onOpen;
  final VoidCallback onLike;
  final VoidCallback onDislike;
  final VoidCallback onClose;

  @override
  State<_NewsCard> createState() => _NewsCardState();
}

class _NewsCardState extends State<_NewsCard> {
  bool _hover = false;

  IconData get _topicIcon => switch (widget.item.topic) {
        HomeNewsTopic.ai => Icons.auto_awesome_rounded,
        HomeNewsTopic.discoveries => Icons.science_outlined,
        HomeNewsTopic.itBusiness => Icons.trending_up_rounded,
        HomeNewsTopic.dating => Icons.favorite_outline_rounded,
        HomeNewsTopic.cooking => Icons.restaurant_rounded,
        HomeNewsTopic.health => Icons.health_and_safety_outlined,
        HomeNewsTopic.local => Icons.location_city_rounded,
        HomeNewsTopic.politics => Icons.account_balance_outlined,
        HomeNewsTopic.boxing => Icons.sports_mma_rounded,
      };

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(12);
    final video = widget.item.isVideo ||
        widget.item.topic == HomeNewsTopic.cooking;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        transform: Matrix4.translationValues(0, _hover ? -2 : 0, 0),
        decoration: BoxDecoration(
          color: PrivetTheme.panelElevated,
          borderRadius: radius,
          border: Border.all(
            color: _hover
                ? PrivetTheme.signal.withValues(alpha: 0.35)
                : PrivetTheme.line.withValues(alpha: 0.55),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: widget.onOpen,
            mouseCursor: SystemMouseCursors.click,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  flex: 5,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _CardImage(
                        url: widget.item.imageUrl,
                        fallbackIcon: _topicIcon,
                      ),
                      if (video)
                        Center(
                          child: Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.55),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.85),
                                width: 1.4,
                              ),
                            ),
                            child: const Icon(
                              Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 30,
                            ),
                          ),
                        ),
                      Positioned(
                        top: 4,
                        right: 4,
                        child: _MiniAction(
                          tooltip: 'Close — show something else',
                          icon: Icons.close_rounded,
                          emphasized: true,
                          onTap: widget.onClose,
                        ),
                      ),
                      if (video)
                        Positioned(
                          left: 8,
                          bottom: 8,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: Colors.red.shade700.withValues(alpha: 0.9),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 3,
                              ),
                              child: Text(
                                'YouTube',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                Expanded(
                  flex: 6,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(9, 8, 9, 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Text(
                            widget.item.title,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: PrivetTheme.paper,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              height: 1.25,
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                widget.item.source,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: PrivetTheme.mist,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            _TextAction(
                              tooltip: widget.liked ? 'Liked' : 'Like',
                              icon: widget.liked
                                  ? Icons.thumb_up_alt_rounded
                                  : Icons.thumb_up_alt_outlined,
                              active: widget.liked,
                              onTap: widget.onLike,
                            ),
                            const SizedBox(width: 2),
                            _TextAction(
                              tooltip: 'Dislike',
                              icon: Icons.thumb_down_alt_outlined,
                              onTap: widget.onDislike,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TextAction extends StatelessWidget {
  const _TextAction({
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.active = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        mouseCursor: SystemMouseCursors.click,
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: Icon(
            icon,
            size: 14,
            color: active ? PrivetTheme.signal : PrivetTheme.mist,
          ),
        ),
      ),
    );
  }
}

class _MiniAction extends StatelessWidget {
  const _MiniAction({
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.emphasized = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.black.withValues(alpha: emphasized ? 0.62 : 0.42),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          mouseCursor: SystemMouseCursors.click,
          child: Padding(
            padding: const EdgeInsets.all(5),
            child: Icon(icon, size: 14, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

class _CardImage extends StatelessWidget {
  const _CardImage({
    required this.url,
    required this.fallbackIcon,
  });

  final String? url;
  final IconData fallbackIcon;

  @override
  Widget build(BuildContext context) {
    final fallback = ColoredBox(
      color: PrivetTheme.panelElevated,
      child: Center(
        child: Icon(
          fallbackIcon,
          size: 28,
          color: PrivetTheme.mist.withValues(alpha: 0.7),
        ),
      ),
    );
    final src = url;
    if (src == null || src.isEmpty) return fallback;
    return Image.network(
      src,
      fit: BoxFit.cover,
      filterQuality: FilterQuality.medium,
      errorBuilder: (context, error, stackTrace) => fallback,
      loadingBuilder: (context, child, progress) {
        if (progress == null) return child;
        return ColoredBox(
          color: PrivetTheme.panelElevated,
          child: Center(
            child: SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: PrivetTheme.signal.withValues(alpha: 0.7),
              ),
            ),
          ),
        );
      },
    );
  }
}
