import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show PlatformDispatcher;

import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// On-device "Pocket-lite" home news: direct outlet RSS + local interest scoring.
///
/// Built-in tags pull topic RSS (Verge, BoxingScene, YouTube recipes, …).
/// Google News RSS is only a backup / custom-tag / local-city filler.

enum HomeNewsTopic {
  ai,
  discoveries,
  itBusiness,
  dating,
  cooking,
  health,
  local,
  politics,
  boxing,
}

/// User-facing tag chip (built-in topic or custom Google News query).
class HomeNewsTag {
  const HomeNewsTag({
    required this.id,
    required this.label,
    this.topic,
  });

  final String id;
  final String label;

  /// Built-in topic mapping; null ⇒ custom search tag.
  final HomeNewsTopic? topic;

  bool get isCustom => topic == null || id.startsWith('custom:');

  static const catalog = <HomeNewsTag>[
    HomeNewsTag(id: 'dating', label: 'Dating', topic: HomeNewsTopic.dating),
    HomeNewsTag(id: 'ai', label: 'AI', topic: HomeNewsTopic.ai),
    HomeNewsTag(id: 'boxing', label: 'Boxing', topic: HomeNewsTopic.boxing),
    HomeNewsTag(id: 'politics', label: 'Politics', topic: HomeNewsTopic.politics),
    HomeNewsTag(id: 'health', label: 'Healthcare', topic: HomeNewsTopic.health),
    HomeNewsTag(
      id: 'discoveries',
      label: 'Science',
      topic: HomeNewsTopic.discoveries,
    ),
    HomeNewsTag(
      id: 'startups',
      label: 'Startups',
      topic: HomeNewsTopic.itBusiness,
    ),
    HomeNewsTag(id: 'cooking', label: 'Recipes', topic: HomeNewsTopic.cooking),
    HomeNewsTag(id: 'mit', label: 'MIT', topic: HomeNewsTopic.discoveries),
    HomeNewsTag(id: 'local', label: 'Local', topic: HomeNewsTopic.local),
  ];

  /// Chips shown by default next to “For you”.
  static const defaultActiveIds = [
    'dating',
    'ai',
    'boxing',
  ];

  /// Built-ins offered in the “+” dialog (not already-active defaults).
  static const plusSuggestIds = [
    'politics',
    'health',
    'discoveries',
    'startups',
  ];

  static HomeNewsTag? builtIn(String id) {
    for (final t in catalog) {
      if (t.id == id) return t;
    }
    return null;
  }

  static HomeNewsTag custom(String label) {
    final clean = label.trim().replaceAll(RegExp(r'\s+'), ' ');
    final slug = clean.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-');
    return HomeNewsTag(
      id: 'custom:$slug',
      label: clean,
    );
  }

  static HomeNewsTag resolve(String id, {String? label}) {
    return builtIn(id) ??
        HomeNewsTag(
          id: id,
          label: label ??
              (id.startsWith('custom:')
                  ? id.substring('custom:'.length).replaceAll('-', ' ')
                  : id),
        );
  }
}

class HomeNewsFeed {
  const HomeNewsFeed({
    required this.id,
    required this.url,
    required this.source,
    required this.topic,
  });

  final String id;
  final String url;
  final String source;
  final HomeNewsTopic topic;
}

/// User-added RSS/Atom outlet (persisted in [HomeNewsPrefs]).
class HomeNewsCustomFeed {
  const HomeNewsCustomFeed({
    required this.id,
    required this.url,
    required this.source,
    this.topic = HomeNewsTopic.discoveries,
  });

  final String id;
  final String url;
  final String source;
  final HomeNewsTopic topic;

  HomeNewsFeed toFeed() => HomeNewsFeed(
        id: id,
        url: url,
        source: source,
        topic: topic,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url,
        'source': source,
        'topic': topic.name,
      };

  static HomeNewsCustomFeed? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final id = '${raw['id'] ?? ''}'.trim();
    final url = '${raw['url'] ?? ''}'.trim();
    final source = '${raw['source'] ?? ''}'.trim();
    if (id.isEmpty || url.isEmpty || source.isEmpty) return null;
    final topicName = '${raw['topic'] ?? ''}'.trim();
    final topic = HomeNewsTopic.values.firstWhere(
      (t) => t.name == topicName,
      orElse: () => HomeNewsTopic.discoveries,
    );
    return HomeNewsCustomFeed(
      id: id,
      url: url,
      source: source,
      topic: topic,
    );
  }

  static HomeNewsCustomFeed create({
    required String source,
    required String url,
    HomeNewsTopic topic = HomeNewsTopic.discoveries,
  }) {
    final cleanName = source.trim().replaceAll(RegExp(r'\s+'), ' ');
    final slug = cleanName
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    final stamp = DateTime.now().millisecondsSinceEpoch;
    return HomeNewsCustomFeed(
      id: 'customfeed:${slug.isEmpty ? 'feed' : slug}-$stamp',
      url: normalizeFeedUrl(url),
      source: cleanName,
      topic: topic,
    );
  }
}

/// Accept `example.com/rss` → `https://example.com/rss`.
String normalizeFeedUrl(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return s;
  if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(s)) {
    s = 'https://$s';
  }
  return s;
}

bool isPlausibleFeedUrl(String raw) {
  final uri = Uri.tryParse(normalizeFeedUrl(raw));
  if (uri == null) return false;
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  if (uri.host.trim().isEmpty) return false;
  return true;
}

class HomeNewsDiscoveredFeed {
  const HomeNewsDiscoveredFeed({
    required this.url,
    required this.title,
    this.itemCount = 0,
  });

  final String url;
  final String title;
  final int itemCount;
}

class HomeNewsDiscoveryResult {
  const HomeNewsDiscoveryResult({
    required this.query,
    required this.siteUrl,
    this.siteTitle,
    this.feeds = const [],
    this.error,
  });

  final String query;
  final String siteUrl;
  final String? siteTitle;
  final List<HomeNewsDiscoveredFeed> feeds;
  final String? error;

  bool get canUse => feeds.isNotEmpty;
}

/// Find RSS/Atom feeds from a website name or homepage URL.
class HomeNewsFeedDiscovery {
  HomeNewsFeedDiscovery._();

  static const _ua =
      'PrivetHomeNews/1.0 (+https://messenger.banderdog.com)';

  static Future<HomeNewsDiscoveryResult> discover(String rawInput) async {
    final query = rawInput.trim();
    if (query.isEmpty) {
      return const HomeNewsDiscoveryResult(
        query: '',
        siteUrl: '',
        error: 'Enter a website like news.am',
      );
    }
    final siteUri = _siteUriFromInput(query);
    if (siteUri == null) {
      return HomeNewsDiscoveryResult(
        query: query,
        siteUrl: '',
        error: 'That does not look like a website address',
      );
    }

    // Direct feed URL pasted by the user (or a path that already is a feed).
    final direct = await _probeFeed(siteUri);
    if (direct != null) {
      return HomeNewsDiscoveryResult(
        query: query,
        siteUrl: siteUri.origin,
        siteTitle: direct.title,
        feeds: [direct],
      );
    }

    String? siteTitle;
    final candidates = <String>{};
    try {
      final page = await http
          .get(
            siteUri,
            headers: const {
              'User-Agent': _ua,
              'Accept': 'text/html,application/xhtml+xml;q=0.9,*/*;q=0.8',
            },
          )
          .timeout(const Duration(seconds: 12));
      if (page.statusCode >= 200 && page.statusCode < 400) {
        final body = page.body;
        siteTitle = _pageTitle(body) ?? siteTitle;
        for (final href in _extractFeedHrefs(body, siteUri)) {
          candidates.add(href);
        }
      }
    } catch (_) {
      // Still try common paths below.
    }

    for (final path in _commonFeedPaths(siteUri)) {
      candidates.add(siteUri.replace(path: path, query: '').toString());
    }

    if (candidates.isEmpty) {
      return HomeNewsDiscoveryResult(
        query: query,
        siteUrl: siteUri.toString(),
        siteTitle: siteTitle,
        error: 'Could not reach the site or find an RSS link',
      );
    }

    final found = <HomeNewsDiscoveredFeed>[];
    final seen = <String>{};
    final probes = await Future.wait(
      candidates.map((url) async {
        final uri = Uri.tryParse(url);
        if (uri == null) return null;
        return _probeFeed(uri);
      }),
    );
    for (final feed in probes) {
      if (feed == null) continue;
      final key = feed.url.toLowerCase();
      if (!seen.add(key)) continue;
      found.add(feed);
    }
    found.sort((a, b) => b.itemCount.compareTo(a.itemCount));

    if (found.isEmpty) {
      return HomeNewsDiscoveryResult(
        query: query,
        siteUrl: siteUri.toString(),
        siteTitle: siteTitle,
        error: 'No RSS / Atom feed on this site — cannot add it',
      );
    }
    return HomeNewsDiscoveryResult(
      query: query,
      siteUrl: siteUri.toString(),
      siteTitle: siteTitle,
      feeds: found,
    );
  }

  static Uri? _siteUriFromInput(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return null;
    // Bare words without a dot are not websites ("vox").
    if (!s.contains('.') && !s.contains('/') && !s.contains(':')) {
      return null;
    }
    s = normalizeFeedUrl(s);
    final uri = Uri.tryParse(s);
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    return uri;
  }

  static bool _pathLooksLikeFeed(String path) {
    final p = path.toLowerCase();
    return p.contains('rss') ||
        p.contains('atom') ||
        p.endsWith('.xml') ||
        p.contains('/feed');
  }

  static List<String> _commonFeedPaths(Uri site) {
    final paths = <String>{
      '/rss',
      '/rss.xml',
      '/feed',
      '/feed.xml',
      '/atom.xml',
      '/index.xml',
      '/feeds/posts/default',
      '/rss/index.xml',
    };
    final segs = site.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segs.isNotEmpty) {
      final first = segs.first;
      // Language or section roots: /ru → /ru/rss
      if (first.length <= 5) {
        paths.add('/$first/rss');
        paths.add('/$first/feed');
        paths.add('/$first/atom.xml');
      }
    }
    return paths.toList();
  }

  static Iterable<String> _extractFeedHrefs(String html, Uri base) sync* {
    final doc = html_parser.parse(html);
    for (final link in doc.querySelectorAll('link')) {
      final rel = (link.attributes['rel'] ?? '').toLowerCase();
      final type = (link.attributes['type'] ?? '').toLowerCase();
      final href = (link.attributes['href'] ?? '').trim();
      if (href.isEmpty) continue;
      final feedType = type.contains('rss') ||
          type.contains('atom') ||
          type.contains('xml');
      final feedRel = rel.contains('alternate') ||
          rel.contains('feed') ||
          rel.contains('rss');
      if (feedType || (feedRel && _pathLooksLikeFeed(href))) {
        final abs = base.resolve(href).toString();
        if (isPlausibleFeedUrl(abs)) yield abs;
      }
    }
    for (final a in doc.querySelectorAll('a[href]')) {
      final href = (a.attributes['href'] ?? '').trim();
      if (href.isEmpty) continue;
      final text = a.text.trim().toLowerCase();
      final hay = '$href $text';
      if (!RegExp(r'rss|atom|/feed', caseSensitive: false).hasMatch(hay)) {
        continue;
      }
      final abs = base.resolve(href).toString();
      if (isPlausibleFeedUrl(abs)) yield abs;
    }
  }

  static String? _pageTitle(String html) {
    final doc = html_parser.parse(html);
    final t = doc.querySelector('title')?.text.trim();
    if (t == null || t.isEmpty) return null;
    return t.replaceAll(RegExp(r'\s+'), ' ');
  }

  static Future<HomeNewsDiscoveredFeed?> _probeFeed(Uri uri) async {
    try {
      final res = await http
          .get(
            uri,
            headers: const {
              'User-Agent': _ua,
              'Accept':
                  'application/rss+xml, application/atom+xml, application/xml, text/xml, */*',
            },
          )
          .timeout(const Duration(seconds: 10));
      if (res.statusCode < 200 || res.statusCode >= 400) return null;
      final body = res.body;
      if (!_looksLikeFeedXml(body)) return null;
      final items = HomeNewsService.parseFeedXml(
        body,
        source: 'probe',
        topic: HomeNewsTopic.discoveries,
      );
      // Accept even empty-but-valid channel shells if XML clearly is a feed.
      final title = _feedTitle(body) ?? uri.host;
      return HomeNewsDiscoveredFeed(
        url: uri.toString(),
        title: title,
        itemCount: items.length,
      );
    } catch (_) {
      return null;
    }
  }

  static bool _looksLikeFeedXml(String body) {
    final head = body.length > 4000 ? body.substring(0, 4000) : body;
    final lower = head.toLowerCase();
    return lower.contains('<rss') ||
        lower.contains('<feed') ||
        lower.contains('<rdf:rdf') ||
        (lower.contains('<channel') && lower.contains('<item'));
  }

  static String? _feedTitle(String xml) {
    final channel = RegExp(
      r'<channel[^>]*>[\s\S]*?<title[^>]*>([\s\S]*?)</title>',
      caseSensitive: false,
    ).firstMatch(xml);
    final atom = RegExp(
      r'<feed[^>]*>[\s\S]*?<title[^>]*>([\s\S]*?)</title>',
      caseSensitive: false,
    ).firstMatch(xml);
    final raw = (channel ?? atom)?.group(1);
    if (raw == null) return null;
    final cleaned = raw
        .replaceAll(RegExp(r'<!\[CDATA\[|\]\]>'), '')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .trim();
    if (cleaned.isEmpty) return null;
    return cleaned.replaceAll(RegExp(r'\s+'), ' ');
  }
}

/// Built-in outlets for the sources settings UI (unique [HomeNewsFeed.source]).
class HomeNewsOutlet {
  const HomeNewsOutlet({
    required this.source,
    required this.feedIds,
  });

  final String source;
  final List<String> feedIds;
}

List<HomeNewsOutlet> homeNewsBuiltInOutlets({String? languageCode}) {
  final lang = languageCode ??
      PlatformDispatcher.instance.locale.languageCode.toLowerCase();
  final order = <String>[];
  final ids = <String, List<String>>{};
  for (final feed in homeNewsFeedsForLocale(lang)) {
    if (!ids.containsKey(feed.source)) {
      order.add(feed.source);
      ids[feed.source] = <String>[];
    }
    ids[feed.source]!.add(feed.id);
  }
  return [
    for (final source in order)
      HomeNewsOutlet(source: source, feedIds: ids[source]!),
  ];
}

const List<HomeNewsFeed> kDefaultHomeNewsFeeds = [
  HomeNewsFeed(
    id: 'verge_ai',
    url: 'https://www.theverge.com/rss/ai-artificial-intelligence/index.xml',
    source: 'The Verge',
    topic: HomeNewsTopic.ai,
  ),
  HomeNewsFeed(
    id: 'tc_ai',
    url: 'https://techcrunch.com/category/artificial-intelligence/feed/',
    source: 'TechCrunch',
    topic: HomeNewsTopic.ai,
  ),
  HomeNewsFeed(
    id: 'mit_ai',
    url:
        'https://www.technologyreview.com/topic/artificial-intelligence/feed',
    source: 'MIT Technology Review',
    topic: HomeNewsTopic.discoveries,
  ),
  HomeNewsFeed(
    id: 'ars_ai',
    url: 'https://arstechnica.com/ai/feed/',
    source: 'Ars Technica',
    topic: HomeNewsTopic.discoveries,
  ),
  HomeNewsFeed(
    id: 'wired_ai',
    url: 'https://www.wired.com/feed/tag/ai/latest/rss',
    source: 'WIRED',
    topic: HomeNewsTopic.discoveries,
  ),
  HomeNewsFeed(
    id: 'vox',
    url: 'https://www.vox.com/rss/index.xml',
    source: 'Vox',
    topic: HomeNewsTopic.itBusiness,
  ),
  HomeNewsFeed(
    id: 'tc_startups',
    url: 'https://techcrunch.com/category/startups/feed/',
    source: 'TechCrunch Startups',
    topic: HomeNewsTopic.itBusiness,
  ),
  HomeNewsFeed(
    id: 'tc_dating',
    url: 'https://techcrunch.com/tag/dating/feed/',
    source: 'TechCrunch · Dating',
    topic: HomeNewsTopic.dating,
  ),
  HomeNewsFeed(
    id: 'tc_online_dating',
    url: 'https://techcrunch.com/tag/online-dating/feed/',
    source: 'TechCrunch · Online Dating',
    topic: HomeNewsTopic.dating,
  ),
  HomeNewsFeed(
    id: 'verge_relationships',
    url: 'https://www.theverge.com/rss/relationship/index.xml',
    source: 'The Verge · Relationships',
    topic: HomeNewsTopic.dating,
  ),
  HomeNewsFeed(
    id: 'bbc_health',
    url: 'https://feeds.bbci.co.uk/news/health/rss.xml',
    source: 'BBC Health',
    topic: HomeNewsTopic.health,
  ),
  HomeNewsFeed(
    id: 'guardian_health',
    url: 'https://www.theguardian.com/society/health/rss',
    source: 'The Guardian',
    topic: HomeNewsTopic.health,
  ),
  HomeNewsFeed(
    id: 'bbc_politics',
    url: 'https://feeds.bbci.co.uk/news/politics/rss.xml',
    source: 'BBC Politics',
    topic: HomeNewsTopic.politics,
  ),
  HomeNewsFeed(
    id: 'guardian_politics',
    url: 'https://www.theguardian.com/politics/rss',
    source: 'The Guardian',
    topic: HomeNewsTopic.politics,
  ),
  HomeNewsFeed(
    id: 'boxingscene',
    url: 'https://www.boxingscene.com/rss',
    source: 'BoxingScene',
    topic: HomeNewsTopic.boxing,
  ),
  HomeNewsFeed(
    id: 'boxingnews24',
    url: 'https://www.boxingnews24.com/feed',
    source: 'Boxing News 24',
    topic: HomeNewsTopic.boxing,
  ),
  HomeNewsFeed(
    id: 'badlefthook',
    url: 'https://www.badlefthook.com/rss/index.xml',
    source: 'Bad Left Hook',
    topic: HomeNewsTopic.boxing,
  ),
  HomeNewsFeed(
    id: 'secondsout',
    url: 'https://www.secondsout.com/rss',
    source: 'SecondsOut',
    topic: HomeNewsTopic.boxing,
  ),
  HomeNewsFeed(
    id: 'sky_boxing',
    url: 'https://www.skysports.com/rss/12040',
    source: 'Sky Sports Boxing',
    topic: HomeNewsTopic.boxing,
  ),
];

/// English YouTube recipe channels.
const List<HomeNewsFeed> kEnglishRecipeFeeds = [
  HomeNewsFeed(
    id: 'yt_bonappetit',
    url:
        'https://www.youtube.com/feeds/videos.xml?channel_id=UCbpMy0Fg74eXXkvxJrtEn3w',
    source: 'Bon Appétit',
    topic: HomeNewsTopic.cooking,
  ),
  HomeNewsFeed(
    id: 'yt_joshua',
    url:
        'https://www.youtube.com/feeds/videos.xml?channel_id=UCUAg71CJEvFdOnujmep1Svw',
    source: 'Joshua Weissman',
    topic: HomeNewsTopic.cooking,
  ),
  HomeNewsFeed(
    id: 'yt_foodwishes',
    url:
        'https://www.youtube.com/feeds/videos.xml?channel_id=UC4tAgeVdaNB5vD_mBoxg50w',
    source: 'Food Wishes',
    topic: HomeNewsTopic.cooking,
  ),
];

/// Russian YouTube recipe channels (e.g. «В гостях у Вани»).
const List<HomeNewsFeed> kRussianRecipeFeeds = [
  HomeNewsFeed(
    id: 'yt_vani_recipes',
    url:
        'https://www.youtube.com/feeds/videos.xml?channel_id=UCpXsZ0ntv2szSaG3LzWI6OA',
    source: 'Рецепты в гостях у Вани',
    topic: HomeNewsTopic.cooking,
  ),
  HomeNewsFeed(
    id: 'yt_vani',
    url:
        'https://www.youtube.com/feeds/videos.xml?channel_id=UC7QsZ3W9E4YgT3lk_4BL_iQ',
    source: 'В гостях у Вани',
    topic: HomeNewsTopic.cooking,
  ),
  HomeNewsFeed(
    id: 'yt_vani_alt',
    url:
        'https://www.youtube.com/feeds/videos.xml?channel_id=UCbowfrg4LFHU6J36UThi7Kg',
    source: 'В Гостях у Вани',
    topic: HomeNewsTopic.cooking,
  ),
];

List<HomeNewsFeed> homeNewsFeedsForLocale(String languageCode) {
  final recipes =
      languageCode.toLowerCase().startsWith('ru')
          ? kRussianRecipeFeeds
          : kEnglishRecipeFeeds;
  return [...kDefaultHomeNewsFeeds, ...recipes];
}

class HomeNewsItem {
  const HomeNewsItem({
    required this.id,
    required this.title,
    required this.url,
    required this.source,
    required this.topic,
    required this.publishedAt,
    this.imageUrl,
    this.summary,
    this.isVideo = false,
  });

  final String id;
  final String title;
  final String url;
  final String source;
  final HomeNewsTopic topic;
  final DateTime publishedAt;
  final String? imageUrl;
  final String? summary;

  /// YouTube (or other) video recipe / clip — show play affordance.
  final bool isVideo;

  HomeNewsItem copyWith({String? imageUrl, bool? isVideo}) => HomeNewsItem(
        id: id,
        title: title,
        url: url,
        source: source,
        topic: topic,
        publishedAt: publishedAt,
        imageUrl: imageUrl ?? this.imageUrl,
        summary: summary,
        isVideo: isVideo ?? this.isVideo,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'url': url,
        'source': source,
        'topic': topic.name,
        'publishedAt': publishedAt.toIso8601String(),
        'imageUrl': imageUrl,
        'summary': summary,
        'isVideo': isVideo,
      };

  static HomeNewsItem? fromJson(Map<String, dynamic>? raw) {
    if (raw == null) return null;
    final id = (raw['id'] as String?)?.trim() ?? '';
    final title = (raw['title'] as String?)?.trim() ?? '';
    final url = (raw['url'] as String?)?.trim() ?? '';
    if (id.isEmpty || title.isEmpty || url.isEmpty) return null;
    final topicName = raw['topic'] as String? ?? HomeNewsTopic.ai.name;
    final topic = HomeNewsTopic.values.firstWhere(
      (t) => t.name == topicName,
      orElse: () => HomeNewsTopic.ai,
    );
    final published = DateTime.tryParse(raw['publishedAt'] as String? ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    final isVideo = raw['isVideo'] == true || _looksLikeYoutube(url);
    return HomeNewsItem(
      id: id,
      title: title,
      url: url,
      source: (raw['source'] as String?)?.trim() ?? 'News',
      topic: topic,
      publishedAt: published.toUtc(),
      imageUrl: (raw['imageUrl'] as String?)?.trim() ??
          (isVideo ? _youtubeThumb(url) : null),
      summary: (raw['summary'] as String?)?.trim(),
      isVideo: isVideo,
    );
  }

  static bool _looksLikeYoutube(String url) {
    final u = url.toLowerCase();
    return u.contains('youtube.com/') || u.contains('youtu.be/');
  }

  static String? _youtubeThumb(String url) {
    final id = _youtubeId(url);
    if (id == null) return null;
    return 'https://i.ytimg.com/vi/$id/hqdefault.jpg';
  }

  static String? _youtubeId(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    if (uri.host.contains('youtu.be')) {
      final id = uri.pathSegments.isEmpty ? null : uri.pathSegments.first;
      return (id != null && id.isNotEmpty) ? id : null;
    }
    return uri.queryParameters['v'];
  }
}

class HomeNewsPrefs {
  HomeNewsPrefs({
    Map<String, double>? sourceWeights,
    Map<String, double>? keywordWeights,
    Map<String, double>? topicWeights,
    Set<String>? dismissedIds,
    Set<String>? likedIds,
    List<String>? activeTagIds,
    Map<String, String>? customTagLabels,
    this.selectedTagId,
    this.localNewsEnabled = true,
    Set<String>? disabledFeedIds,
    List<HomeNewsCustomFeed>? customFeeds,
  })  : sourceWeights = sourceWeights ?? {},
        keywordWeights = keywordWeights ?? {},
        topicWeights = topicWeights ??
            {
              for (final t in HomeNewsTopic.values) t.name: 1.0,
            },
        dismissedIds = dismissedIds ?? {},
        likedIds = likedIds ?? {},
        activeTagIds = activeTagIds ??
            List<String>.from(HomeNewsTag.defaultActiveIds),
        customTagLabels = customTagLabels ?? {},
        disabledFeedIds = disabledFeedIds ?? {},
        customFeeds = customFeeds ?? const [];

  final Map<String, double> sourceWeights;
  final Map<String, double> keywordWeights;
  final Map<String, double> topicWeights;
  final Set<String> dismissedIds;
  final Set<String> likedIds;

  /// Ordered tag chip ids shown in the dock header.
  final List<String> activeTagIds;

  /// Labels for `custom:…` tags.
  final Map<String, String> customTagLabels;

  /// Selected chip; null / `forYou` ⇒ mixed “For you” feed.
  final String? selectedTagId;

  /// When true, pull a Google News RSS slice for the weather city.
  final bool localNewsEnabled;

  /// Built-in [HomeNewsFeed.id] values the user turned off.
  final Set<String> disabledFeedIds;

  /// User-added RSS/Atom outlets.
  final List<HomeNewsCustomFeed> customFeeds;

  List<HomeNewsTag> get activeTags => [
        for (final id in activeTagIds)
          HomeNewsTag.resolve(id, label: customTagLabels[id]),
      ];

  HomeNewsTag? get selectedTag {
    final id = selectedTagId;
    if (id == null || id.isEmpty || id == 'forYou') return null;
    return HomeNewsTag.resolve(id, label: customTagLabels[id]);
  }

  bool isOutletEnabled(HomeNewsOutlet outlet) =>
      outlet.feedIds.every((id) => !disabledFeedIds.contains(id));

  /// Lowercase source labels for disabled built-in outlets.
  Set<String> disabledSourceKeys({String? languageCode}) {
    final keys = <String>{};
    final lang = languageCode ??
        PlatformDispatcher.instance.locale.languageCode.toLowerCase();
    for (final feed in homeNewsFeedsForLocale(lang)) {
      if (disabledFeedIds.contains(feed.id)) {
        keys.add(feed.source.toLowerCase());
      }
    }
    return keys;
  }

  Set<String> get customSourceKeys => {
        for (final feed in customFeeds) feed.source.toLowerCase(),
      };

  HomeNewsPrefs copy() => HomeNewsPrefs(
        sourceWeights: Map<String, double>.from(sourceWeights),
        keywordWeights: Map<String, double>.from(keywordWeights),
        topicWeights: Map<String, double>.from(topicWeights),
        dismissedIds: Set<String>.from(dismissedIds),
        likedIds: Set<String>.from(likedIds),
        activeTagIds: List<String>.from(activeTagIds),
        customTagLabels: Map<String, String>.from(customTagLabels),
        selectedTagId: selectedTagId,
        localNewsEnabled: localNewsEnabled,
        disabledFeedIds: Set<String>.from(disabledFeedIds),
        customFeeds: List<HomeNewsCustomFeed>.from(customFeeds),
      );

  HomeNewsPrefs copyWith({
    Map<String, double>? sourceWeights,
    Map<String, double>? keywordWeights,
    Map<String, double>? topicWeights,
    Set<String>? dismissedIds,
    Set<String>? likedIds,
    List<String>? activeTagIds,
    Map<String, String>? customTagLabels,
    Object? selectedTagId = _copyWithKeep,
    bool? localNewsEnabled,
    Set<String>? disabledFeedIds,
    List<HomeNewsCustomFeed>? customFeeds,
  }) {
    return HomeNewsPrefs(
      sourceWeights: sourceWeights ?? Map<String, double>.from(this.sourceWeights),
      keywordWeights:
          keywordWeights ?? Map<String, double>.from(this.keywordWeights),
      topicWeights: topicWeights ?? Map<String, double>.from(this.topicWeights),
      dismissedIds: dismissedIds ?? Set<String>.from(this.dismissedIds),
      likedIds: likedIds ?? Set<String>.from(this.likedIds),
      activeTagIds: activeTagIds ?? List<String>.from(this.activeTagIds),
      customTagLabels:
          customTagLabels ?? Map<String, String>.from(this.customTagLabels),
      selectedTagId: identical(selectedTagId, _copyWithKeep)
          ? this.selectedTagId
          : selectedTagId as String?,
      localNewsEnabled: localNewsEnabled ?? this.localNewsEnabled,
      disabledFeedIds:
          disabledFeedIds ?? Set<String>.from(this.disabledFeedIds),
      customFeeds: customFeeds ?? List<HomeNewsCustomFeed>.from(this.customFeeds),
    );
  }

  Map<String, dynamic> toJson() => {
        'sourceWeights': sourceWeights,
        'keywordWeights': keywordWeights,
        'topicWeights': topicWeights,
        'dismissedIds': dismissedIds.toList(),
        'likedIds': likedIds.toList(),
        'activeTagIds': activeTagIds,
        'customTagLabels': customTagLabels,
        'selectedTagId': selectedTagId,
        'localNewsEnabled': localNewsEnabled,
        'disabledFeedIds': disabledFeedIds.toList(),
        'customFeeds': customFeeds.map((e) => e.toJson()).toList(),
      };

  static HomeNewsPrefs fromJson(String? raw) {
    if (raw == null || raw.isEmpty) return HomeNewsPrefs();
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      var tags = ((map['activeTagIds'] as List?) ?? const [])
          .map((e) => '$e')
          .where((e) => e.isNotEmpty)
          .toList();
      // Migrate previous stock chip set → Dating / AI / Boxing.
      const legacyDefaults = {
        'dating',
        'ai',
        'politics',
        'boxing',
        'cooking',
        'mit',
      };
      if (tags.toSet().containsAll(legacyDefaults) &&
          tags.toSet().difference(legacyDefaults).isEmpty) {
        tags = List<String>.from(HomeNewsTag.defaultActiveIds);
      }
      final custom = <String, String>{};
      final rawCustom = map['customTagLabels'];
      if (rawCustom is Map) {
        rawCustom.forEach((k, v) {
          final key = '$k'.trim();
          final label = '$v'.trim();
          if (key.isNotEmpty && label.isNotEmpty) custom[key] = label;
        });
      }
      final customFeeds = <HomeNewsCustomFeed>[];
      final rawFeeds = map['customFeeds'];
      if (rawFeeds is List) {
        for (final entry in rawFeeds) {
          final feed = HomeNewsCustomFeed.fromJson(entry);
          if (feed != null) customFeeds.add(feed);
        }
      }
      return HomeNewsPrefs(
        sourceWeights: _stringDoubleMap(map['sourceWeights']),
        keywordWeights: _stringDoubleMap(map['keywordWeights']),
        topicWeights: {
          for (final t in HomeNewsTopic.values) t.name: 1.0,
          ..._stringDoubleMap(map['topicWeights']),
        },
        dismissedIds: ((map['dismissedIds'] as List?) ?? const [])
            .map((e) => '$e')
            .where((e) => e.isNotEmpty)
            .toSet(),
        likedIds: ((map['likedIds'] as List?) ?? const [])
            .map((e) => '$e')
            .where((e) => e.isNotEmpty)
            .toSet(),
        activeTagIds:
            tags.isEmpty ? List<String>.from(HomeNewsTag.defaultActiveIds) : tags,
        customTagLabels: custom,
        selectedTagId: (map['selectedTagId'] as String?)?.trim(),
        localNewsEnabled: map['localNewsEnabled'] != false,
        disabledFeedIds: ((map['disabledFeedIds'] as List?) ?? const [])
            .map((e) => '$e')
            .where((e) => e.isNotEmpty)
            .toSet(),
        customFeeds: customFeeds,
      );
    } catch (_) {
      return HomeNewsPrefs();
    }
  }

  static Map<String, double> _stringDoubleMap(dynamic raw) {
    if (raw is! Map) return {};
    final out = <String, double>{};
    raw.forEach((k, v) {
      final key = '$k'.trim().toLowerCase();
      if (key.isEmpty) return;
      final n = v is num ? v.toDouble() : double.tryParse('$v');
      if (n == null) return;
      out[key] = n.clamp(-8.0, 8.0);
    });
    return out;
  }
}

const Object _copyWithKeep = Object();

class HomeNewsService {
  HomeNewsService._();

  static const _cacheKey = 'privet_home_news_cache_v6';
  static const _cacheAtKey = 'privet_home_news_cache_at_v6';
  static const _prefsKey = 'privet_home_news_prefs';
  static const cacheTtl = Duration(minutes: 30);

  static String get _deviceLang =>
      PlatformDispatcher.instance.locale.languageCode.toLowerCase();

  static final _rng = math.Random();

  static const _seedKeywords = <HomeNewsTopic, List<String>>{
    HomeNewsTopic.ai: [
      'ai',
      'llm',
      'gpt',
      'openai',
      'anthropic',
      'claude',
      'gemini',
      'model',
      'chatgpt',
      'machine learning',
      'neural',
    ],
    HomeNewsTopic.discoveries: [
      'research',
      'scientists',
      'discovery',
      'breakthrough',
      'study',
      'paper',
      'quantum',
      'biology',
      'space',
    ],
    HomeNewsTopic.itBusiness: [
      'startup',
      'funding',
      'ipo',
      'acquisition',
      'venture',
      'saas',
      'cloud',
      'enterprise',
      'valuation',
    ],
    HomeNewsTopic.dating: [
      'dating',
      'tinder',
      'bumble',
      'hinge',
      'match group',
      'relationship',
      'romance',
    ],
    HomeNewsTopic.cooking: [
      'recipe',
      'cook',
      'food',
      'kitchen',
      'chef',
      'baking',
      'dinner',
      'restaurant',
    ],
    HomeNewsTopic.health: [
      'health',
      'hospital',
      'doctor',
      'medical',
      'vaccine',
      'cancer',
      'mental',
      'wellness',
    ],
    HomeNewsTopic.local: [
      'city',
      'mayor',
      'local',
      'region',
      'downtown',
      'resident',
    ],
    HomeNewsTopic.politics: [
      'election',
      'president',
      'parliament',
      'minister',
      'senate',
      'vote',
      'policy',
      'government',
    ],
    HomeNewsTopic.boxing: [
      'boxing',
      'boxer',
      'heavyweight',
      'title fight',
      'knockout',
      'ufc',
      'bout',
    ],
  };

  static Future<HomeNewsPrefs> loadPrefs([SharedPreferences? prefs]) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    return HomeNewsPrefs.fromJson(p.getString(_prefsKey));
  }

  static Future<void> savePrefs(HomeNewsPrefs prefs) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_prefsKey, jsonEncode(prefs.toJson()));
  }

  static Future<void> clearCache() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_cacheKey);
    await prefs.remove(_cacheAtKey);
  }

  static Future<List<HomeNewsItem>> loadStories({
    required HomeNewsPrefs prefs,
    int limit = 8,
    bool forceRefresh = false,
    Set<String> excludeIds = const {},
    bool enrich = true,
    String? cityName,
    String? country,
  }) async {
    if (forceRefresh) await clearCache();
    final selected = prefs.selectedTag;
    final focused = selected != null;
    // Focused tags (and custom queries) need a deep pool so we can fill 4–8.
    var pool = await _buildPool(
      prefs: prefs,
      cityName: cityName,
      country: country,
      forceRefresh: forceRefresh,
    );

    pool = _filterByTags(pool, prefs);
    pool = _dropDisabledSources(pool, prefs);
    if (selected?.id == 'mit') {
      pool = pool
          .where((e) => e.source.toLowerCase().contains('mit'))
          .toList();
      if (pool.length < limit && !prefs.disabledFeedIds.contains('mit_ai')) {
        final mit = await _fetchFeed(
          kDefaultHomeNewsFeeds.firstWhere((f) => f.id == 'mit_ai'),
        );
        pool = [...mit, ...pool];
      }
    }

    // Top up thin focused pools from Google News so Boxing/Dating/etc.
    // never stall at 1–2 cards.
    if (pool.length < limit) {
      final query = _backupQueryForTag(selected, cityName: cityName);
      if (query != null) {
        var extra = await _fetchGoogleNewsQuery(
          query,
          source: selected?.isCustom == true
              ? selected!.label
              : '${selected?.label ?? 'News'} · Google',
          topic: selected?.topic ?? HomeNewsTopic.discoveries,
        );
        if (selected?.isCustom == true) {
          extra = _filterByQueryTerms(extra, selected!.label);
        }
        final byId = {for (final e in pool) e.id: e};
        for (final e in extra) {
          byId.putIfAbsent(e.id, () => e);
        }
        pool = byId.values.toList();
        pool = _filterByTags(pool, prefs);
        if (selected?.id == 'mit') {
          // Keep MIT-only when that tag is selected; Google backup skipped above
          // unless query was MIT — already filtered.
        }
      }
    }

    final ranked = rank(
      pool,
      prefs: prefs,
      limit: math.max(limit * 4, limit + excludeIds.length),
      excludeIds: excludeIds,
      focusTopic: selected?.topic,
      // Focused tag: allow several cards from the same outlet.
      maxPerSource: focused ? 6 : 1,
      requireTopicDiversity: !focused,
    );

    var picked = _preferImages(ranked, limit);
    if (picked.length < limit && excludeIds.isNotEmpty) {
      picked = _preferImages(
        rank(
          pool,
          prefs: prefs,
          limit: limit * 4,
          focusTopic: selected?.topic,
          maxPerSource: focused ? 8 : 2,
          requireTopicDiversity: false,
        ),
        limit,
      );
    }
    // Absolute fill from remaining pool (no diversity) so the dock is full.
    if (picked.length < limit) {
      final seen = picked.map((e) => e.id).toSet();
      for (final item in pool) {
        if (picked.length >= limit) break;
        if (prefs.dismissedIds.contains(item.id)) continue;
        if (excludeIds.contains(item.id) && picked.isNotEmpty) continue;
        if (seen.contains(item.id)) continue;
        seen.add(item.id);
        picked.add(item);
      }
    }

    final out = picked.take(limit).toList();
    if (!enrich) return out;
    return enrichImages(out);
  }

  static String? _backupQueryForTag(
    HomeNewsTag? tag, {
    String? cityName,
  }) {
    if (tag == null) return null;
    if (tag.isCustom) return '"${tag.label}"';
    return switch (tag.id) {
      'boxing' => 'boxing OR prizefight OR "title fight" OR BoxRec',
      'dating' =>
        '"online dating" OR Tinder OR Bumble OR Hinge OR "dating app"',
      'cooking' => 'recipe OR cooking OR "easy dinner"',
      'politics' => 'politics OR election OR government',
      'ai' => 'artificial intelligence OR LLM OR OpenAI OR Anthropic',
      'mit' => '"MIT Technology Review" OR "Massachusetts Institute of Technology" AI',
      'health' => 'health OR medicine OR healthcare',
      'local' => cityName == null || cityName.isEmpty
          ? null
          : '"$cityName" news',
      'startups' => 'startup funding OR venture capital',
      'discoveries' => 'science breakthrough OR research discovery',
      _ => tag.label,
    };
  }

  static Future<List<HomeNewsItem>> _buildPool({
    required HomeNewsPrefs prefs,
    String? cityName,
    String? country,
    required bool forceRefresh,
  }) async {
    final selected = prefs.selectedTag;
    if (selected != null && selected.isCustom) {
      final raw = await _fetchGoogleNewsQuery(
        '"${selected.label}"',
        source: selected.label,
      );
      return _filterByQueryTerms(raw, selected.label);
    }
    if (selected?.topic == HomeNewsTopic.cooking) {
      // Always refresh recipe channels for the active language.
      return _dropDisabledSources(
        await _fetchFeeds(_feedsForPrefs(prefs, topic: HomeNewsTopic.cooking)),
        prefs,
      );
    }
    if (selected?.topic != null && selected?.id != 'mit') {
      final topicFeeds = _feedsForPrefs(prefs, topic: selected!.topic);
      var items = await _fetchFeeds(topicFeeds);
      if (items.length < 12) {
        final q = _backupQueryForTag(selected);
        if (q != null) {
          final extra = await _fetchGoogleNewsQuery(
            q,
            source: '${selected!.label} · Google',
            topic: selected.topic!,
          );
          final byId = {for (final e in items) e.id: e};
          for (final e in extra) {
            byId.putIfAbsent(e.id, () => e);
          }
          items = byId.values.toList();
        }
      }
      return _dropDisabledSources(items, prefs);
    }

    final cached = await _readCache(forceRefresh: forceRefresh);
    var items = cached ?? await _fetchAll(prefs);
    items = _dropDisabledSources(items, prefs);
    if (prefs.customFeeds.isNotEmpty) {
      final customItems =
          await _fetchFeeds(prefs.customFeeds.map((e) => e.toFeed()));
      if (customItems.isNotEmpty) {
        final byId = {for (final e in items) e.id: e};
        for (final e in customItems) {
          byId.putIfAbsent(e.id, () => e);
        }
        items = byId.values.toList();
      }
    }
    if (prefs.localNewsEnabled &&
        cityName != null &&
        cityName.trim().isNotEmpty) {
      final local = await _fetchLocalCityNews(
        city: cityName.trim(),
        country: country?.trim(),
      );
      if (local.isNotEmpty) {
        final byId = {for (final e in items) e.id: e};
        for (final e in local) {
          byId.putIfAbsent(e.id, () => e);
        }
        items = byId.values.toList();
      }
    }
    return items;
  }

  static List<HomeNewsFeed> _feedsForPrefs(
    HomeNewsPrefs prefs, {
    HomeNewsTopic? topic,
  }) {
    final builtIn = homeNewsFeedsForLocale(_deviceLang).where((f) {
      if (prefs.disabledFeedIds.contains(f.id)) return false;
      if (topic != null && f.topic != topic) return false;
      return true;
    });
    final custom = prefs.customFeeds
        .map((e) => e.toFeed())
        .where((f) => topic == null || f.topic == topic);
    return [...builtIn, ...custom];
  }

  static List<HomeNewsItem> _dropDisabledSources(
    List<HomeNewsItem> items,
    HomeNewsPrefs prefs,
  ) {
    if (prefs.disabledFeedIds.isEmpty) return items;
    final blocked = prefs.disabledSourceKeys(languageCode: _deviceLang);
    if (blocked.isEmpty) return items;
    return items
        .where((e) => !blocked.contains(e.source.toLowerCase()))
        .toList();
  }

  static List<HomeNewsItem> _preferImages(List<HomeNewsItem> ranked, int limit) {
    return [
      ...ranked.where((e) => e.imageUrl != null && e.imageUrl!.isNotEmpty),
      ...ranked.where((e) => e.imageUrl == null || e.imageUrl!.isEmpty),
    ].take(limit).toList();
  }

  /// Drop Google News junk that only matched loosely (e.g. "arduino" → burger).
  static List<HomeNewsItem> _filterByQueryTerms(
    List<HomeNewsItem> items,
    String query,
  ) {
    final terms = query
        .toLowerCase()
        .replaceAll(RegExp(r'[^\w\s+]'), ' ')
        .split(RegExp(r'\s+'))
        .map((t) => t.trim())
        .where((t) => t.length >= 3)
        .where((t) => !const {
              'and',
              'the',
              'for',
              'with',
              'from',
              'news',
            }.contains(t))
        .toList();
    if (terms.isEmpty) return items;
    return items.where((item) {
      final hay = item.title.toLowerCase();
      return terms.every(hay.contains);
    }).toList();
  }

  static List<HomeNewsItem> _filterByTags(
    List<HomeNewsItem> items,
    HomeNewsPrefs prefs,
  ) {
    final selected = prefs.selectedTag;
    if (selected != null) {
      if (selected.isCustom) {
        return _filterByQueryTerms(items, selected.label);
      }
      if (selected.id == 'mit') {
        return items
            .where((e) => e.source.toLowerCase().contains('mit'))
            .toList();
      }
      final topic = selected.topic;
      if (topic == null) return items;
      return items.where((e) => e.topic == topic).toList();
    }
    final allowed = <HomeNewsTopic>{};
    for (final tag in prefs.activeTags) {
      if (tag.topic != null) allowed.add(tag.topic!);
    }
    final customSources = prefs.customSourceKeys;
    if (allowed.isEmpty) return items;
    return items.where((e) {
      if (allowed.contains(e.topic)) return true;
      // User-added RSS always eligible in “For you”.
      return customSources.contains(e.source.toLowerCase());
    }).toList();
  }

  static List<HomeNewsItem> rank(
    List<HomeNewsItem> items, {
    required HomeNewsPrefs prefs,
    int limit = 8,
    Set<String> excludeIds = const {},
    HomeNewsTopic? focusTopic,
    int maxPerSource = 1,
    bool requireTopicDiversity = true,
  }) {
    final now = DateTime.now().toUtc();
    final scored = <({HomeNewsItem item, double score})>[];
    for (final item in items) {
      if (prefs.dismissedIds.contains(item.id)) continue;
      if (excludeIds.contains(item.id)) continue;
      scored.add((item: item, score: scoreItem(item, prefs: prefs, now: now)));
    }
    scored.sort((a, b) => b.score.compareTo(a.score));

    final out = <HomeNewsItem>[];
    final sourceCounts = <String, int>{};
    final usedTopics = <HomeNewsTopic>{};
    final reserves = <HomeNewsTopic, HomeNewsItem>{};

    bool tryAdd(HomeNewsItem item, {bool ignoreTopicCap = false}) {
      final key = item.source.toLowerCase();
      final count = sourceCounts[key] ?? 0;
      if (count >= maxPerSource) return false;
      if (requireTopicDiversity &&
          !ignoreTopicCap &&
          usedTopics.contains(item.topic) &&
          out.length + 1 < limit) {
        return false;
      }
      sourceCounts[key] = count + 1;
      usedTopics.add(item.topic);
      out.add(item);
      return true;
    }

    for (final entry in scored) {
      reserves.putIfAbsent(entry.item.topic, () => entry.item);
      if (out.length >= limit) continue;
      tryAdd(entry.item);
    }

    if (out.length < limit) {
      for (final entry in scored) {
        if (out.length >= limit) break;
        tryAdd(entry.item, ignoreTopicCap: true);
      }
    }

    void ensureTopic(HomeNewsTopic topic) {
      final reserve = reserves[topic];
      if (reserve == null) return;
      if (out.any((e) => e.topic == topic)) return;
      if (out.length < limit) {
        tryAdd(reserve, ignoreTopicCap: true);
        return;
      }
      final replaceAt = out.lastIndexWhere(
        (e) =>
            e.topic != HomeNewsTopic.dating &&
            e.topic != topic &&
            e.topic != HomeNewsTopic.cooking,
      );
      if (replaceAt < 0) return;
      final old = out[replaceAt];
      final oldKey = old.source.toLowerCase();
      sourceCounts[oldKey] = (sourceCounts[oldKey] ?? 1) - 1;
      usedTopics.remove(old.topic);
      out[replaceAt] = reserve;
      final newKey = reserve.source.toLowerCase();
      sourceCounts[newKey] = (sourceCounts[newKey] ?? 0) + 1;
      usedTopics.add(reserve.topic);
    }

    if (focusTopic == null && requireTopicDiversity) {
      ensureTopic(HomeNewsTopic.dating);
      ensureTopic(HomeNewsTopic.cooking);
      ensureTopic(HomeNewsTopic.politics);
      ensureTopic(HomeNewsTopic.boxing);
    }

    if (out.length > 1) {
      final head = List<HomeNewsItem>.from(out)..shuffle(_rng);
      return head.take(limit).toList();
    }
    return out;
  }

  static double scoreItem(
    HomeNewsItem item, {
    required HomeNewsPrefs prefs,
    DateTime? now,
  }) {
    final clock = now ?? DateTime.now().toUtc();
    final ageHours =
        clock.difference(item.publishedAt.toUtc()).inMinutes / 60.0;
    final recency = math.exp(-ageHours / 36.0) * 4.0;

    final topicBoost = (prefs.topicWeights[item.topic.name] ?? 1.0).clamp(0.2, 4.0);
    final sourceBoost =
        (prefs.sourceWeights[item.source.toLowerCase()] ?? 0.0).clamp(-4.0, 4.0);

    final title = item.title.toLowerCase();
    var keywordBoost = 0.0;
    for (final entry in prefs.keywordWeights.entries) {
      if (entry.key.isEmpty) continue;
      if (title.contains(entry.key)) {
        keywordBoost += entry.value;
      }
    }
    keywordBoost = keywordBoost.clamp(-4.0, 4.0);

    var seedBoost = 0.0;
    final seeds = _seedKeywords[item.topic] ?? const <String>[];
    for (final seed in seeds) {
      if (title.contains(seed)) seedBoost += 0.35;
    }
    // Soft seed for feed topic itself.
    seedBoost += 0.8;
    seedBoost = seedBoost.clamp(0.0, 3.0);

    final liked = prefs.likedIds.contains(item.id) ? 1.2 : 0.0;
    final imageBoost =
        (item.imageUrl != null && item.imageUrl!.isNotEmpty) ? 1.6 : 0.0;
    return recency +
        topicBoost +
        sourceBoost +
        keywordBoost +
        seedBoost +
        liked +
        imageBoost;
  }

  /// Fill missing thumbnails via `og:image` (TechCrunch RSS has no media).
  static Future<List<HomeNewsItem>> enrichImages(List<HomeNewsItem> items) async {
    final out = List<HomeNewsItem>.from(items);
    final pending = <int>[];
    for (var i = 0; i < out.length; i++) {
      final url = out[i].imageUrl;
      if (url == null || url.isEmpty) pending.add(i);
    }
    if (pending.isEmpty) return out;

    await Future.wait(pending.map((index) async {
      final found = await _fetchOgImage(out[index].url);
      if (found != null) {
        out[index] = out[index].copyWith(imageUrl: found);
      }
    }));

    // Persist enriched thumbs back into the article cache when possible.
    unawaited(_mergeImagesIntoCache(out));
    return out;
  }

  static Future<String?> _fetchOgImage(String articleUrl) async {
    try {
      final res = await http
          .get(
            Uri.parse(articleUrl),
            headers: const {
              'User-Agent':
                  'PrivetHomeNews/1.0 (+https://messenger.banderdog.com)',
              'Accept': 'text/html',
            },
          )
          .timeout(const Duration(seconds: 6));
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      final doc = html_parser.parse(res.body);
      for (final sel in const [
        'meta[property="og:image"]',
        'meta[property="og:image:secure_url"]',
        'meta[name="twitter:image"]',
      ]) {
        final content = doc.querySelector(sel)?.attributes['content']?.trim();
        if (_isHttpUrl(content)) return content;
      }
    } catch (_) {}
    return null;
  }

  static Future<void> _mergeImagesIntoCache(List<HomeNewsItem> enriched) async {
    try {
      final cached = await _readCache(forceRefresh: false);
      if (cached == null || cached.isEmpty) return;
      final byId = {for (final e in enriched) e.id: e.imageUrl};
      var changed = false;
      final next = cached.map((item) {
        final img = byId[item.id];
        if (img == null || img.isEmpty) return item;
        if (item.imageUrl == img) return item;
        changed = true;
        return item.copyWith(imageUrl: img);
      }).toList();
      if (changed) await _writeCache(next);
    } catch (_) {}
  }

  static HomeNewsPrefs applyOpen(HomeNewsPrefs prefs, HomeNewsItem item) {
    final next = prefs.copy();
    _bumpSource(next, item.source, 0.35);
    _bumpTopic(next, item.topic, 0.12);
    _bumpKeywords(next, item.title, 0.25);
    return next;
  }

  static HomeNewsPrefs applyLike(HomeNewsPrefs prefs, HomeNewsItem item) {
    final next = prefs.copy();
    next.likedIds.add(item.id);
    next.dismissedIds.remove(item.id);
    _bumpSource(next, item.source, 0.7);
    _bumpTopic(next, item.topic, 0.25);
    _bumpKeywords(next, item.title, 0.45);
    return next;
  }

  static HomeNewsPrefs applyHide(HomeNewsPrefs prefs, HomeNewsItem item) {
    final next = prefs.copy();
    next.dismissedIds.add(item.id);
    next.likedIds.remove(item.id);
    _bumpSource(next, item.source, -0.55);
    _bumpTopic(next, item.topic, -0.2);
    _bumpKeywords(next, item.title, -0.4);
    // Cap dismissed set growth.
    if (next.dismissedIds.length > 400) {
      final trimmed = next.dismissedIds.toList().reversed.take(300).toSet();
      next.dismissedIds
        ..clear()
        ..addAll(trimmed);
    }
    return next;
  }

  static void _bumpSource(HomeNewsPrefs prefs, String source, double delta) {
    final key = source.toLowerCase();
    prefs.sourceWeights[key] =
        ((prefs.sourceWeights[key] ?? 0.0) + delta).clamp(-8.0, 8.0);
  }

  static void _bumpTopic(HomeNewsPrefs prefs, HomeNewsTopic topic, double delta) {
    final key = topic.name;
    prefs.topicWeights[key] =
        ((prefs.topicWeights[key] ?? 1.0) + delta).clamp(0.2, 4.0);
  }

  static void _bumpKeywords(HomeNewsPrefs prefs, String title, double delta) {
    for (final token in tokenizeTitle(title)) {
      prefs.keywordWeights[token] =
          ((prefs.keywordWeights[token] ?? 0.0) + delta).clamp(-8.0, 8.0);
    }
    // Keep map bounded.
    if (prefs.keywordWeights.length > 250) {
      final entries = prefs.keywordWeights.entries.toList()
        ..sort((a, b) => b.value.abs().compareTo(a.value.abs()));
      prefs.keywordWeights
        ..clear()
        ..addEntries(entries.take(200));
    }
  }

  static Iterable<String> tokenizeTitle(String title) sync* {
    final cleaned = title
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\s\-]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final stop = {
      'a',
      'an',
      'the',
      'and',
      'or',
      'to',
      'of',
      'in',
      'on',
      'for',
      'with',
      'from',
      'by',
      'at',
      'is',
      'are',
      'was',
      'as',
      'it',
      'its',
      'this',
      'that',
      'new',
      'after',
      'into',
      'over',
      'under',
      'about',
      'how',
      'why',
      'what',
      'when',
      'who',
    };
    for (final part in cleaned.split(' ')) {
      if (part.length < 3 || stop.contains(part)) continue;
      yield part;
    }
  }

  static Future<List<HomeNewsItem>?> _readCache({
    required bool forceRefresh,
  }) async {
    if (forceRefresh) return null;
    final prefs = await SharedPreferences.getInstance();
    final atMs = prefs.getInt(_cacheAtKey);
    final raw = prefs.getString(_cacheKey);
    if (atMs == null || raw == null || raw.isEmpty) return null;
    final age = DateTime.now().millisecondsSinceEpoch - atMs;
    if (age > cacheTtl.inMilliseconds) return null;
    try {
      final list = (jsonDecode(raw) as List)
          .map((e) => HomeNewsItem.fromJson(e as Map<String, dynamic>?))
          .whereType<HomeNewsItem>()
          .toList();
      if (list.isEmpty) return null;
      return list;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeCache(List<HomeNewsItem> items) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _cacheKey,
      jsonEncode(items.map((e) => e.toJson()).toList()),
    );
    await prefs.setInt(_cacheAtKey, DateTime.now().millisecondsSinceEpoch);
  }

  static Future<List<HomeNewsItem>> _fetchAll(HomeNewsPrefs prefs) async {
    final items = await _fetchFeeds(_feedsForPrefs(prefs));
    final trimmed = items.take(220).toList();
    if (trimmed.isNotEmpty) {
      await _writeCache(trimmed);
    }
    return trimmed;
  }

  static Future<List<HomeNewsItem>> _fetchFeeds(
    Iterable<HomeNewsFeed> feeds,
  ) async {
    final results = await Future.wait(
      feeds.map(_fetchFeed),
      eagerError: false,
    );
    final byId = <String, HomeNewsItem>{};
    for (final batch in results) {
      for (final item in batch) {
        byId.putIfAbsent(item.id, () => item);
      }
    }
    final items = byId.values.toList()
      ..sort((a, b) => b.publishedAt.compareTo(a.publishedAt));
    return items;
  }

  static Future<List<HomeNewsItem>> _fetchLocalCityNews({
    required String city,
    String? country,
  }) async {
    final query = [
      '"$city"',
      if (country != null && country.isNotEmpty) country,
      'when:7d',
    ].join(' ');
    return _fetchGoogleNewsQuery(
      query,
      source: '$city Local',
      topic: HomeNewsTopic.local,
    );
  }

  static Future<List<HomeNewsItem>> _fetchGoogleNewsQuery(
    String query, {
    String source = 'Google News',
    HomeNewsTopic topic = HomeNewsTopic.discoveries,
  }) async {
    final uri = Uri.https('news.google.com', '/rss/search', {
      'q': '$query when:14d',
      'hl': 'en-US',
      'gl': 'US',
      'ceid': 'US:en',
    });
    try {
      final res = await http
          .get(
            uri,
            headers: const {
              'User-Agent':
                  'PrivetHomeNews/1.0 (+https://messenger.banderdog.com)',
              'Accept':
                  'application/rss+xml, application/xml, text/xml, */*',
            },
          )
          .timeout(const Duration(seconds: 12));
      if (res.statusCode < 200 || res.statusCode >= 300) return const [];
      return parseFeedXml(
        res.body,
        source: source,
        topic: topic,
      ).take(16).toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<List<HomeNewsItem>> _fetchFeed(HomeNewsFeed feed) async {
    try {
      final res = await http
          .get(
            Uri.parse(feed.url),
            headers: const {
              'User-Agent': 'PrivetHomeNews/1.0 (+https://messenger.banderdog.com)',
              'Accept': 'application/rss+xml, application/atom+xml, application/xml, text/xml',
            },
          )
          .timeout(const Duration(seconds: 12));
      if (res.statusCode < 200 || res.statusCode >= 300) return const [];
      return parseFeedXml(
        res.body,
        source: feed.source,
        topic: feed.topic,
      );
    } catch (_) {
      return const [];
    }
  }

  /// Public for tests — parses RSS 2.0 or Atom XML into items.
  static List<HomeNewsItem> parseFeedXml(
    String xml, {
    required String source,
    required HomeNewsTopic topic,
  }) {
    final items = <HomeNewsItem>[];
    // RSS <item>…</item>
    final itemRe = RegExp(r'<item\b[^>]*>([\s\S]*?)</item>', caseSensitive: false);
    for (final m in itemRe.allMatches(xml)) {
      final block = m.group(1) ?? '';
      final parsed = _parseRssItem(block, source: source, topic: topic);
      if (parsed != null) items.add(parsed);
    }
    if (items.isNotEmpty) return items;

    // Atom <entry>…</entry>
    final entryRe =
        RegExp(r'<entry\b[^>]*>([\s\S]*?)</entry>', caseSensitive: false);
    for (final m in entryRe.allMatches(xml)) {
      final block = m.group(1) ?? '';
      final parsed = _parseAtomEntry(block, source: source, topic: topic);
      if (parsed != null) items.add(parsed);
    }
    return items;
  }

  static HomeNewsItem? _parseRssItem(
    String block, {
    required String source,
    required HomeNewsTopic topic,
  }) {
    final title = _decode(_tagText(block, 'title'));
    final link = () {
      final direct = _tagText(block, 'link');
      if (direct != null && direct.isNotEmpty && !direct.contains('<')) {
        return direct.trim();
      }
      return _attr(_tagMatch(block, 'link'), 'href');
    }();
    final guid = _decode(_tagText(block, 'guid'));
    final pub = _parseDate(_tagText(block, 'pubDate')) ??
        _parseDate(_tagText(block, 'dc:date'));
    if (title == null || title.isEmpty || link == null || link.isEmpty) {
      return null;
    }
    final description = _tagText(block, 'description') ??
        _tagText(block, 'content:encoded') ??
        '';
    final image = _extractImage(block, description) ??
        HomeNewsItem._youtubeThumb(link);
    final isVideo = HomeNewsItem._looksLikeYoutube(link);
    return HomeNewsItem(
      id: _stableId(guid?.isNotEmpty == true ? guid! : link),
      title: title,
      url: link,
      source: source,
      topic: topic,
      publishedAt: pub ?? DateTime.now().toUtc(),
      imageUrl: image,
      summary: _plainSnippet(description),
      isVideo: isVideo,
    );
  }

  static HomeNewsItem? _parseAtomEntry(
    String block, {
    required String source,
    required HomeNewsTopic topic,
  }) {
    final title = _decode(_tagText(block, 'title'));
    final link = _atomLink(block);
    final id = _decode(_tagText(block, 'id'));
    final pub = _parseDate(_tagText(block, 'published')) ??
        _parseDate(_tagText(block, 'updated'));
    if (title == null || title.isEmpty || link == null || link.isEmpty) {
      return null;
    }
    final content = _tagText(block, 'content') ??
        _tagText(block, 'summary') ??
        '';
    final image = _extractImage(block, content) ??
        HomeNewsItem._youtubeThumb(link);
    final isVideo = HomeNewsItem._looksLikeYoutube(link) ||
        topic == HomeNewsTopic.cooking;
    return HomeNewsItem(
      id: _stableId(id?.isNotEmpty == true ? id! : link),
      title: title,
      url: link,
      source: source,
      topic: topic,
      publishedAt: pub ?? DateTime.now().toUtc(),
      imageUrl: image,
      summary: _plainSnippet(content),
      isVideo: isVideo,
    );
  }

  static String? _atomLink(String block) {
    final linkTags = RegExp(
      r'<link\b([^>]*)/?>',
      caseSensitive: false,
    ).allMatches(block);
    String? alternate;
    String? any;
    for (final m in linkTags) {
      final attrs = m.group(1) ?? '';
      final href = _attr(attrs, 'href');
      if (href == null || href.isEmpty) continue;
      any ??= href;
      final rel = (_attr(attrs, 'rel') ?? 'alternate').toLowerCase();
      final type = (_attr(attrs, 'type') ?? '').toLowerCase();
      if (rel == 'alternate' &&
          (type.isEmpty || type.contains('html') || type.contains('text'))) {
        alternate = href;
        break;
      }
    }
    return alternate ?? any;
  }

  static String? _extractImage(String block, String htmlish) {
    final media = RegExp(
      r'<media:(?:content|thumbnail)\b([^>]*)/?>',
      caseSensitive: false,
    ).firstMatch(block);
    if (media != null) {
      final url = _attr(media.group(1) ?? '', 'url');
      if (_isHttpUrl(url)) return url;
    }
    final enclosure = RegExp(
      r'<enclosure\b([^>]*)/?>',
      caseSensitive: false,
    ).firstMatch(block);
    if (enclosure != null) {
      final attrs = enclosure.group(1) ?? '';
      final url = _attr(attrs, 'url');
      final type = (_attr(attrs, 'type') ?? '').toLowerCase();
      if (_isHttpUrl(url) &&
          (type.startsWith('image/') || _looksLikeImageUrl(url!))) {
        return url;
      }
    }
    final fromHtml = _firstImgSrc(htmlish);
    if (fromHtml != null) return fromHtml;
    return _firstImgSrc(block);
  }

  static String? _firstImgSrc(String raw) {
    final decoded = raw
        .replaceAll('&#038;', '&')
        .replaceAll('&amp;', '&');
    final m = RegExp(
      r'''<img\b[^>]*\bsrc=["']([^"']+)["']''',
      caseSensitive: false,
    ).firstMatch(decoded);
    final src = m?.group(1)?.trim();
    if (_isHttpUrl(src)) return src;
    // Fallback via html parser for messy CDATA.
    try {
      final doc = html_parser.parse(decoded);
      for (final img in doc.querySelectorAll('img')) {
        final s = img.attributes['src']?.trim();
        if (_isHttpUrl(s)) return s;
      }
    } catch (_) {}
    return null;
  }

  static bool _isHttpUrl(String? url) {
    if (url == null || url.isEmpty) return false;
    final uri = Uri.tryParse(url);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  static bool _looksLikeImageUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('.jpg') ||
        lower.contains('.jpeg') ||
        lower.contains('.png') ||
        lower.contains('.webp') ||
        lower.contains('.gif');
  }

  static String? _plainSnippet(String raw) {
    final text = html_parser.parse(raw).body?.text.trim() ?? '';
    if (text.isEmpty) return null;
    if (text.length <= 160) return text;
    return '${text.substring(0, 157).trimRight()}…';
  }

  static String _stableId(String raw) {
    // Prefer compact stable key without hashing package.
    final cleaned = raw.trim();
    if (cleaned.length <= 180) return cleaned;
    return cleaned.substring(0, 180);
  }

  static String? _tagText(String block, String tag) {
    final m = RegExp(
      '<$tag\\b[^>]*>([\\s\\S]*?)</$tag>',
      caseSensitive: false,
    ).firstMatch(block);
    if (m == null) return null;
    var inner = m.group(1)?.trim() ?? '';
    if (inner.isEmpty) return null;
    // Strip CDATA wrappers.
    final cdata = RegExp(
      r'<!\[CDATA\[([\s\S]*?)\]\]>',
      caseSensitive: false,
    ).firstMatch(inner);
    if (cdata != null) inner = cdata.group(1)?.trim() ?? inner;
    return inner;
  }

  static String? _tagMatch(String block, String tag) {
    final m = RegExp(
      '<$tag\\b([^>]*)/?>',
      caseSensitive: false,
    ).firstMatch(block);
    return m?.group(1);
  }

  static String? _attr(String? attrs, String name) {
    if (attrs == null || attrs.isEmpty) return null;
    final m = RegExp(
      '$name\\s*=\\s*("([^"]*)"|\'([^\']*)\')',
      caseSensitive: false,
    ).firstMatch(attrs);
    return m?.group(2) ?? m?.group(3);
  }

  static String? _decode(String? raw) {
    if (raw == null) return null;
    var s = raw.trim();
    if (s.isEmpty) return s;
    s = s
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&#8216;', "'")
        .replaceAll('&#8217;', "'")
        .replaceAll('&#8220;', '"')
        .replaceAll('&#8221;', '"')
        .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
          final code = int.tryParse(m.group(1) ?? '');
          if (code == null) return m.group(0) ?? '';
          return String.fromCharCode(code);
        });
    // If still HTML tags (title type=html), strip.
    if (s.contains('<')) {
      s = html_parser.parse(s).body?.text.trim() ?? s;
    }
    return s.trim();
  }

  static DateTime? _parseDate(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final s = raw.trim();
    final iso = DateTime.tryParse(s);
    if (iso != null) return iso.toUtc();
    // RFC 2822-ish: Wed, 02 Dec 2026 19:21:36 +0000
    try {
      final m = RegExp(
        r'(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})\s*([+-]\d{4}|GMT|UTC)?',
      ).firstMatch(s);
      if (m == null) return null;
      const months = {
        'jan': 1,
        'feb': 2,
        'mar': 3,
        'apr': 4,
        'may': 5,
        'jun': 6,
        'jul': 7,
        'aug': 8,
        'sep': 9,
        'oct': 10,
        'nov': 11,
        'dec': 12,
      };
      final day = int.parse(m.group(1)!);
      final month = months[m.group(2)!.toLowerCase()];
      final year = int.parse(m.group(3)!);
      final hour = int.parse(m.group(4)!);
      final minute = int.parse(m.group(5)!);
      final second = int.parse(m.group(6)!);
      if (month == null) return null;
      var dt = DateTime.utc(year, month, day, hour, minute, second);
      final tz = m.group(7);
      if (tz != null && (tz.startsWith('+') || tz.startsWith('-'))) {
        final sign = tz.startsWith('-') ? -1 : 1;
        final hh = int.parse(tz.substring(1, 3));
        final mm = int.parse(tz.substring(3, 5));
        dt = dt.subtract(Duration(minutes: sign * (hh * 60 + mm)));
      }
      return dt;
    } catch (_) {
      return null;
    }
  }
}
