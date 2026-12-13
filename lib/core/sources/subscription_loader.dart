import 'dart:convert';

import '../models/site_config.dart';
import '../utils/http_client.dart';
import '../utils/json_comment_stripper.dart';
import '../utils/title_cleaner.dart';

/// Parses user-supplied TVBox JSON subscriptions, single Apple CMS API URLs,
/// or custom pan-directory HTML sites. Automatically filters and counts
/// unsupported Android `.jar` (`type: 3` + `csp_*`) spiders without crashing.
class SubscriptionLoader {
  SubscriptionLoader({HttpClient? httpClient})
      : _http = httpClient ?? HttpClient();

  final HttpClient _http;

  Future<SubscriptionImportResult> loadFromUrl(
    String rawUrl, {
    int depth = 0,
    Set<String>? visited,
  }) async {
    final url = rawUrl.trim();
    if (url.isEmpty) {
      throw ArgumentError('订阅地址不能为空');
    }
    if (depth > 3) {
      throw const FormatException('多仓订阅嵌套层级超过上限（最多 3 层）');
    }

    final seen = visited ?? <String>{};
    if (!seen.add(url)) {
      throw FormatException('检测到多仓订阅循环引用: $url');
    }

    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw FormatException('无效的订阅或站源地址: $url');
    }

    // Direct Apple CMS API heuristic.
    final lowerUrl = url.toLowerCase();
    if (lowerUrl.contains('/provide/vod')) {
      final isXml = lowerUrl.contains('/at/xml') ||
          lowerUrl.contains('at=xml') ||
          lowerUrl.endsWith('.xml');
      final site = SiteConfig(
        key: _makeSiteKey(uri.host, 0),
        name: uri.host,
        type: isXml ? SiteType.cmsXml : SiteType.cmsJson,
        apiUrl: url,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    final rawText = await _http.getText(url);
    final trimmed = rawText.trimLeft();

    // If the URL returned an XML CMS feed directly.
    if (trimmed.startsWith('<?xml') || trimmed.startsWith('<rss')) {
      final site = SiteConfig(
        key: _makeSiteKey(uri.host, 0),
        name: uri.host,
        type: SiteType.cmsXml,
        apiUrl: url,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    // If the URL returned an HTML website, treat it as a Pan HTML directory site.
    if (trimmed.toLowerCase().startsWith('<!doctype html') ||
        trimmed.toLowerCase().startsWith('<html')) {
      final titleMatch = RegExp(
        r'<title[^>]*>([^<]+)</title>',
        caseSensitive: false,
      ).firstMatch(rawText);
      final rawTitle = titleMatch?.group(1)?.trim() ?? uri.host;
      final cleanName = TitleCleaner.cleanSiteName(rawTitle);
      final origin = '${uri.scheme}://${uri.authority}';
      final site = SiteConfig(
        key: _makeSiteKey(uri.host, 0),
        name: cleanName.isNotEmpty ? cleanName : uri.host,
        type: SiteType.panHtml,
        apiUrl: origin,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    // Otherwise parse as JSON subscription (or multi-warehouse index).
    final decodedText = JsonCommentStripper.decodeSubscriptionPayload(rawText);
    final decoded = HttpClient.decodeLenientJson(decodedText);

    // Handle TVBox multi-warehouse index (`{"urls": [{"url": "...", "name": "..."}]}`).
    if (decoded is Map &&
        decoded['urls'] is List &&
        decoded['sites'] == null) {
      final urls = decoded['urls'] as List;
      final failedWarnings = <String>[];
      for (final entry in urls) {
        if (entry is Map && entry['url'] != null) {
          final subUrl = _resolveRelativeUrl(url, entry['url'].toString());
          if (subUrl.startsWith('http://') || subUrl.startsWith('https://')) {
            try {
              final nested = await loadFromUrl(
                subUrl,
                depth: depth + 1,
                visited: seen,
              );
              return SubscriptionImportResult(
                sites: nested.sites,
                lives: nested.lives,
                skippedJarCount: nested.skippedJarCount,
                warnings: [
                  '检测到多仓订阅，已自动加载线路：${entry['name'] ?? subUrl}',
                  ...failedWarnings,
                  ...nested.warnings,
                ],
              );
            } catch (e) {
              failedWarnings.add('备选仓「${entry['name'] ?? subUrl}」加载失败：$e');
            }
          }
        }
      }
      if (failedWarnings.isNotEmpty) {
        return SubscriptionImportResult(warnings: failedWarnings);
      }
    }

    return parseSubscriptionText(rawText, baseUrl: url);
  }

  /// Pure offline parser for TVBox / CupO-X subscription text (handles comments,
  /// BOM, Base64 wrapping, `.jar` filtering, and `lives` extraction).
  SubscriptionImportResult parseSubscriptionText(
    String rawText, {
    String? baseUrl,
  }) {
    final cleaned = JsonCommentStripper.decodeSubscriptionPayload(rawText);
    if (cleaned.isEmpty) {
      return const SubscriptionImportResult(
        warnings: ['订阅内容为空'],
      );
    }

    final dynamic root = HttpClient.decodeLenientJson(cleaned);
    if (root is! Map) {
      return const SubscriptionImportResult(
        warnings: ['订阅根节点不是有效的 JSON 对象'],
      );
    }

    // Check if the payload is actually a single Apple CMS JSON response rather
    // than a TVBox subscription file.
    if (root['sites'] == null &&
        (root['class'] is List || root['list'] is List) &&
        baseUrl != null &&
        baseUrl.isNotEmpty) {
      final uri = Uri.tryParse(baseUrl);
      final host = uri?.host ?? 'cms_site';
      return SubscriptionImportResult(
        sites: [
          SiteConfig(
            key: _makeSiteKey(host, 0),
            name: host,
            type: SiteType.cmsJson,
            apiUrl: baseUrl,
          ),
        ],
      );
    }

    final sites = <SiteConfig>[];
    final lives = <LiveSourceConfig>[];
    final warnings = <String>[];
    var skippedJarCount = 0;

    final rawSites = root['sites'];
    if (rawSites is List) {
      final usedKeys = <String>{};
      for (var i = 0; i < rawSites.length; i++) {
        final item = rawSites[i];
        if (item is! Map) continue;

        final rawKey = (item['key'] ?? '').toString().trim();
        final rawName = (item['name'] ?? rawKey).toString().trim();
        final cleanName = TitleCleaner.cleanSiteName(rawName);
        final api = (item['api'] ?? item['apiUrl'] ?? '').toString().trim();
        final rawType = item['type'];
        final ext = _stringifyExt(item['ext']);
        final jarField = (item['jar'] ?? '').toString().trim();

        if (_isUnsupportedAndroidJarSite(rawType, api, jarField)) {
          skippedJarCount++;
          continue;
        }

        final siteType = _detectSiteType(rawType, api);
        if (siteType == null) {
          continue;
        }

        final resolvedApi = _resolveRelativeUrl(baseUrl, api);
        if (!(resolvedApi.startsWith('http://') ||
            resolvedApi.startsWith('https://'))) {
          continue;
        }

        var key = rawKey.isNotEmpty ? rawKey : _makeSiteKey(cleanName, i);
        while (!usedKeys.add(key)) {
          key = '${key}_$i';
        }

        sites.add(
          SiteConfig(
            key: key,
            name: cleanName.isNotEmpty ? cleanName : key,
            type: siteType,
            apiUrl: resolvedApi,
            searchable: _toBool(item['searchable'], defaultValue: true),
            quickSearch: _toBool(item['quickSearch'], defaultValue: true),
            ext: ext,
            order: sites.length,
            enabled: _toBool(item['enabled'], defaultValue: true),
          ),
        );
      }
    }

    final rawLives = root['lives'];
    if (rawLives is List) {
      for (final entry in rawLives) {
        if (entry is! Map) continue;
        _extractLiveSources(entry, baseUrl, lives);
      }
    }

    if (skippedJarCount > 0) {
      warnings.add(
        '已自动跳过 $skippedJarCount 个仅限安卓端的 .jar (csp_*) 站源，保留 ${sites.length} 个全平台原生兼容站源。',
      );
    }

    return SubscriptionImportResult(
      sites: sites,
      lives: lives,
      skippedJarCount: skippedJarCount,
      warnings: warnings,
    );
  }

  /// Convenience helper to construct a single custom site (CMS or Pan HTML).
  SiteConfig buildCustomSite({
    required String name,
    required String apiUrl,
    required SiteType type,
    String? key,
  }) {
    final trimmedUrl = apiUrl.trim();
    final cleanName = TitleCleaner.cleanSiteName(name);
    return SiteConfig(
      key: (key != null && key.trim().isNotEmpty)
          ? key.trim()
          : _makeSiteKey(cleanName.isNotEmpty ? cleanName : trimmedUrl, 0),
      name: cleanName.isNotEmpty ? cleanName : trimmedUrl,
      type: type,
      apiUrl: trimmedUrl,
    );
  }

  static bool _isUnsupportedAndroidJarSite(
    dynamic rawType,
    String api,
    String jarField,
  ) {
    final lowerApi = api.toLowerCase();
    final typeInt = rawType is num
        ? rawType.toInt()
        : int.tryParse((rawType ?? '').toString());

    if (typeInt == 3) {
      // Standard TVBox Android JAR spider (`type: 3`, `csp_*`, `.jar`, or non-HTTP class).
      if (lowerApi.startsWith('csp_') ||
          lowerApi.endsWith('.jar') ||
          jarField.isNotEmpty ||
          !(lowerApi.startsWith('http://') || lowerApi.startsWith('https://'))) {
        return true;
      }
    }
    if (lowerApi.startsWith('csp_') || lowerApi.endsWith('.jar')) {
      return true;
    }
    return false;
  }

  static SiteType? _detectSiteType(dynamic rawType, String api) {
    final lowerApi = api.toLowerCase();
    if (rawType is String) {
      switch (rawType.trim()) {
        case 'cmsJson':
          return SiteType.cmsJson;
        case 'cmsXml':
          return SiteType.cmsXml;
        case 'panHtml':
          return SiteType.panHtml;
        case 'kanju':
          return SiteType.kanju;
      }
    }

    final typeInt = rawType is num
        ? rawType.toInt()
        : int.tryParse((rawType ?? '').toString());

    if (typeInt == 0) return SiteType.cmsXml;
    if (typeInt == 1 || typeInt == 4) return SiteType.cmsJson;
    if (typeInt == 2) return SiteType.panHtml;

    if (lowerApi.contains('/provide/vod')) {
      if (lowerApi.contains('/at/xml') || lowerApi.contains('at=xml')) {
        return SiteType.cmsXml;
      }
      return SiteType.cmsJson;
    }

    if (lowerApi.startsWith('http://') || lowerApi.startsWith('https://')) {
      if (lowerApi.endsWith('.xml')) return SiteType.cmsXml;
      if (lowerApi.endsWith('.json')) return SiteType.cmsJson;
      return SiteType.panHtml;
    }
    return null;
  }

  static void _extractLiveSources(
    Map<dynamic, dynamic> entry,
    String? baseUrl,
    List<LiveSourceConfig> out,
  ) {
    final directUrl = (entry['url'] ?? '').toString().trim();
    if (directUrl.isNotEmpty) {
      final resolved = _resolveRelativeUrl(baseUrl, directUrl);
      if (resolved.startsWith('http://') || resolved.startsWith('https://')) {
        final name = (entry['name'] ?? entry['group'] ?? '直播源')
            .toString()
            .trim();
        out.add(LiveSourceConfig(name: name.isEmpty ? '直播源' : name, url: resolved));
      }
      return;
    }

    // Legacy TVBox format: `{group: "redirect", channels: [{name: ..., urls: ["proxy://...&ext=<base64>"]}]}'
    final channels = entry['channels'];
    if (channels is List) {
      for (final ch in channels) {
        if (ch is! Map) continue;
        final chName = (ch['name'] ?? '直播源').toString().trim();
        final urls = ch['urls'];
        if (urls is! List) continue;
        for (final raw in urls) {
          final s = raw.toString().trim();
          if (s.startsWith('http://') || s.startsWith('https://')) {
            out.add(LiveSourceConfig(name: chName, url: s));
          } else if (s.contains('ext=')) {
            final idx = s.indexOf('ext=');
            final b64 = s.substring(idx + 4).split('&').first;
            try {
              final decoded = utf8.decode(base64Decode(b64)).trim();
              final resolved = _resolveRelativeUrl(baseUrl, decoded);
              if (resolved.startsWith('http://') ||
                  resolved.startsWith('https://')) {
                out.add(LiveSourceConfig(name: chName, url: resolved));
              }
            } catch (_) {
              // Ignore invalid base64 ext.
            }
          }
        }
      }
    }
  }

  static String _resolveRelativeUrl(String? baseUrl, String target) {
    final t = target.trim();
    if (t.isEmpty) return '';
    if (t.startsWith('http://') || t.startsWith('https://')) return t;
    if (baseUrl == null || baseUrl.isEmpty) return t;
    try {
      return Uri.parse(baseUrl).resolve(t).toString();
    } catch (_) {
      return t;
    }
  }

  static String _stringifyExt(dynamic ext) {
    if (ext == null) return '';
    if (ext is String) return ext;
    try {
      return jsonEncode(ext);
    } catch (_) {
      return ext.toString();
    }
  }

  static bool _toBool(dynamic value, {required bool defaultValue}) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final l = value.trim().toLowerCase();
      if (l == '1' || l == 'true') return true;
      if (l == '0' || l == 'false') return false;
    }
    return defaultValue;
  }

  static String _makeSiteKey(String seed, int index) {
    final normalized = seed
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fff]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (normalized.isEmpty) return 'site_$index';
    return normalized;
  }
}
