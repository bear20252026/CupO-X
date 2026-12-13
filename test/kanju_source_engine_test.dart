import 'package:flutter_test/flutter_test.dart';

import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/sources/kanju_source_engine.dart';

SiteConfig _site() => const SiteConfig(
      key: 'kanju',
      name: '看剧AI',
      type: SiteType.kanju,
      apiUrl: 'https://kanju43.com',
    );

void main() {
  test('parseBrowseCards maps catalog cards to VodItem', () {
    final decoded = {
      'cards': [
        {
          'id': 'av_abc',
          'title': '捕获',
          'poster_url': 'https://img.example/p.webp',
          'remarks': '高清',
          'content_kind': 'movie',
          'year': 2026,
          'area': '美国',
          'actors': ['A', 'B'],
          'directors': ['C'],
        },
        {'id': '', 'title': '无ID应跳过'},
      ],
    };
    final items = KanjuSourceEngine.parseBrowseCards(decoded, _site());
    expect(items.length, 1);
    expect(items.first.id, 'av_abc');
    expect(items.first.title, '捕获');
    expect(items.first.remarks, '高清');
    expect(items.first.typeName, '电影');
    expect(items.first.year, '2026');
    expect(items.first.actor, 'A / B');
  });

  test('parseDetailVod builds kanju episode URLs from tokens', () {
    final decoded = {
      'id': 'av_xyz',
      'title': '棋魂',
      'content_kind': 'anime',
      'remarks': '更新至12集',
      'episodes': [
        {
          'key': 'e-0001',
          'title': '第1集',
          'display_name': '01',
          'number': 1,
          'token': 'av_tok1',
        },
        {
          'key': 'e-0002',
          'title': '第2集',
          'display_name': '02',
          'number': 2,
          'token': 'av_tok2',
        },
        {'key': 'e-0003', 'title': '第3集', 'token': ''},
      ],
    };
    final item = KanjuSourceEngine.parseDetailVod(decoded, _site());
    expect(item, isNotNull);
    expect(item!.title, '棋魂');
    expect(item.typeName, '动漫');
    expect(item.playSources.length, 1);
    final eps = item.playSources.first.episodes;
    expect(eps.length, 2);
    expect(eps[0].name, '01');
    expect(eps[0].url, 'kanju://kanju/av_tok1');
    expect(eps[1].url, 'kanju://kanju/av_tok2');
    expect(eps[0].panProvider, isEmpty);
  });

  test('episode url round trip', () {
    final parsed = KanjuSourceEngine.parseEpisodeUrl('kanju://kanju/av_to-k_en');
    expect(parsed, isNotNull);
    expect(parsed!.$1, 'kanju');
    expect(parsed.$2, 'av_to-k_en');
    expect(KanjuSourceEngine.parseEpisodeUrl('https://other'), isNull);
  });

  test('pickBestLine prefers highest weight resolved line', () {
    final lines = [
      {
        'label': '低优先',
        'url': 'https://a/index.m3u8?verify=1',
        'resolved': true,
        'preference_weight': 100,
      },
      {
        'label': '高优先',
        'url': 'https://b/index.m3u8?verify=2',
        'resolved': true,
        'preference_weight': 950,
      },
      {
        'label': '未解析',
        'url': '',
        'resolved': false,
        'preference_weight': 999,
      },
    ];
    final picked = KanjuSourceEngine.pickBestLine(lines);
    expect(picked, isNotNull);
    expect(picked!['label'], '高优先');
    expect(KanjuSourceEngine.pickBestLine(null), isNull);
  });

  test('SiteType parses kanju value', () {
    expect(SiteType.fromJsonValue('kanju'), SiteType.kanju);
    expect(SiteType.kanju.toJsonValue(), 'kanju');
  });
}
