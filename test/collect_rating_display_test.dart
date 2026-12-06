import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_type.dart';
import 'package:kazumi/pages/collect/collect_entry_rating.dart';
import 'package:kazumi/pages/collect/collect_library_query.dart';

/// [my修复 20261206] 里番收藏只有部分条目显示评分。
///
/// 原因：里番区大多是源站直连条目（本地哈希 id），没有 bgm 评分
/// （ratingScore=0）；做过 bgm 关联的条目，评分在 bgmAssoc['score'] 里，
/// 但卡片原先只读 ratingScore。修复：条目自带评分优先，否则回退到关联
/// 元数据里的 bgm 评分；"评分最高"排序共用同一口径。
void main() {
  CollectedBangumi entry({
    int id = 100,
    String name = 'n',
    double ratingScore = 0,
    Map<String, dynamic>? assoc,
    DateTime? time,
  }) {
    return CollectedBangumi(
      BangumiItem(
        id: id,
        type: 2,
        name: name,
        nameCn: '',
        summary: '',
        airDate: '2024-01-01',
        airWeekday: 4,
        rank: 0,
        images: const {'large': '', 'common': ''},
        tags: const [],
        alias: const [],
        ratingScore: ratingScore,
        votes: 0,
        votesCount: const [],
        info: '',
      ),
      time ?? DateTime.fromMillisecondsSinceEpoch(0),
      CollectType.watching.value,
      bgmAssoc: assoc,
    );
  }

  test('条目自带评分优先', () {
    expect(effectiveRatingOf(entry(ratingScore: 7.3)), 7.3);
  });

  test('无自带评分时回退到 bgm 关联评分（里番直连条目）', () {
    expect(effectiveRatingOf(entry(assoc: {'bgmId': 1, 'score': 8.1})), 8.1);
  });

  test('有自带评分时关联评分不覆盖', () {
    expect(
      effectiveRatingOf(
        entry(ratingScore: 7.3, assoc: {'bgmId': 1, 'score': 8.1}),
      ),
      7.3,
    );
  });

  test('无评分来源 / 关联评分为 0 或非法 → 0（卡片不显示）', () {
    expect(effectiveRatingOf(entry()), 0);
    expect(effectiveRatingOf(entry(assoc: {'bgmId': 1, 'score': 0})), 0);
    expect(effectiveRatingOf(entry(assoc: {'bgmId': 1, 'score': 'x'})), 0);
    expect(effectiveRatingOf(entry(assoc: {'bgmId': 1})), 0);
  });

  test('评分最高排序：关联评分参与，不再一律沉底', () {
    final query = CollectLibraryQuery(
      [
        entry(id: 1, name: '无评分'),
        entry(id: 2, name: '自带评分', ratingScore: 7.0),
        entry(id: 3, name: '关联评分', assoc: {'bgmId': 1, 'score': 8.1}),
      ],
      '',
    );
    final sorted = query.results(null, CollectSort.rating);
    expect(
      sorted.map((e) => e.bangumiItem.name).toList(),
      ['关联评分', '自带评分', '无评分'],
      reason: '关联评分 8.1 应排第一，自带 7.0 次之，无评分最后',
    );
  });
}
