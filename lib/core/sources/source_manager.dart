import 'dart:async';

import 'package:flutter/foundation.dart';

import '../cloud/local_stream_proxy.dart';
import '../cloud/pan_resolver.dart';
import '../metadata/media_meta_service.dart';
import '../models/live_models.dart';
import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../storage/storage_service.dart';
import '../update/update_service.dart';
import '../utils/http_client.dart';
import '../utils/poster_url_sanitizer.dart';
import '../utils/title_cleaner.dart';
import 'cms_source_engine.dart';
import 'kanju_source_engine.dart';
import 'douban_discovery_engine.dart';
import 'live_engine.dart';
import 'pan_site_engine.dart';
import 'pinyin_suggest_service.dart';
import 'subscription_loader.dart';

/// Unified application controller (`ChangeNotifier`) coordinating subscriptions,
/// instant 0.1s Stale-While-Revalidate home snapshots, category paging, detail
/// loading with automatic cloud share expansion, live TV playlists, and
/// concurrent multi-site aggregate search (always ranking pan/wogg sites first).
class SourceManager extends ChangeNotifier {
  SourceManager({
    required this.storage,
    HttpClient? httpClient,
    CmsSourceEngine? cmsEngine,
    KanjuSourceEngine? kanjuEngine,
    PanSiteEngine? panSiteEngine,
    PanResolver? panResolver,
    SubscriptionLoader? subscriptionLoader,
    LiveEngine? liveEngine,
    MediaMetaService? mediaMetaService,
    DoubanDiscoveryEngine? doubanDiscoveryEngine,
    PinyinSuggestService? pinyinSuggestService,
    UpdateService? updateService,
  }) : _http = httpClient ?? HttpClient() {
    _cmsEngine = cmsEngine ?? CmsSourceEngine(httpClient: _http);
    _kanjuEngine = kanjuEngine ?? KanjuSourceEngine(httpClient: _http);
    _panResolver = panResolver ??
        PanResolver(
          storage: storage,
          streamProxy: LocalStreamProxy(dohResolver: _http.dohResolver),
        );
    _panSiteEngine = panSiteEngine ??
        PanSiteEngine(
          httpClient: _http,
          imageProxy: _panResolver.streamProxy,
        );
    _subscriptionLoader =
        subscriptionLoader ?? SubscriptionLoader(httpClient: _http);
    _liveEngine = liveEngine ?? LiveEngine(httpClient: _http);
    _mediaMetaService = mediaMetaService ??
        MediaMetaService(storage: storage, httpClient: _http);
    _doubanDiscovery =
        doubanDiscoveryEngine ?? DoubanDiscoveryEngine(httpClient: _http);
    _pinyinSuggest =
        pinyinSuggestService ?? PinyinSuggestService(httpClient: _http);
    _updateService = updateService ?? UpdateService();
  }

  final StorageService storage;
  final HttpClient _http;
  late final CmsSourceEngine _cmsEngine;
  late final KanjuSourceEngine _kanjuEngine;
  late final PanSiteEngine _panSiteEngine;
  late final PanResolver _panResolver;
  late final SubscriptionLoader _subscriptionLoader;
  late final LiveEngine _liveEngine;
  late final MediaMetaService _mediaMetaService;
  late final DoubanDiscoveryEngine _doubanDiscovery;
  late final PinyinSuggestService _pinyinSuggest;
  late final UpdateService _updateService;

  List<SiteConfig> _sites = const [];
  List<LiveSourceConfig> _liveSources = const [];
  int _liveSourcesRevision = 0;
  String _lastImportedLiveUrl = '';
  String _activeSiteKey = '';
  HomePageData _homeData = const HomePageData();
  bool _isLoadingHome = false;
  String _homeError = '';
  bool _initialized = false;

  PanResolver get panResolver => _panResolver;
  LiveEngine get liveEngine => _liveEngine;
  MediaMetaService get mediaMetaService => _mediaMetaService;
  SubscriptionLoader get subscriptionLoader => _subscriptionLoader;
  PinyinSuggestService get pinyinSuggest => _pinyinSuggest;
  UpdateService get updateService => _updateService;

  List<SiteConfig> get sites => List<SiteConfig>.unmodifiable(_sites);

  /// Built-in Douban Discovery virtual site pinned #1 followed by all playable sites.
  List<SiteConfig> get allBrowsableSites => List<SiteConfig>.unmodifiable([
        DoubanDiscoveryEngine.virtualSite,
        ..._sites,
      ]);

  List<LiveSourceConfig> get liveSources =>
      List<LiveSourceConfig>.unmodifiable(_liveSources);
  int get liveSourcesRevision => _liveSourcesRevision;
  String get lastImportedLiveUrl => _lastImportedLiveUrl;
  String get activeSiteKey => _activeSiteKey;
  HomePageData get homeData => _homeData;
  bool get isLoadingHome => _isLoadingHome;
  String get homeError => _homeError;
  bool get isInitialized => _initialized;

  /// Returns true once the user has bound Quark, UC, or Baidu cloud drive Cookie.
  bool get hasCloudDriveBound =>
      storage.isInitialized &&
      (storage.quarkCookie.trim().isNotEmpty ||
          storage.ucCookie.trim().isNotEmpty ||
          storage.baiduCookie.trim().isNotEmpty);

  /// Returns `true` when [siteKey] corresponds to a cloud-drive pan site,
  /// `false` for a direct CMS/HTTP streaming site, or `null` when unknown /
  /// Douban discovery meta wall.
  bool? isPanSiteKey(String siteKey) {
    final trimmed = siteKey.trim();
    if (trimmed.isEmpty || DoubanDiscoveryEngine.isDoubanSiteKey(trimmed)) {
      return null;
    }
    for (final s in _sites) {
      if (s.key == trimmed) return s.type == SiteType.panHtml;
    }
    if (isWoggPrioritySite(siteName: trimmed, siteKey: trimmed)) {
      return true;
    }
    return null;
  }

  SiteConfig? get activeSite {
    if (_activeSiteKey.isEmpty ||
        DoubanDiscoveryEngine.isDoubanSiteKey(_activeSiteKey)) {
      return DoubanDiscoveryEngine.virtualSite;
    }
    for (final s in _sites) {
      if (s.key == _activeSiteKey && s.enabled) return s;
    }
    return DoubanDiscoveryEngine.virtualSite;
  }

  /// Initializes storage, restores persisted sites, and synchronously loads
  /// the cached home snapshot for instant 0.1s SWR startup.
  Future<void> init() async {
    if (!storage.isInitialized) {
      await storage.init();
    }
    _sites = _sortSitesByOrder(
      storage
          .getSites()
          .where((s) => !DoubanDiscoveryEngine.isDoubanSiteKey(s.key))
          .toList(),
    );
    _liveSources = storage.getLiveSources();
    _activeSiteKey = storage.activeSiteKey;
    if (_activeSiteKey.isEmpty) {
      _activeSiteKey = DoubanDiscoveryEngine.siteKey;
    }

    final current = activeSite;
    if (current != null) {
      final cached = await storage.readHomeSnapshot(current.key);
      if (cached != null && !cached.isEmpty) {
        _homeData = cached;
      }
    }

    _initialized = true;
    notifyListeners();
  }

  /// Imports a remote subscription / single CMS / Pan HTML URL, persists sites
  /// and live sources, and activates the top-priority site.
  Future<SubscriptionImportResult> importSubscription(String url) async {
    final result = await _subscriptionLoader.loadFromUrl(url);
    await _applyImportResult(result, subscriptionUrl: url);
    return result;
  }

  /// Imports from raw JSON subscription text directly.
  Future<SubscriptionImportResult> importSubscriptionText(
    String rawText, {
    String? baseUrl,
  }) async {
    final result =
        _subscriptionLoader.parseSubscriptionText(rawText, baseUrl: baseUrl);
    await _applyImportResult(result, subscriptionUrl: baseUrl);
    return result;
  }

  /// Applies a pre-parsed [SubscriptionImportResult] cleanly without clearing
  /// existing local sites if [result.sites] is empty.
  Future<void> applySubscriptionResult(
    SubscriptionImportResult result, {
    String? subscriptionUrl,
  }) =>
      _applyImportResult(result, subscriptionUrl: subscriptionUrl);

  /// Merges updated built-in sites/lives during app upgrades while preserving
  /// the user's current `activeSiteKey` and any custom sites/lives.
  Future<void> applyMergedBuiltinSubscription({
    required List<SiteConfig> sites,
    List<LiveSourceConfig>? lives,
    String? subscriptionUrl,
  }) async {
    if (subscriptionUrl != null && subscriptionUrl.trim().isNotEmpty) {
      await storage.setSubscriptionUrl(subscriptionUrl.trim());
    }
    if (sites.isNotEmpty) {
      _sites = _sortSitesByOrder(
        sites
            .where((s) => !DoubanDiscoveryEngine.isDoubanSiteKey(s.key))
            .toList(),
      );
      await storage.saveSites(_sites);
    }
    if (lives != null && lives.isNotEmpty) {
      _liveSources = lives;
      _liveSourcesRevision++;
      await storage.saveLiveSources(_liveSources);
    }
    notifyListeners();
  }

  /// Adds or replaces a single custom site manually.
  Future<void> addCustomSite(SiteConfig site) async {
    final updated = List<SiteConfig>.from(_sites)
      ..removeWhere((s) => s.key == site.key);
    updated.insert(0, site);
    _sites = updated;
    await storage.saveSites(_sites);
    if (_activeSiteKey.isEmpty) {
      _activeSiteKey = site.key;
      await storage.setActiveSiteKey(_activeSiteKey);
    }
    notifyListeners();
  }

  Future<void> addCustomLiveSource(LiveSourceConfig source) async {
    final normalized = LiveSourceConfig(
      name: source.name.trim().isNotEmpty ? source.name.trim() : '自定义直播源',
      url: source.url.trim(),
    );
    final updated = List<LiveSourceConfig>.from(_liveSources);
    final existingIdx = updated.indexWhere((l) => l.url == normalized.url);
    if (existingIdx >= 0) {
      updated[existingIdx] = normalized;
    } else {
      updated.add(normalized);
    }
    _liveSources = updated;
    _lastImportedLiveUrl = normalized.url;
    _liveSourcesRevision++;
    await storage.saveLiveSources(_liveSources);
    notifyListeners();
  }

  /// Fetches and validates a remote M3U / TXT live playlist [url] BEFORE
  /// persisting, ensuring unreachable URLs or empty playlists fail fast with a
  /// clear [FormatException] instead of silently adding broken sources.
  Future<({LiveSourceConfig source, List<LiveGroup> groups, int channelCount})>
      importLivePlaylistUrl(
    String url, {
    String name = '',
  }) async {
    final trimmedUrl = url.trim();
    final uri = Uri.tryParse(trimmedUrl);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        trimmedUrl.contains(RegExp(r'\s'))) {
      throw const FormatException('直播源链接必须是有效的 http:// 或 https:// 地址');
    }

    final parsedGroups = await _liveEngine.fetchFromUrl(trimmedUrl);
    final validGroups = LiveEngine.filterValidGroups(parsedGroups);
    final channelCount =
        validGroups.fold<int>(0, (sum, g) => sum + g.channels.length);
    if (validGroups.isEmpty || channelCount == 0) {
      throw const FormatException('该链接未解析到有效的 M3U 或 TXT 直播频道');
    }

    final resolvedName = _resolveLiveSourceName(
      explicitName: name,
      url: trimmedUrl,
      groups: validGroups,
      isM3u: false,
    );
    final config = LiveSourceConfig(name: resolvedName, url: trimmedUrl);
    await addCustomLiveSource(config);
    return (
      source: config,
      groups: validGroups,
      channelCount: channelCount,
    );
  }

  /// Validates raw M3U (`#EXTM3U`/`#EXTINF`) or TVBox TXT (`频道名,url`/`#genre#`)
  /// text, atomically persists it under `<ApplicationSupportDirectory>/pushed_lives/`,
  /// deduplicates identical playlists, and notifies listeners for instant UI refresh.
  Future<
      ({
        LiveSourceConfig source,
        List<LiveGroup> groups,
        int channelCount,
        bool isM3u,
      })> importLivePlaylistText(
    String rawContent, {
    String name = '',
  }) async {
    final trimmed = rawContent.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('直播源文本内容不能为空');
    }
    final parsed = await _liveEngine.parseValidatedAsync(trimmed);
    if (parsed.groups.isEmpty || parsed.channelCount == 0) {
      throw const FormatException(
        '未识别到有效的 M3U 或 TXT 直播频道，请确认包含 #EXTM3U/#EXTINF 或「频道名,直播地址」格式',
      );
    }

    final localUrl = await storage.saveLocalLivePlaylist(
      trimmed,
      isM3u: parsed.isM3u,
    );
    final resolvedName = _resolveLiveSourceName(
      explicitName: name,
      url: '',
      groups: parsed.groups,
      isM3u: parsed.isM3u,
    );
    final config = LiveSourceConfig(name: resolvedName, url: localUrl);
    await addCustomLiveSource(config);
    return (
      source: config,
      groups: parsed.groups,
      channelCount: parsed.channelCount,
      isM3u: parsed.isM3u,
    );
  }

  static String _resolveLiveSourceName({
    required String explicitName,
    required String url,
    required List<LiveGroup> groups,
    required bool isM3u,
  }) {
    final cleaned = explicitName.trim();
    if (cleaned.isNotEmpty) return cleaned;

    if (url.isNotEmpty) {
      final uri = Uri.tryParse(url);
      if (uri != null) {
        final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : '';
        final stripped = seg.replaceFirst(RegExp(r'\.(m3u8?|txt)$', caseSensitive: false), '').trim();
        if (stripped.isNotEmpty && stripped.length <= 28) {
          return stripped;
        }
        if (uri.host.isNotEmpty) {
          return '直播源 · ${uri.host}';
        }
      }
    }

    if (groups.isNotEmpty &&
        groups.first.name.trim().isNotEmpty &&
        groups.first.name.trim() != '默认分组') {
      return '扫码直播 · ${groups.first.name.trim()}';
    }
    return isM3u ? '扫码直播源 (M3U)' : '扫码直播源 (TXT)';
  }

  Future<void> removeSite(String siteKey) async {
    final updated = List<SiteConfig>.from(_sites)
      ..removeWhere((s) => s.key == siteKey);
    _sites = updated;
    await storage.saveSites(_sites);
    if (_activeSiteKey == siteKey) {
      _activeSiteKey = _sites.isNotEmpty ? _sites.first.key : '';
      await storage.setActiveSiteKey(_activeSiteKey);
      _homeData = _activeSiteKey.isNotEmpty
          ? (await storage.readHomeSnapshot(_activeSiteKey) ??
              const HomePageData())
          : const HomePageData();
    }
    notifyListeners();
  }

  Future<void> removeLiveSource(String url) async {
    final updated = List<LiveSourceConfig>.from(_liveSources)
      ..removeWhere((l) => l.url == url);
    _liveSources = updated;
    if (_lastImportedLiveUrl == url) {
      _lastImportedLiveUrl = '';
    }
    _liveSourcesRevision++;
    await storage.saveLiveSources(_liveSources);
    if (StorageService.isLocalLiveSourceUrl(url)) {
      await storage.deleteLocalLivePlaylist(url);
    }
    notifyListeners();
  }

  /// Suggests Chinese movie/TV titles for Pinyin-initial queries (e.g. `QYN`),
  /// combining loaded Douban/site catalogs, history, favorites, and live
  /// public suggest endpoints.
  Future<List<String>> suggestTitles(String query, {int limit = 8}) async {
    final candidates = <String>[
      for (final item in _homeData.items) item.title,
    ];
    if (storage.isInitialized) {
      for (final item in storage.getWatchHistory()) {
        candidates.add(item.title);
      }
      for (final item in storage.getFavorites()) {
        candidates.add(item.title);
      }
      candidates.addAll(storage.getSearchHistory());
      final doubanSnap =
          await storage.readHomeSnapshot(DoubanDiscoveryEngine.siteKey);
      if (doubanSnap != null) {
        for (final item in doubanSnap.items) {
          candidates.add(item.title);
        }
      }
    }
    return _pinyinSuggest.suggest(
      query,
      localTitles: candidates,
      limit: limit,
    );
  }

  /// Convenience alias for [aggregateSearch].
  Stream<SearchChunk> searchStream(
    String keyword, {
    int concurrency = 4,
    List<SiteConfig>? sitesOverride,
  }) =>
      aggregateSearch(
        keyword,
        concurrency: concurrency,
        sitesOverride: sitesOverride,
      );

  Future<void> setActiveSite(String siteKey, {bool refreshHome = true}) async {
    if (siteKey == _activeSiteKey && !_homeData.isEmpty && !refreshHome) return;
    _activeSiteKey = siteKey;
    await storage.setActiveSiteKey(siteKey);

    final cached = await storage.readHomeSnapshot(siteKey);
    _homeData = cached ?? const HomePageData();
    _homeError = '';
    notifyListeners();

    if (refreshHome) {
      await loadHome(forceRefresh: true);
    }
  }

  /// Stale-While-Revalidate home loader: immediately surfaces cached snapshot,
  /// then asynchronously fetches fresh catalog data and updates the snapshot.
  Future<HomePageData> loadHome({bool forceRefresh = false}) async {
    final site = activeSite;
    if (site == null) {
      _homeData = const HomePageData();
      _homeError = '';
      notifyListeners();
      return _homeData;
    }

    if (!forceRefresh && _homeData.isEmpty) {
      final cached = await storage.readHomeSnapshot(site.key);
      if (cached != null && !cached.isEmpty) {
        _homeData = cached;
        notifyListeners();
      }
    }

    _isLoadingHome = true;
    _homeError = '';
    notifyListeners();

    try {
      final HomePageData fresh;
      if (DoubanDiscoveryEngine.isDoubanSiteKey(site.key)) {
        fresh = await _doubanDiscovery.fetchHome();
      } else if (site.type == SiteType.kanju) {
        fresh = await _kanjuEngine.fetchHome(site);
      } else if (site.type == SiteType.panHtml) {
        fresh = await _panSiteEngine.fetchHome(site);
      } else {
        fresh = await _cmsEngine.fetchHome(site);
      }
      if (!fresh.isEmpty) {
        _homeData = fresh;
        await storage.writeHomeSnapshot(site.key, fresh);
      }
      return _homeData;
    } catch (e) {
      _homeError = '加载站源「${site.name}」首页失败: $e';
      return _homeData;
    } finally {
      _isLoadingHome = false;
      notifyListeners();
    }
  }

  Future<List<BrowseFilterGroup>> loadCategoryFilters(
    VodCategory category, {
    SiteConfig? siteOverride,
  }) async {
    final site = siteOverride ?? activeSite;
    if (site == null) return BrowseFilterSelection.defaultGroups;
    if (site.type == SiteType.panHtml &&
        !DoubanDiscoveryEngine.isDoubanSiteKey(site.key)) {
      return _panSiteEngine.fetchCategoryFilters(
        site,
        category.typeId,
        showUrl: category.showUrl,
      );
    }
    return BrowseFilterSelection.defaultGroups;
  }

  Future<List<VodItem>> loadCategory(
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
    SiteConfig? siteOverride,
  }) async {
    final site = siteOverride ?? activeSite;
    if (site == null) return const [];
    if (DoubanDiscoveryEngine.isDoubanSiteKey(site.key)) {
      return _doubanDiscovery.fetchCategory(
        typeId,
        page: page,
        filters: filters,
      );
    }
    if (site.type == SiteType.kanju) {
      return _kanjuEngine.fetchCategory(site, typeId, page: page);
    }
    if (site.type == SiteType.panHtml) {
      return _panSiteEngine.fetchCategory(
        site,
        typeId,
        page: page,
        filters: filters,
      );
    }
    return _cmsEngine.fetchCategory(
      site,
      typeId,
      page: page,
      filters: filters,
    );
  }

  /// Fetches complete detail info for [item]. When [expandPanShares] is true,
  /// any unexpanded Quark / UC share link episode is automatically expanded
  /// into its full sorted episode list.
  Future<VodItem> loadDetail(
    VodItem item, {
    bool expandPanShares = true,
  }) async {
    final site = _findSiteByKey(item.siteKey);
    VodItem detailed = item;
    if (site != null) {
      final fetched = site.type == SiteType.kanju
          ? await _kanjuEngine.fetchDetail(site, item.id)
          : site.type == SiteType.panHtml
              ? await _panSiteEngine.fetchDetail(site, item.id)
              : await _cmsEngine.fetchDetail(site, item.id);
      if (fetched != null) {
        detailed = fetched.copyWith(
          posterUrl:
              fetched.posterUrl.isNotEmpty ? fetched.posterUrl : item.posterUrl,
          remarks: fetched.remarks.isNotEmpty ? fetched.remarks : item.remarks,
        );
      }
    }

    if (!expandPanShares || detailed.playSources.isEmpty) {
      return detailed;
    }

    final expandedSources = <PlaySource>[];
    for (final source in detailed.playSources) {
      final expandedEpisodes = <PlayEpisode>[];
      for (final ep in source.episodes) {
        if (ep.isPanLink && !ep.isExpandedPanFile) {
          try {
            final children = await _panResolver.expandShareEpisodes(ep);
            expandedEpisodes.addAll(children);
          } catch (_) {
            // Keep unexpanded share link so user still sees it and gets a clear message on play.
            expandedEpisodes.add(ep);
          }
        } else {
          expandedEpisodes.add(ep);
        }
      }
      expandedSources.add(source.copyWith(episodes: expandedEpisodes));
    }

    return detailed.copyWith(playSources: expandedSources);
  }

  Future<PlayableStream> resolveEpisodeStream(PlayEpisode episode) async {
    final kanju = KanjuSourceEngine.parseEpisodeUrl(episode.url);
    if (kanju != null) {
      final (siteKey, token) = kanju;
      final site = _findSiteByKey(siteKey) ?? _firstKanjuSite();
      if (site == null) {
        throw StateError('看剧AI源不存在或已被移除');
      }
      return _kanjuEngine.resolveEpisodeStream(site, token);
    }
    return _panResolver.resolvePlayableStream(episode);
  }

  SiteConfig? _firstKanjuSite() {
    for (final s in _sites) {
      if (s.type == SiteType.kanju && s.enabled) return s;
    }
    return null;
  }

  Future<List<LiveGroup>> loadLivePlaylist(LiveSourceConfig source) async {
    final rawGroups = StorageService.isLocalLiveSourceUrl(source.url)
        ? await _liveEngine.parseAsync(
            await storage.readLocalLivePlaylist(source.url),
          )
        : await _liveEngine.fetchFromUrl(source.url);
    return LiveEngine.filterValidGroups(rawGroups);
  }

  /// Concurrent multi-site real-time aggregate search.
  /// Pan / Wogg cloud-drive sites are ALWAYS scheduled first and marked with
  /// `isPanSite: true` so the UI keeps them pinned at the top of search results.
  Stream<SearchChunk> aggregateSearch(
    String keyword, {
    int concurrency = 4,
    List<SiteConfig>? sitesOverride,
  }) {
    final kw = keyword.trim();
    if (kw.isEmpty) {
      return const Stream<SearchChunk>.empty();
    }

    final preferPanFirst = hasCloudDriveBound;
    final candidates = _sortSitesForSearch(
      (sitesOverride ?? _sites)
          .where(
            (s) =>
                s.enabled &&
                s.searchable &&
                !DoubanDiscoveryEngine.isDoubanSiteKey(s.key),
          )
          .toList(),
      panFirst: preferPanFirst,
    );

    if (candidates.isEmpty) {
      return const Stream<SearchChunk>.empty();
    }

    final controller = StreamController<SearchChunk>();
    var cancelled = false;
    controller.onCancel = () {
      cancelled = true;
    };

    () async {
      // Smart search priority:
      // - Top-priority pan directory sites (e.g. wogg/玩偶) ALWAYS run at t=0
      //   regardless of whether cloud-drive Cookie is bound.
      // - Bound Quark/UC -> remaining 4K cloud-drive sites before CMS
      // - Unbound -> instant-play CMS sites alongside wogg, then remaining pan
      final woggSites = candidates
          .where((s) => isWoggPrioritySite(siteName: s.name, siteKey: s.key))
          .toList();
      final otherPanSites = candidates
          .where(
            (s) =>
                isPanPrioritySite(s) &&
                !isWoggPrioritySite(siteName: s.name, siteKey: s.key),
          )
          .toList();
      final normalSites = candidates.where((s) => !isPanPrioritySite(s)).toList();

      final sharedPostersByTitle = <String, String>{};

      Future<void> runBatch(
        List<SiteConfig> batch,
        bool isPan, {
        int? batchConcurrency,
      }) async {
        if (batch.isEmpty || cancelled) return;
        final cap = batchConcurrency ?? concurrency;
        var nextIndex = 0;
        final workerCount = cap < batch.length ? cap : batch.length;

        Future<void> worker() async {
          while (!cancelled) {
            if (nextIndex >= batch.length) return;
            final site = batch[nextIndex++];
            try {
              final rawItems = await (site.type == SiteType.kanju
                      ? _kanjuEngine.search(site, kw)
                      : site.type == SiteType.panHtml
                          ? _panSiteEngine.search(site, kw)
                          : _cmsEngine.search(site, kw))
                  .timeout(const Duration(seconds: 10));
              final items = backfillMissingPostersInItems(
                rawItems,
                externalPosters: sharedPostersByTitle,
              );
              for (final item in items) {
                final key = posterLookupKey(item.title);
                final sanitized = PosterUrlSanitizer.sanitize(item.posterUrl);
                if (key.isEmpty || sanitized.isEmpty) continue;
                final existing = sharedPostersByTitle[key];
                if (existing == null ||
                    _posterQualityScore(sanitized) >
                        _posterQualityScore(existing)) {
                  sharedPostersByTitle[key] = sanitized;
                }
              }
              if (!cancelled && !controller.isClosed) {
                controller.add(
                  SearchChunk(
                    siteKey: site.key,
                    siteName: site.name,
                    isPanSite: isPan,
                    items: items,
                    completed: false,
                  ),
                );
              }
            } catch (e) {
              if (!cancelled && !controller.isClosed) {
                controller.add(
                  SearchChunk(
                    siteKey: site.key,
                    siteName: site.name,
                    isPanSite: isPan,
                    items: const [],
                    completed: false,
                    error: e.toString(),
                  ),
                );
              }
            }
          }
        }

        await Future.wait(List.generate(workerCount, (_) => worker()));
      }

      // Run woggSites, otherPanSites, and normalSites concurrently so slow/dead
      // pan mirrors NEVER starve fast CMS sites at "已聚合 0 条 · 0 站". The UI
      // sorts emitted chunks via sortSearchChunks() to keep 玩偶哥哥 4K pinned #1.
      await Future.wait([
        runBatch(woggSites, true, batchConcurrency: woggSites.length),
        runBatch(
          otherPanSites,
          true,
          batchConcurrency: preferPanFirst ? 3 : 2,
        ),
        runBatch(normalSites, false, batchConcurrency: concurrency),
      ]);

      if (!cancelled && !controller.isClosed) {
        controller.add(
          const SearchChunk(
            siteKey: '',
            siteName: '',
            isPanSite: false,
            items: [],
            completed: true,
          ),
        );
        await controller.close();
      }
    }();

    return controller.stream;
  }

  /// Canonical normalized title key used to match sibling entries of the same
  /// movie/series across sites (e.g. `小城良方（臻彩）` and `小城良方` both map
  /// to `小城良方`).
  static String posterLookupKey(String rawTitle) {
    final cleaned = TitleCleaner.cleanTitle(rawTitle);
    return TitleCleaner.normalizeKey(cleaned.isNotEmpty ? cleaned : rawTitle);
  }

  static int _posterQualityScore(String url) {
    final lower = url.toLowerCase();
    if (lower.contains('doubanio.com') || lower.contains('tmdb.org')) {
      return 3;
    }
    if (lower.contains('gimg0.baidu.com') ||
        lower.contains('gimg1.baidu.com') ||
        lower.contains('gimg2.baidu.com')) {
      return 1;
    }
    return 2;
  }

  static bool _isUsablePosterUrl(String url, Set<String> blockedUrls) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return false;
    if (blockedUrls.contains(trimmed)) return false;
    return !PosterUrlSanitizer.isPlaceholderUrl(trimmed);
  }

  /// Borrows valid posters among sibling items sharing the same cleaned title
  /// (plus optional [externalPosters], e.g. Douban fallback URLs), while
  /// replacing any empty, placeholder, or runtime-failed ([blockedUrls]) URL.
  static List<VodItem> backfillMissingPostersInItems(
    List<VodItem> items, {
    Set<String> blockedUrls = const {},
    Map<String, String> externalPosters = const {},
  }) {
    if (items.isEmpty) return items;

    final bestByKey = <String, String>{};
    void registerCandidate(String key, String rawUrl) {
      if (key.isEmpty) return;
      final url = PosterUrlSanitizer.sanitize(rawUrl);
      if (url.isEmpty || blockedUrls.contains(url)) return;
      final existing = bestByKey[key];
      if (existing == null ||
          _posterQualityScore(url) > _posterQualityScore(existing)) {
        bestByKey[key] = url;
      }
    }

    for (final entry in externalPosters.entries) {
      registerCandidate(entry.key, entry.value);
    }
    for (final item in items) {
      if (_isUsablePosterUrl(item.posterUrl, blockedUrls)) {
        registerCandidate(posterLookupKey(item.title), item.posterUrl);
      }
    }

    var changed = false;
    final out = <VodItem>[];
    for (final item in items) {
      final usable = _isUsablePosterUrl(item.posterUrl, blockedUrls);
      if (usable) {
        out.add(item);
        continue;
      }
      final key = posterLookupKey(item.title);
      final borrowed = bestByKey[key] ?? '';
      if (borrowed != item.posterUrl) {
        changed = true;
        out.add(item.copyWith(posterUrl: borrowed));
      } else {
        out.add(item);
      }
    }
    return changed ? out : items;
  }

  /// Cross-chunk sibling poster backfill for aggregated search results:
  /// whenever any card has an empty, placeholder, or runtime-broken poster URL,
  /// it inherits the best valid poster from any same-title entry across all
  /// accumulated [chunks] (or [externalPosters] from Douban fallback).
  static List<SearchChunk> backfillMissingPosters(
    List<SearchChunk> chunks, {
    Set<String> blockedUrls = const {},
    Map<String, String> externalPosters = const {},
  }) {
    if (chunks.isEmpty) return chunks;

    final bestByKey = <String, String>{};
    void registerCandidate(String key, String rawUrl) {
      if (key.isEmpty) return;
      final url = PosterUrlSanitizer.sanitize(rawUrl);
      if (url.isEmpty || blockedUrls.contains(url)) return;
      final existing = bestByKey[key];
      if (existing == null ||
          _posterQualityScore(url) > _posterQualityScore(existing)) {
        bestByKey[key] = url;
      }
    }

    for (final entry in externalPosters.entries) {
      registerCandidate(entry.key, entry.value);
    }
    for (final chunk in chunks) {
      for (final item in chunk.items) {
        if (_isUsablePosterUrl(item.posterUrl, blockedUrls)) {
          registerCandidate(posterLookupKey(item.title), item.posterUrl);
        }
      }
    }

    var anyChanged = false;
    final updatedChunks = <SearchChunk>[];
    for (final chunk in chunks) {
      var chunkChanged = false;
      final updatedItems = <VodItem>[];
      for (final item in chunk.items) {
        final usable = _isUsablePosterUrl(item.posterUrl, blockedUrls);
        if (usable) {
          updatedItems.add(item);
          continue;
        }
        final key = posterLookupKey(item.title);
        final borrowed = bestByKey[key] ?? '';
        if (borrowed != item.posterUrl) {
          chunkChanged = true;
          updatedItems.add(item.copyWith(posterUrl: borrowed));
        } else {
          updatedItems.add(item);
        }
      }
      if (chunkChanged) {
        anyChanged = true;
        updatedChunks.add(
          SearchChunk(
            siteKey: chunk.siteKey,
            siteName: chunk.siteName,
            isPanSite: chunk.isPanSite,
            items: updatedItems,
            completed: chunk.completed,
            error: chunk.error,
          ),
        );
      } else {
        updatedChunks.add(chunk);
      }
    }
    return anyChanged ? updatedChunks : chunks;
  }

  /// Deterministically sorts accumulated search chunks:
  /// - `wogg` / `玩偶` priority pan sites ALWAYS pin #1 regardless of Cookie.
  /// - When [panFirst] is true (cloud drive bound): remaining pan sites next.
  /// - When [panFirst] is false (no cloud drive bound): instant-play CMS next.
  static List<SearchChunk> sortSearchChunks(
    List<SearchChunk> chunks, {
    bool panFirst = true,
  }) {
    final copy = List<SearchChunk>.from(chunks);
    copy.sort((a, b) {
      final woggA = isWoggPrioritySite(siteName: a.siteName, siteKey: a.siteKey);
      final woggB = isWoggPrioritySite(siteName: b.siteName, siteKey: b.siteKey);
      if (woggA != woggB) {
        return woggA ? -1 : 1;
      }
      if (a.isPanSite != b.isPanSite) {
        if (panFirst) {
          return a.isPanSite ? -1 : 1;
        }
        return a.isPanSite ? 1 : -1;
      }
      return 0;
    });
    return copy;
  }

  static bool isWoggPrioritySite({
    required String siteName,
    required String siteKey,
  }) {
    final lowerName = siteName.toLowerCase();
    final lowerKey = siteKey.toLowerCase();
    return lowerName.contains('玩偶') ||
        lowerKey.contains('wogg') ||
        lowerKey.contains('wanou');
  }

  static bool isPanPrioritySite(SiteConfig site) {
    return site.type == SiteType.panHtml ||
        TitleCleaner.isPanPreferredSite(site.name, site.key);
  }

  Future<void> _applyImportResult(
    SubscriptionImportResult result, {
    String? subscriptionUrl,
  }) async {
    if (subscriptionUrl != null && subscriptionUrl.trim().isNotEmpty) {
      await storage.setSubscriptionUrl(subscriptionUrl.trim());
    }
    if (result.sites.isNotEmpty) {
      _sites = _sortSitesByOrder(
        result.sites
            .where((s) => !DoubanDiscoveryEngine.isDoubanSiteKey(s.key))
            .toList(),
      );
      await storage.saveSites(_sites);
      if (_activeSiteKey.isEmpty) {
        _activeSiteKey = DoubanDiscoveryEngine.siteKey;
        await storage.setActiveSiteKey(_activeSiteKey);
      } else if (!DoubanDiscoveryEngine.isDoubanSiteKey(_activeSiteKey) &&
          !_sites.any((s) => s.key == _activeSiteKey)) {
        _activeSiteKey = DoubanDiscoveryEngine.siteKey;
        await storage.setActiveSiteKey(_activeSiteKey);
      }
    }
    if (result.lives.isNotEmpty) {
      final previousLiveUrls = _liveSources.map((l) => l.url).toList();
      final nextLiveUrls = result.lives.map((l) => l.url).toSet();
      _liveSources = result.lives;
      if (_lastImportedLiveUrl.isNotEmpty &&
          !nextLiveUrls.contains(_lastImportedLiveUrl)) {
        _lastImportedLiveUrl = '';
      }
      _liveSourcesRevision++;
      await storage.saveLiveSources(_liveSources);
      for (final oldUrl in previousLiveUrls) {
        if (StorageService.isLocalLiveSourceUrl(oldUrl) &&
            !nextLiveUrls.contains(oldUrl)) {
          await storage.deleteLocalLivePlaylist(oldUrl);
        }
      }
    }
    notifyListeners();
  }

  SiteConfig? _findSiteByKey(String key) {
    for (final s in _sites) {
      if (s.key == key) return s;
    }
    return null;
  }

  static List<SiteConfig> _sortSitesByOrder(List<SiteConfig> list) {
    final copy = List<SiteConfig>.from(list);
    copy.sort((a, b) => a.order.compareTo(b.order));
    return copy;
  }

  static List<SiteConfig> _sortSitesForSearch(
    List<SiteConfig> list, {
    required bool panFirst,
  }) {
    final copy = List<SiteConfig>.from(list);
    copy.sort((a, b) {
      final woggA = isWoggPrioritySite(siteName: a.name, siteKey: a.key);
      final woggB = isWoggPrioritySite(siteName: b.name, siteKey: b.key);
      if (woggA != woggB) return woggA ? -1 : 1;
      final panA = isPanPrioritySite(a);
      final panB = isPanPrioritySite(b);
      if (panA != panB) {
        if (panFirst) return panA ? -1 : 1;
        return panA ? 1 : -1;
      }
      return a.order.compareTo(b.order);
    });
    return copy;
  }
}
