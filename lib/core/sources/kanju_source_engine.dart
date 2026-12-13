import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../utils/http_client.dart';

/// KANJU.AI (看剧AI, e.g. kanju43.com) private-API source engine.
///
/// The site is a React SPA backed by a signed REST API (`/v1/...`). Every
/// request carries an HMAC-SHA256 signature over
/// `METHOD\npath?query\ntimestampMs\nnonce` with a key published in the site's
/// own JS bundle. Sessions are cookie based and created anonymously.
///
/// Integration notes for future maintainers:
/// - Episode URLs are stored as `kanju://<siteKey>/<episodeToken>`; they are
///   resolved to short-lived signed m3u8 links at play time via
///   [resolveEpisodeStream] (see SourceManager).
/// - `host` / `signSecret` are intentionally instance fields: the site rotates
///   domains (kanju43 → kanju44 …) and may rotate the signing key on rebuilds.
///   `SiteConfig.apiUrl` is the origin (e.g. `https://kanju43.com`).
/// - Playback lines arrive with `resolved: true` and a `verify`-signed URL that
///   expires quickly. Never persist resolved URLs; only keep episode tokens.
class KanjuSourceEngine {
  KanjuSourceEngine({
    HttpClient? httpClient,
    String? signSecret,
  })  : _http = httpClient ?? HttpClient(),
        signSecret = signSecret ?? defaultSignSecret;

  /// Signing key extracted from the site's frontend bundle (2026-12-14).
  /// Update together with [clientProtocolVersion] when the site rebuilds.
  static const String defaultSignSecret =
      '557d0e4ae929f438da6bd84412374e6086b8af09b3fed54bf22601d5bf8c54a0';
  static const String clientName = 'dianyingtiantang-frontend';
  static const String clientVersion = '1.0.0';
  static const String clientProtocolVersion =
      '2026-07-05.library-v2.playback-v1';

  /// Episode URL scheme used inside [PlayEpisode.url].
  static const String episodeScheme = 'kanju://';

  /// Channel list exposed as categories (`kind` query values verified live).
  static const Map<String, String> channels = <String, String>{
    'movie': '电影',
    'series': '电视剧',
    'anime': '动漫',
    'variety': '综艺',
    'short_drama': '短剧',
  };

  static const Map<String, String> _kindLabels = <String, String>{
    'movie': '电影',
    'series': '剧集',
    'anime': '动漫',
    'variety': '综艺',
    'short_drama': '短剧',
    'documentary': '纪录片',
    'sports': '体育',
    'adult': '其他',
  };

  final HttpClient _http;
  final String signSecret;

  String? _cookie;
  String? _cookieHost;
  final Random _random = Random.secure();

  // ---------------------------------------------------------------------------
  // Public API (mirrors CmsSourceEngine's interface)
  // ---------------------------------------------------------------------------

  Future<HomePageData> fetchHome(SiteConfig site) async {
    final origin = _origin(site);
    final decoded = await _signedGet(origin, '/v1/browse/catalog', {
      'page': '1',
      'limit': '30',
      'intent': 'latest_catalog',
    });
    return HomePageData(
      categories: [
        for (final entry in channels.entries)
          VodCategory(typeId: entry.key, typeName: entry.value),
      ],
      items: parseBrowseCards(decoded, site),
    );
  }

  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
  }) async {
    final origin = _origin(site);
    final decoded = await _signedGet(origin, '/v1/browse/catalog', {
      'page': '$page',
      'limit': '24',
      'intent': 'latest_catalog',
      'kind': typeId,
    });
    return parseBrowseCards(decoded, site);
  }

  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    int page = 1,
  }) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final origin = _origin(site);
    final decoded = await _signedGet(origin, '/v1/browse/catalog', {
      'page': '$page',
      'limit': '24',
      'intent': 'catalog_search',
      'q': kw,
    });
    return parseBrowseCards(decoded, site);
  }

  Future<VodItem?> fetchDetail(SiteConfig site, String vodId) async {
    if (vodId.trim().isEmpty) return null;
    final origin = _origin(site);
    final decoded =
        await _signedGet(origin, '/v1/catalog/${Uri.encodeComponent(vodId)}');
    return parseDetailVod(decoded, site);
  }

  /// Resolves an episode token into short-lived signed stream lines.
  Future<PlayableStream> resolveEpisodeStream(
    SiteConfig site,
    String episodeToken,
  ) async {
    final origin = _origin(site);
    final decoded = await _signedGet(
      origin,
      '/v1/playback/episodes/${Uri.encodeComponent(episodeToken)}',
    );
    final lines = decoded is Map ? decoded['line_options'] : null;
    final picked = pickBestLine(lines);
    if (picked == null || (picked['url'] ?? '').toString().isEmpty) {
      throw StateError('看剧AI：该集暂无可播线路');
    }
    return PlayableStream(
      url: picked['url'].toString(),
      headers: <String, String>{
        'User-Agent': HttpClient.mobileUserAgent,
        'Referer': '$origin/',
      },
      qualityLabel: (picked['display_label'] ??
              picked['label'] ??
              '看剧AI线路')
          .toString(),
      useLocalProxy: false,
    );
  }

  // ---------------------------------------------------------------------------
  // Pure parsers (exposed for offline unit testing)
  // ---------------------------------------------------------------------------

  static String encodeEpisodeUrl(String siteKey, String episodeToken) =>
      '$episodeScheme$siteKey/$episodeToken';

  /// Parses `kanju://<siteKey>/<episodeToken>`. Returns null for foreign URLs.
  static (String siteKey, String episodeToken)? parseEpisodeUrl(String url) {
    if (!url.startsWith(episodeScheme)) return null;
    final rest = url.substring(episodeScheme.length);
    final slash = rest.indexOf('/');
    if (slash <= 0 || slash >= rest.length - 1) return null;
    return (rest.substring(0, slash), rest.substring(slash + 1));
  }

  static List<VodItem> parseBrowseCards(dynamic decoded, SiteConfig site) {
    if (decoded is! Map) return const [];
    final cards = decoded['cards'];
    if (cards is! List) return const [];
    final items = <VodItem>[];
    for (final card in cards) {
      if (card is! Map) continue;
      final id = (card['id'] ?? '').toString().trim();
      final title = (card['title'] ?? '').toString().trim();
      if (id.isEmpty || title.isEmpty) continue;
      final kind = (card['content_kind'] ?? '').toString();
      items.add(
        VodItem(
          id: id,
          siteKey: site.key,
          siteName: site.name,
          title: title,
          posterUrl: (card['poster_url'] ?? '').toString(),
          remarks: (card['remarks'] ?? '').toString(),
          year: (card['year'] ?? '').toString(),
          area: (card['area'] ?? '').toString(),
          typeName: _kindLabels[kind] ?? kind,
          score: '',
          actor: (card['actors'] is List)
              ? (card['actors'] as List).join(' / ')
              : '',
          director: (card['directors'] is List)
              ? (card['directors'] as List).join(' / ')
              : '',
          content: (card['description'] ?? '').toString(),
        ),
      );
    }
    return items;
  }

  static VodItem? parseDetailVod(dynamic decoded, SiteConfig site) {
    if (decoded is! Map) return null;
    final id = (decoded['id'] ?? '').toString().trim();
    final title = (decoded['title'] ?? '').toString().trim();
    if (id.isEmpty || title.isEmpty) return null;

    final episodes = <PlayEpisode>[];
    final rawEpisodes = decoded['episodes'];
    if (rawEpisodes is List) {
      for (final ep in rawEpisodes) {
        if (ep is! Map) continue;
        final token = (ep['token'] ?? '').toString().trim();
        if (token.isEmpty) continue;
        final rawName =
            (ep['display_name'] ?? ep['title'] ?? ep['key'] ?? '')
                .toString()
                .trim();
        final name = rawName.isNotEmpty
            ? rawName
            : '第${ep['number'] ?? episodes.length + 1}集';
        episodes.add(
          PlayEpisode(
            name: name,
            url: encodeEpisodeUrl(site.key, token),
          ),
        );
      }
    }

    final kind = (decoded['content_kind'] ?? '').toString();
    final playSources = episodes.isEmpty
        ? const <PlaySource>[]
        : <PlaySource>[PlaySource(name: '看剧AI', episodes: episodes)];

    return VodItem(
      id: id,
      siteKey: site.key,
      siteName: site.name,
      title: title,
      posterUrl: (decoded['poster_url'] ?? '').toString(),
      remarks: (decoded['remarks'] ??
              decoded['episode_progress_text'] ??
              '')
          .toString(),
      year: (decoded['year'] ?? '').toString(),
      area: (decoded['area'] ?? '').toString(),
      typeName: _kindLabels[kind] ?? kind,
      score: '',
      actor: (decoded['actors'] is List)
          ? (decoded['actors'] as List).join(' / ')
          : '',
      director: (decoded['directors'] is List)
          ? (decoded['directors'] as List).join(' / ')
          : '',
      content: (decoded['description'] ?? '').toString(),
      playSources: playSources,
    );
  }

  /// Picks the highest-weight resolved line from `line_options`.
  static Map<dynamic, dynamic>? pickBestLine(dynamic lineOptions) {
    if (lineOptions is! List) return null;
    final resolved = lineOptions
        .whereType<Map>()
        .where((o) => o['resolved'] == true && (o['url'] ?? '').isNotEmpty)
        .toList();
    if (resolved.isEmpty) return null;
    resolved.sort((a, b) => ((b['preference_weight'] ?? 0) as num)
        .compareTo((a['preference_weight'] ?? 0) as num));
    return resolved.first;
  }

  // ---------------------------------------------------------------------------
  // Signed transport
  // ---------------------------------------------------------------------------

  Uri _origin(SiteConfig site) {
    final uri = Uri.tryParse(site.apiUrl.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw StateError('看剧AI源 apiUrl 必须是站点根地址，例如 https://kanju43.com');
    }
    return uri.replace(path: '', query: '', fragment: '');
  }

  Map<String, String> _signatureHeaders(
    String method,
    String pathWithQuery,
    String host,
  ) {
    final ts = DateTime.now().millisecondsSinceEpoch.toString();
    final nonce = _hex(16);
    final msg = '${method.toUpperCase()}\n$pathWithQuery\n$ts\n$nonce';
    final sig = Hmac(sha256, utf8.encode(signSecret))
        .convert(utf8.encode(msg))
        .toString();
    return <String, String>{
      'x-ai-movie-signature': sig,
      'x-ai-movie-timestamp': ts,
      'x-ai-movie-nonce': nonce,
      'X-AI-Movie-Site-Host': host,
    };
  }

  String _hex(int byteCount) {
    final values = List<int>.generate(byteCount, (_) => _random.nextInt(256));
    return values.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  String _anonymousId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  Future<dynamic> _signedGet(
    Uri origin,
    String path,
    Map<String, String>? query, {
    bool reloginAllowed = true,
  }) async {
    await _ensureSession(origin);
    final pathWithQuery = _buildPathWithQuery(path, query);
    final decoded = await _performGet(origin, pathWithQuery);
    if (decoded != null) return decoded;
    // Session cookie may have been dropped server-side: re-login once.
    if (reloginAllowed) {
      _cookie = null;
      await _ensureSession(origin);
      return _performGet(origin, pathWithQuery);
    }
    return null;
  }

  String _buildPathWithQuery(String path, Map<String, String>? query) {
    if (query == null || query.isEmpty) return path;
    final params = query.entries
        .map((e) =>
            '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}')
        .join('&');
    return '$path?$params';
  }

  Future<dynamic> _performGet(Uri origin, String pathWithQuery) async {
    final headers = <String, String>{
      'Accept': 'application/json',
      'x-ai-movie-client-name': clientName,
      'x-ai-movie-client-version': clientVersion,
      'x-ai-movie-protocol-version': clientProtocolVersion,
      'Origin': origin.origin,
      'Referer': '${origin.origin}/',
      if (_cookie != null && _cookie!.isNotEmpty) 'Cookie': _cookie!,
      ..._signatureHeaders('GET', pathWithQuery, origin.host),
    };
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final response = await _http.dio.get<String>(
          '${origin.origin}$pathWithQuery',
          options: Options(
            headers: headers,
            responseType: ResponseType.plain,
            receiveTimeout: const Duration(seconds: 20),
          ),
        );
        final raw = response.data ?? '';
        if (raw.isEmpty) return null;
        try {
          return jsonDecode(raw);
        } on FormatException {
          return null;
        }
      } catch (error) {
        lastError = error;
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    throw StateError('看剧AI请求失败: $lastError');
  }

  Future<void> _ensureSession(Uri origin) async {
    if (_cookie != null && _cookie!.isNotEmpty && _cookieHost == origin.host) {
      return;
    }
    final pathWithQuery = '/v1/users/anonymous';
    final headers = <String, String>{
      'Accept': 'application/json',
      'Content-Type': 'application/json',
      'x-ai-movie-client-name': clientName,
      'x-ai-movie-client-version': clientVersion,
      'x-ai-movie-protocol-version': clientProtocolVersion,
      'Origin': origin.origin,
      'Referer': '${origin.origin}/',
      ..._signatureHeaders('POST', pathWithQuery, origin.host),
    };
    final response = await _http.dio.post<String>(
      '${origin.origin}$pathWithQuery',
      data: jsonEncode(<String, String>{'anonymous_id': _anonymousId()}),
      options: Options(
        headers: headers,
        responseType: ResponseType.plain,
        receiveTimeout: const Duration(seconds: 20),
      ),
    );
    final setCookies = response.headers['set-cookie'];
    _cookie = HttpClient.mergeSetCookieHeaders(
      setCookies,
      existingCookie: _cookie ?? '',
    );
    _cookieHost = origin.host;
  }
}
