import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;

import '../../app/app_services.dart';
import '../../app/app_settings.dart';
import '../../core/emby/models/emby_item.dart';
import '../../data/catalog_api.dart' show CatalogApi;
import '../../data/catalog_api.dart' as catalog show LibraryView;
import '../../data/collection_index.dart';
import '../../data/scraper/visibility_prefetch.dart';
import '../../l10n/l10n.dart';
import '../core/artwork.dart';
import '../focus/focus_zone.dart';
import '../focus/tv_focusable.dart';
import '../theme/tokens.dart';
import '../widgets/cards.dart';
import '../widgets/common.dart';
import '../widgets/media_row.dart';
import '../widgets/net_image.dart';
import '../widgets/side_panel.dart';
import 'details_parts.dart';
import 'routes.dart';

enum LibraryKind { movies, shows, favorites }

enum _Sort {
  name('SortName', false),
  added('DateCreated,SortName', true),
  released('PremiereDate,SortName', true),
  rating('CommunityRating,SortName', true),
  played('DatePlayed,SortName', true),
  random('Random', false);

  const _Sort(this.field, this.descending);

  final String field;
  final bool descending;

  String label(L10n l10n) => switch (this) {
        name => l10n.sortAToZ,
        added => l10n.sortRecentlyAdded,
        released => l10n.sortReleaseDate,
        rating => l10n.sortRating,
        played => l10n.sortRecentlyWatched,
        random => l10n.sortRandom,
      };
}

enum _Watched { all, unwatched, watched, favorites }

/// Browse tabs mirroring the FlixPilot-style "streaming" page the user asked
/// for. Sort is handled by the toolbar; a tab only changes the *selection
/// rule*, so it stays orthogonal to the facet filters below.
enum _BrowseTab {
  featured,
  topRated,
  recent,
  upcoming;

  String label(L10n l10n) => switch (this) {
        featured => l10n.filterAll,
        topRated => l10n.topRatedMovies,
        recent => l10n.sortRecentlyAdded,
        upcoming => l10n.comingSoon,
      };
}

/// The facets the user approved. Values inside one facet combine with OR;
/// different facets combine with AND. 类型 (genre) reuses the existing toolbar
/// selector, so the extra facet buttons here cover 流媒体/年份/地区.
enum _Facet { studio, year, region }

/// Mainstream streaming platforms, each with the studio-name fragments that
/// identify it in an Emby/Jellyfin library (matched case-insensitively). The
/// 流媒体 facet lists *these* — a fixed, curated set — instead of dumping every
/// production company found in the library, which is what the user objected to
/// ("一堆乱七八糟的出品方").
const _streamingPlatforms = <(String, String, List<String>)>[
  ('iqiyi', '爱奇艺', ['iqiyi', '爱奇艺']),
  ('tencent', '腾讯视频', ['tencent', '腾讯']),
  ('youku', '优酷', ['youku', '优酷']),
  ('mango', '芒果TV', ['mango', '芒果']),
  ('bilibili', '哔哩哔哩', ['bilibili', '哔哩', 'b站']),
  ('netflix', 'Netflix', ['netflix', '奈飞', '网飞']),
  ('disney', 'Disney+', ['disney', '迪士尼']),
  ('hbo', 'HBO Max', ['hbo']),
  ('prime', 'Prime Video', ['amazon', 'prime']),
  ('apple', 'Apple TV+', ['apple']),
  ('bbc', 'BBC', ['bbc']),
];

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key, required this.kind, this.view, this.onViewChanged});

  final LibraryKind kind;

  /// Server library picked from the navigation rail, null means "all media".
  final catalog.LibraryView? view;

  /// Keeps the rail highlight in sync when the in-page chips change library.
  final ValueChanged<catalog.LibraryView?>? onViewChanged;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  static const _pageSize = 120;

  _Sort _sort = _Sort.added;
  late _Watched _watched = widget.kind == LibraryKind.favorites ? _Watched.favorites : _Watched.all;
  String? _genre;
  List<String> _genres = const [];

  /// M1.5 browse state. Facets collect distinct values from the current page;
  /// the server also supports Studios/ProductionLocations filtering, so a
  /// selection is sent to `query` and (as a fallback for servers that ignore
  /// those params) applied locally to the returned page.
  _BrowseTab _tab = _BrowseTab.featured;
  final Set<String> _studios = {};
  final Set<int> _years = {};
  final Set<String> _regions = {};

  /// Real libraries reported by the Emby/Jellyfin server, not the app's
  /// hard-coded "Movies / Shows / Favorites" taxonomy.
  List<catalog.LibraryView> _views = const [];
  String? _viewId;

  catalog.LibraryView? get _view {
    if (_viewId == null) return null;
    for (final v in _views) {
      if (v.id == _viewId) return v;
    }
    return null;
  }

  final _items = <EmbyItem>[];
  /// Raw items consumed from the server. With a local facet fallback the
  /// displayed list is shorter than what the server returned, so `start` must
  /// advance by this count, not by `_items.length`, to avoid re-fetching an
  /// overlapping page.
  int _fetched = 0;
  int _total = -1;
  bool _loading = false;
  int _generation = 0;
  final _grid = RevealController(margin: 120);

  List<String> get _types {
    // A server library has its own content type. Browsing a "TV Shows"
    // library must show series even when the Movies tab is selected.
    final type = _view?.collectionType;
    if (type == 'movies' || type == 'boxsets') return const ['Movie'];
    if (type == 'tvshows') return const ['Series'];
    return switch (widget.kind) {
      LibraryKind.movies => const ['Movie'],
      LibraryKind.shows => const ['Series'],
      LibraryKind.favorites => const ['Movie', 'Series'],
    };
  }

  /// Seerr is optional. The 即将上映 tab only makes sense when a request
  /// service is configured (it reads Seerr's upcoming-movies feed elsewhere),
  /// so a plain Emby install never sees a dead tab.
  bool get _seerrConfigured => AppServicesScope.read(context).seerr != null;

  List<_BrowseTab> get _tabs => [
        _BrowseTab.featured,
        _BrowseTab.topRated,
        _BrowseTab.recent,
        if (_seerrConfigured) _BrowseTab.upcoming,
      ];

  void _selectTab(_BrowseTab tab) {
    if (tab == _tab) return;
    setState(() {
      _tab = tab;
      _sort = switch (tab) {
        _BrowseTab.topRated => _Sort.rating,
        _BrowseTab.recent => _Sort.added,
        _BrowseTab.featured || _BrowseTab.upcoming => _Sort.released,
      };
    });
    _reload();
  }

  /// Streaming platforms actually present in the current library, ranked by
  /// how many titles match each. Only the curated mainstream set is offered
  /// (never every production company), and a platform is shown only if at
  /// least one loaded title matches its studio-name fragments.
  Map<String, String> _studioOptions() {
    final counts = <String, int>{};
    for (final (key, _, frags) in _streamingPlatforms) {
      var n = 0;
      for (final item in _items) {
        if (_matchesPlatform(item, frags)) n++;
      }
      if (n > 0) counts[key] = n;
    }
    final sorted = counts.keys.toList()..sort((a, b) => counts[b]!.compareTo(counts[a]!));
    return {for (final k in sorted) k: _platformLabel(k)};
  }

  static bool _matchesPlatform(EmbyItem item, List<String> fragments) {
    for (final s in item.studios) {
      final low = s.toLowerCase();
      for (final f in fragments) {
        if (low.contains(f)) return true;
      }
    }
    return false;
  }

  static String _platformLabel(String key) {
    for (final (k, label, _) in _streamingPlatforms) {
      if (k == key) return label;
    }
    return key;
  }

  Map<int, String> _yearOptions() => {
        for (final y in _distinct(_items.map((i) => i.premiereDate?.year))) y: '$y',
      };
  Map<String, String> _regionOptions() => {
        for (final r in _distinct(_items.expand((i) => i.productionLocations.map(ContentZh.region)))) r: r,
      };

  Iterable<T> _distinct<T>(Iterable<T?> values) => values.whereType<T>().toSet();

  /// Local fallback filter for facets a server may ignore, plus the 即将上映
  /// tab's "premieres after today" rule. Empty facet selection means "no
  /// constraint". Streaming is matched here (fuzzy studio-name fragments)
  /// rather than server-side, because Emby's Studios filter is exact and
  /// cannot express "any title whose studio contains Netflix/奈飞/…".
  List<EmbyItem> _filterLocally(List<EmbyItem> source) {
    final now = DateTime.now();
    final facetsActive = _studios.isNotEmpty || _years.isNotEmpty || _regions.isNotEmpty;
    final upcoming = _tab == _BrowseTab.upcoming;
    if (!facetsActive && !upcoming) return source;
    return source.where((item) {
      if (upcoming) {
        final date = item.premiereDate;
        if (date == null || !date.isAfter(now)) return false;
      }
      if (_studios.isNotEmpty &&
          !_streamingPlatforms.any((p) => _studios.contains(p.$1) && _matchesPlatform(item, p.$3))) {
        return false;
      }
      if (_years.isNotEmpty) {
        final y = item.premiereDate?.year;
        if (y == null || !_years.contains(y)) return false;
      }
      if (_regions.isNotEmpty &&
          !item.productionLocations.map(ContentZh.region).any(_regions.contains)) {
        return false;
      }
      return true;
    }).toList();
  }

  Future<void> _pickFacet<T>(_Facet facet, Map<T, String> options, Set<T> selected) async {
    final picked = await showMultiSelectSidePanel<T>(
      context,
      title: switch (facet) {
        _Facet.studio => '流媒体',
        _Facet.year => '年份',
        _Facet.region => '地区',
      },
      options: [
        for (final e in options.entries)
          PanelOption<T>(value: e.key, title: e.value, selected: selected.contains(e.key)),
      ],
      searchHint: facet == _Facet.studio ? '搜索流媒体平台' : null,
    );
    if (picked == null) return;
    setState(() {
      selected
        ..clear()
        ..addAll(picked);
    });
    _reload();
  }

  @override
  void initState() {
    super.initState();
    if (widget.view != null) {
      _views = [widget.view!];
      _viewId = widget.view!.id;
    }
    _reload();
    _loadGenres();
    _loadViews();
  }

  @override
  void didUpdateWidget(covariant LibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Compare against the live selection, not the previous widget: changing the
    // view through the in-page chips already reloaded, so a shell rebuild must
    // not trigger a second identical query.
    if (widget.view?.id != _viewId) {
      _viewId = widget.view?.id;
      _genre = null;
      _loadGenres();
      _reload();
    }
  }

  void _loadGenres() {
    AppServicesScope.read(context)
        .catalog
        .genres(types: _types, parentId: _viewId)
        .then((g) {
      if (mounted) setState(() => _genres = g);
    }).catchError((_) {});
  }

  Future<void> _loadViews() async {
    try {
      final views = await AppServicesScope.read(context).catalog.views();
      if (!mounted) return;
      final list = [for (final v in views) if (v.name.isNotEmpty) v];
      final chosen = widget.view;
      if (chosen != null && !list.any((v) => v.id == chosen.id)) list.insert(0, chosen);
      setState(() => _views = list);
    } catch (e) {
      debugPrint('[library] views: $e');
    }
  }

  void _selectView(String? id) {
    if (id == _viewId) return;
    _viewId = id;
    _genre = null;
    widget.onViewChanged?.call(_view);
    _loadGenres();
    _reload();
  }

  @override
  void dispose() {
    _grid.dispose();
    super.dispose();
  }

  void _reload() {
    setState(() {
      _items.clear();
      _fetched = 0;
      _total = -1;
      _generation++;
    });
    if (_grid.hasClients) _grid.jumpTo(0);
    _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || (_total >= 0 && _fetched >= _total)) return;
    _loading = true;
    final generation = _generation;
    final settings = AppServicesScope.read(context).settings;
    if (_grouped(settings)) return _loadGrouped(generation);
    try {
      final page = await AppServicesScope.read(context).catalog.query(
            parentId: _viewId,
            collapseBoxSets: _grouped(settings),
            types: _types,
            sortBy: _sort.field,
            descending: _sort.descending,
            start: _fetched,
            limit: _pageSize,
            genres: _genre == null ? null : [_genre!],
            // Streaming is a curated, fuzzy platform match done locally below
            // (`_filterLocally`); Emby's Studios filter is exact and would
            // return nothing for a platform key like "netflix", so it is not
            // sent to the server.
            productionLocations: _regions.isEmpty ? null : _regions.toList(),
            filters: switch (_watched) {
              _Watched.all => null,
              _Watched.unwatched => 'IsUnplayed',
              _Watched.watched => 'IsPlayed',
              _Watched.favorites => 'IsFavorite',
            },
          );
      if (!mounted || generation != _generation) return;
      final filtered = _filterLocally(page.items);
      setState(() {
        _items.addAll(filtered);
        _fetched += page.items.length;
        _total = page.total;
      });
      _scrapePage(filtered, generation);
    } catch (e) {
      debugPrint('[library] $e');
    } finally {
      _loading = false;
    }
  }

  Future<void> _pick<T>(String title, Map<T, String> options, T current, ValueChanged<T> apply) async {
    final chosen = await showSidePanel<T>(context, title: title, options: [
      for (final e in options.entries) PanelOption(value: e.key, title: e.value, selected: e.key == current),
    ]);
    if (chosen != null && chosen != current) {
      apply(chosen);
      _reload();
    }
  }

  Future<void> _loadGrouped(int generation) async {
    try {
      final page = await AppServicesScope.read(context).catalog.query(
            parentId: _viewId,
            types: _types,
            sortBy: 'SortName',
            limit: 5000,
            collapseBoxSets: true,
            fields: '${CatalogApi.cardFields},DateCreated',
          );
      if (!mounted || generation != _generation) return;
      final items = await _withTmdbCollections(page.items);
      if (!mounted || generation != _generation) return;
      int newest(DateTime? a, DateTime? b) => (b ?? DateTime(1900)).compareTo(a ?? DateTime(1900));
      switch (_sort) {
        case _Sort.name:
          break;
        case _Sort.added:
          items.sort((a, b) => newest(a.dateCreated, b.dateCreated));
        case _Sort.released:
          items.sort((a, b) => newest(a.premiereDate, b.premiereDate));
        case _Sort.rating:
          items.sort((a, b) => (b.communityRating ?? 0).compareTo(a.communityRating ?? 0));
        case _Sort.played:
          items.sort((a, b) => newest(a.lastPlayedDate, b.lastPlayedDate));
        case _Sort.random:
          items.shuffle();
      }
      setState(() {
        _items.addAll(items);
        _total = items.length;
      });
      _scrapePage(items, generation);
    } catch (e) {
      debugPrint('[library] grouped: $e');
    } finally {
      _loading = false;
    }
  }

  /// Locally enrich just-loaded items in the background. Uses the same
  /// visibility scrape as the home rows; a reload/filter change abandons stale
  /// results via the generation guard, and item replacement is by id because
  /// copyWith returns a new object.
  void _scrapePage(List<EmbyItem> added, int generation) {
    final services = AppServicesScope.read(context);
    prefetchVisibleItems(
      added,
      scraper: services.scraper,
      isActive: () => mounted && generation == _generation,
      onApplied: (before, after) {
        final idx = _items.indexWhere((e) => e.id == after.id);
        if (idx < 0) return;
        if (mounted) setState(() => _items[idx] = after);
      },
    );
  }

  Future<List<EmbyItem>> _withTmdbCollections(List<EmbyItem> grouped) async {
    final index = AppServicesScope.read(context).catalog.collections;
    if (index == null) return [...grouped];
    final List<LibraryCollection> tmdb;
    try {
      tmdb = await index.all();
    } catch (e) {
      debugPrint('[library] tmdb collections: $e');
      return [...grouped];
    }
    final loose = {for (final i in grouped) if (i.isMovie) i.id: i};
    final serverSets = {for (final i in grouped) if (i.isCollection) ?i.tmdbId};
    final hidden = <String>{};
    final added = <EmbyItem>[];
    for (final c in tmdb) {
      final members = [for (final id in c.ownedIds) ?loose[id]];
      if (members.isEmpty) continue;
      if (serverSets.contains(c.info.id)) {
        hidden.addAll(members.map((m) => m.id));
        continue;
      }
      if (members.length < 2) continue;
      hidden.addAll(members.map((m) => m.id));
      DateTime? latest(Iterable<DateTime?> dates) =>
          dates.nonNulls.fold<DateTime?>(null, (a, b) => a == null || b.isAfter(a) ? b : a);
      added.add(CollectionIndex.itemFor(
        c.info,
        owned: members.length,
        added: latest(members.map((m) => m.dateCreated)),
        released: latest(members.map((m) => m.premiereDate)),
      ));
    }
    debugPrint('[library] grouped: ${grouped.length} from the server, ${added.length} TMDB collections '
        'replace ${hidden.length} films');
    return [for (final i in grouped) if (!hidden.contains(i.id)) i, ...added]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  bool _grouped(AppSettings settings) =>
      widget.kind == LibraryKind.movies && settings.groupCollections && _types.contains('Movie') &&
      _genre == null && _watched == _Watched.all;

  Future<void> _toggleGrouping(AppServices services) async {
    await services.updateSettings(services.settings.copyWith(groupCollections: !services.settings.groupCollections));
    if (mounted) _reload();
  }

  Future<void> _pickView(AppServices services) async {
    final l10n = context.l10n;
    final current = services.settings.libraryView;
    final chosen = await showSidePanel<LibraryView>(context, title: l10n.libraryViewSetting, options: [
      for (final v in LibraryView.values) PanelOption(value: v, title: _viewLabel(l10n, v), icon: _viewIcon(v), selected: v == current),
    ]);
    if (chosen != null && chosen != current) await services.updateSettings(services.settings.copyWith(libraryView: chosen));
  }

  static String _viewLabel(L10n l10n, LibraryView v) => switch (v) {
        LibraryView.posters => l10n.viewPosters,
        LibraryView.cards => l10n.viewCards,
        LibraryView.list => l10n.viewList,
      };

  static IconData _viewIcon(LibraryView v) => switch (v) {
        LibraryView.posters => Icons.grid_view_rounded,
        LibraryView.cards => Icons.view_module_rounded,
        LibraryView.list => Icons.view_list_rounded,
      };

  Widget _tile(BuildContext context, LibraryView view, int i, double cardW) {
    if (i >= _items.length) {
      return switch (view) {
        LibraryView.posters => SkeletonBox(width: cardW, height: cardW * 1.5),
        LibraryView.cards => SkeletonBox(width: cardW, height: cardW * 9 / 16),
        LibraryView.list => SkeletonBox(width: cardW, height: _ListRow.height - 24),
      };
    }
    if (i > _items.length - 40) _loadMore();
    final item = _items[i];
    void open() => openItem(context, item);
    return switch (view) {
      LibraryView.posters => Align(
          alignment: Alignment.topLeft,
          child: LayoutBuilder(
            builder: (context, box) => PosterCard(item: item, width: box.maxWidth, autofocus: i == 0, onSelect: open),
          ),
        ),
      LibraryView.cards => Align(
          alignment: Alignment.topLeft,
          child: LayoutBuilder(
            builder: (context, box) => LandscapeCard(
              item: item,
              width: box.maxWidth,
              autofocus: i == 0,
              preferEpisodeStill: false,
              subtitle: [?item.productionYear?.toString(), ?item.officialRating].join('  ·  '),
              onSelect: open,
            ),
          ),
        ),
      LibraryView.list => _ListRow(item: item, autofocus: i == 0, onSelect: open),
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final selectedView = _view;
    final String title;
    if (selectedView != null) {
      title = selectedView.name;
    } else {
      title = switch (widget.kind) {
        LibraryKind.movies => l10n.movies,
        LibraryKind.shows => l10n.shows,
        LibraryKind.favorites => l10n.favorites,
      };
    }
    final services = AppServicesScope.of(context);
    final view = services.settings.libraryView;
    final columns = switch (view) {
      LibraryView.posters => services.settings.posterSize.columns,
      LibraryView.cards => (services.settings.posterSize.columns / 2).ceil(),
      LibraryView.list => 1,
    };
    // The toolbar, the server-library chips and the poster grid share ONE
    // scroll view. The old layout pinned the header above an Expanded GridView
    // with Clip.none, so posters painted over the header while scrolling and
    // the whole header strip stopped receiving pointer hits.
    return LayoutBuilder(builder: (context, box) {
      final cardW = view == LibraryView.list
          ? box.maxWidth - contentLeft - 120
          : posterGridCardWidth(box.maxWidth, columns);
      return FocusZone(
        debugLabel: 'library-scroll',
        child: CustomScrollView(
          controller: _grid,
          clipBehavior: Clip.hardEdge,
          scrollCacheExtent: const ScrollCacheExtent.pixels(900),
          slivers: [
            SliverToBoxAdapter(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Padding(
                  padding: const EdgeInsets.only(left: contentLeft, top: 70, right: 120, bottom: 26),
                  child: Row(children: [
                    Text(title, style: Zt.headline),
                    const SizedBox(width: 18),
                    if (_total >= 0) Text('$_total', style: Zt.title.copyWith(color: Zc.textFaint)),
                    const Spacer(),
                    FocusZone(
                      debugLabel: 'library-toolbar',
                      child: Row(children: [
                        TvButton(
                          label: _sort.label(l10n),
                          icon: Icons.sort_rounded,
                          onSelect: () => _pick(l10n.sortBy, {for (final s in _Sort.values) s: s.label(l10n)}, _sort, (v) => _sort = v),
                        ),
                        const SizedBox(width: 14),
                        TvButton(
                          label: _genre == null ? l10n.allGenres : ContentZh.genre(_genre!),
                          icon: Icons.category_outlined,
                          onSelect: () => _pick<String>(l10n.genre, {'': l10n.allGenres, for (final g in _genres) g: ContentZh.genre(g)}, _genre ?? '',
                              (v) => _genre = v.isEmpty ? null : v),
                        ),
                        if (widget.kind != LibraryKind.favorites) ...[
                          const SizedBox(width: 14),
                          TvButton(
                            label: switch (_watched) {
                              _Watched.all => l10n.filterAll,
                              _Watched.unwatched => l10n.unwatched,
                              _Watched.watched => l10n.watched,
                              _Watched.favorites => l10n.favorites,
                            },
                            icon: Icons.filter_list_rounded,
                            onSelect: () => _pick(l10n.filterShow, {
                              _Watched.all: l10n.filterEverything,
                              _Watched.unwatched: l10n.unwatched,
                              _Watched.watched: l10n.watched,
                              _Watched.favorites: l10n.favorites,
                            }, _watched, (v) => _watched = v),
                          ),
                        ],
                        if (widget.kind == LibraryKind.movies) ...[
                          const SizedBox(width: 14),
                          TvButton(
                            label: l10n.groupCollections,
                            icon: services.settings.groupCollections ? Icons.collections_bookmark_rounded : Icons.collections_bookmark_outlined,
                            collapsed: true,
                            primary: services.settings.groupCollections,
                            onSelect: () => _toggleGrouping(services),
                          ),
                        ],
                        const SizedBox(width: 14),
                        TvButton(
                          label: _viewLabel(l10n, view),
                          icon: _viewIcon(view),
                          collapsed: true,
                          onSelect: () => _pickView(services),
                        ),
                      ]),
                    ),
                  ]),
                ),
                // M1.5 browse tabs + facet filters. Kept in the same scroll
                // view as the toolbar so headers never overlap the grid.
                Padding(
                  padding: const EdgeInsets.only(left: contentLeft, right: 120, bottom: 14),
                  child: FocusZone(
                    debugLabel: 'library-tabs',
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(children: [
                        for (final tab in _tabs) ...[
                          if (tab != _tabs.first) const SizedBox(width: 12),
                          TvButton(label: tab.label(l10n), primary: _tab == tab, onSelect: () => _selectTab(tab)),
                        ],
                      ]),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(left: contentLeft, right: 120, bottom: 18),
                  child: FocusZone(
                    debugLabel: 'library-facets',
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(children: [
                        TvButton(
                          label: _studios.isEmpty ? '流媒体' : '流媒体·${_studios.length}',
                          icon: Icons.business_rounded,
                          onSelect: () => _pickFacet(_Facet.studio, _studioOptions(), _studios),
                        ),
                        const SizedBox(width: 12),
                        TvButton(
                          label: _years.isEmpty ? '年份' : '年份·${_years.length}',
                          icon: Icons.calendar_today_rounded,
                          onSelect: () => _pickFacet(_Facet.year, _yearOptions(), _years),
                        ),
                        const SizedBox(width: 12),
                        TvButton(
                          label: _regions.isEmpty ? '地区' : '地区·${_regions.length}',
                          icon: Icons.public_rounded,
                          onSelect: () => _pickFacet(_Facet.region, _regionOptions(), _regions),
                        ),
                      ]),
                    ),
                  ),
                ),
                if (_views.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(left: contentLeft, right: 120, bottom: 18),
                    child: FocusZone(
                      debugLabel: 'library-views',
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(children: [
                          TvButton(label: l10n.filterAll, primary: _viewId == null, onSelect: () => _selectView(null)),
                          for (final v in _views) ...[
                            const SizedBox(width: 12),
                            TvButton(label: v.name, primary: _viewId == v.id, onSelect: () => _selectView(v.id)),
                          ],
                        ]),
                      ),
                    ),
                  ),
              ]),
            ),
            if (_total == 0)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Padding(
                  padding: const EdgeInsets.only(left: contentLeft, top: 40),
                  child: Text(l10n.nothingWithFilters, style: Zt.body),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(contentLeft, 16, 120, 140),
                sliver: SliverGrid(
                  key: ValueKey('$_generation:${view.name}'),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisSpacing: 26,
                    crossAxisSpacing: Zs.cardGap,
                    childAspectRatio: switch (view) {
                      LibraryView.posters => cardW / (cardW * 1.5 + 70),
                      LibraryView.cards => cardW / (cardW * 9 / 16 + 76),
                      LibraryView.list => cardW / _ListRow.height,
                    },
                  ),
                  delegate: SliverChildBuilderDelegate(
                    (context, i) => _tile(context, view, i, cardW),
                    childCount: _total < 0 ? 14 : _items.length,
                  ),
                ),
              ),
          ],
        ),
      );
    });
  }
}

class _ListRow extends StatelessWidget {
  const _ListRow({required this.item, required this.onSelect, this.autofocus = false});

  static const double height = 200;

  final EmbyItem item;
  final VoidCallback onSelect;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final catalog = AppServicesScope.read(context).catalog;
    final meta = standardMeta(context.l10n, item).whereType<String>().where((s) => s.isNotEmpty).join('  ·  ');
    return TvFocusable(
      autofocus: autofocus,
      onSelect: onSelect,
      builder: (context, focused) => AnimatedContainer(
        duration: Zm.fast,
        height: height - 24,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: focused ? Colors.white.withValues(alpha: 0.12) : Colors.white.withValues(alpha: 0.03),
          borderRadius: BorderRadius.circular(Zs.radius),
          border: Border.all(color: focused ? Colors.white : Colors.transparent, width: 3),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(Zs.radius - 4),
            child: SizedBox(
              width: (height - 54) / 1.5,
              height: height - 54,
              child: NetImage(url: catalog.poster(item, width: 160), width: 160, fallback: TitleArt(title: item.name)),
            ),
          ),
          const SizedBox(width: 24),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: Zt.title.copyWith(fontSize: 26)),
              if (meta.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(meta, maxLines: 1, overflow: TextOverflow.ellipsis, style: Zt.meta),
              ],
              if (item.overview != null) ...[
                const SizedBox(height: 10),
                Text(item.overview!, maxLines: 2, overflow: TextOverflow.ellipsis, style: Zt.body.copyWith(fontSize: 20)),
              ],
            ]),
          ),
        ]),
      ),
    );
  }
}
