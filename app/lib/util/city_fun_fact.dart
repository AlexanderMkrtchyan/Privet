import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show PlatformDispatcher;

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// One-shot "Did you know?" blurb for the weather city's home tile.
class CityFunFact {
  const CityFunFact({
    required this.city,
    required this.fact,
    required this.pageUrl,
    this.imageUrl,
    this.country,
  });

  final String city;
  final String fact;
  final String pageUrl;
  final String? imageUrl;
  final String? country;
}

class CityFunFactService {
  CityFunFactService._();

  static final _rng = math.Random();
  static const _ua = 'PrivetHomeNews/1.0 (+https://messenger.banderdog.com)';
  static const _lastFactKey = 'privet_city_fact_last_v1';

  /// Short fun fact for [city]. Avoids dumping the Wikipedia lead paragraph.
  static Future<CityFunFact?> load({
    required String city,
    String? country,
  }) async {
    final name = city.trim();
    if (name.isEmpty) return null;

    final lang = PlatformDispatcher.instance.locale.languageCode.toLowerCase();
    final wikiLang = lang.startsWith('ru') ? 'ru' : 'en';
    final titles = <String>[
      name,
      if (country != null && country.trim().isNotEmpty)
        '$name, ${country.trim()}',
      if (wikiLang == 'en') 'History of $name',
      if (wikiLang == 'ru') 'История $name',
    ];

    final candidates = <CityFunFact>[];
    for (final title in titles) {
      final facts = await _factsFromWikipedia(
        title,
        city: name,
        country: country,
        lang: wikiLang,
      );
      candidates.addAll(facts);
      if (candidates.length >= 8) break;
    }

    // Fallback: English wiki if Russian returned nothing useful.
    if (candidates.isEmpty && wikiLang != 'en') {
      for (final title in [name, if (country != null) '$name, $country']) {
        final facts = await _factsFromWikipedia(
          title,
          city: name,
          country: country,
          lang: 'en',
        );
        candidates.addAll(facts);
      }
    }

    if (candidates.isEmpty) {
      return CityFunFact(
        city: name,
        country: country,
        fact: 'You’re in $name — Privet picked the weather for this spot.',
        pageUrl:
            'https://$wikiLang.wikipedia.org/wiki/${Uri.encodeComponent(name)}',
      );
    }

    final last = await _readLastFact();
    final fresh = candidates.where((c) => c.fact != last).toList();
    final pool = fresh.isNotEmpty ? fresh : candidates;
    final pick = pool[_rng.nextInt(pool.length)];
    await _writeLastFact(pick.fact);
    return pick;
  }

  static Future<List<CityFunFact>> _factsFromWikipedia(
    String title, {
    required String city,
    String? country,
    required String lang,
  }) async {
    try {
      final uri = Uri.https('$lang.wikipedia.org', '/w/api.php', {
        'action': 'query',
        'format': 'json',
        'prop': 'extracts|info',
        'inprop': 'url',
        'exintro': '0',
        'explaintext': '1',
        'exchars': '2200',
        'redirects': '1',
        'titles': title,
      });
      final res = await http
          .get(
            uri,
            headers: const {'User-Agent': _ua, 'Accept': 'application/json'},
          )
          .timeout(const Duration(seconds: 8));
      if (res.statusCode < 200 || res.statusCode >= 300) return const [];
      final json = jsonDecode(res.body);
      if (json is! Map) return const [];
      final pages = json['query']?['pages'];
      if (pages is! Map) return const [];
      Map<String, dynamic>? page;
      for (final value in pages.values) {
        if (value is Map<String, dynamic>) {
          page = value;
          break;
        }
      }
      if (page == null || page['missing'] != null) return const [];
      final extract = (page['extract'] as String?)?.trim() ?? '';
      if (extract.isEmpty) return const [];
      final pageUrl = (page['fullurl'] as String?)?.trim() ??
          'https://$lang.wikipedia.org/wiki/${Uri.encodeComponent(title)}';

      final sentences = _candidateSentences(extract, city: city);
      return [
        for (final s in sentences.take(6))
          CityFunFact(
            city: city,
            country: country,
            fact: s,
            pageUrl: pageUrl,
          ),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Keep only punchy, short lines — never a lead-paragraph dump.
  static List<String> _candidateSentences(
    String extract, {
    required String city,
  }) {
    final cleaned = extract
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'\[[^\]]*\]'), '')
        .trim();
    if (cleaned.isEmpty) return const [];

    final parts = cleaned
        .split(RegExp(r'(?<=[.!?…])\s+'))
        .map((s) => s.trim())
        .where((s) => s.length >= 40 && s.length <= 110)
        .toList();
    if (parts.isEmpty) return const [];

    // Drop dull definitional first lines ("X is a city in…").
    bool isBoilerplate(String s) {
      final lower = s.toLowerCase();
      return lower.contains(' is a city') ||
          lower.contains(' is the capital') ||
          lower.contains(' is a town') ||
          lower.contains(' является городом') ||
          lower.contains(' является столицей') ||
          lower.startsWith('${city.toLowerCase()} is ') ||
          RegExp(r'^\d{4}').hasMatch(s) && lower.contains('population');
    }

    int score(String s) {
      final lower = s.toLowerCase();
      if (isBoilerplate(s)) return -20;
      var n = 0;
      if (RegExp(r'\d').hasMatch(s)) n += 4;
      for (final hook in const [
        'oldest',
        'first',
        'largest',
        'smallest',
        'only',
        'famous',
        'known for',
        'nickname',
        'named after',
        'founded',
        'UNESCO',
        'home to',
        'built',
        'invented',
        'legend',
        'unique',
        'самый',
        'первая',
        'первый',
        'известный',
        'прозван',
        'основан',
      ]) {
        if (lower.contains(hook.toLowerCase())) n += 3;
      }
      // Prefer mid-article colour over the lead.
      return n;
    }

    final scored = [
      for (final s in parts)
        if (score(s) > 0) (s: s, n: score(s)),
    ]..sort((a, b) => b.n.compareTo(a.n));

    if (scored.isNotEmpty) {
      return scored.map((e) => e.s).toList();
    }
    // Soft fallback: non-boilerplate mid sentences only.
    final soft = parts.where((s) => !isBoilerplate(s)).toList();
    if (soft.isEmpty) return const [];
    return soft.skip(math.min(1, soft.length - 1)).take(4).toList();
  }

  static Future<String?> _readLastFact() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(_lastFactKey);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeLastFact(String fact) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_lastFactKey, fact);
    } catch (_) {}
  }
}
