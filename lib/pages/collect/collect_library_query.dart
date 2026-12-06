import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_type.dart';
import 'package:kazumi/pages/collect/collect_entry_rating.dart';

enum CollectSort {
  recentlyChanged('最近变更'),
  title('番剧名称'),
  rating('评分最高'),
  airDate('开播时间');

  const CollectSort(this.label);
  final String label;
}

class CollectLibraryQuery {
  CollectLibraryQuery(Iterable<CollectedBangumi> items, String query)
      : _matches = _match(items, query);

  final List<CollectedBangumi> _matches;

  static List<CollectedBangumi> _match(
      Iterable<CollectedBangumi> items, String query) {
    final terms = query.trim().toLowerCase().split(RegExp(r'\s+'));
    // [my修改] section 过滤上移到页面层 (追番页滤里番/里番页只喂里番),
    // 本查询只做标题匹配 — CollectLibraryView 从此数据来源无关。
    return items.where((entry) {
      if (!CollectType.fromValue(entry.type).isCollected) return false;
      final item = entry.bangumiItem;
      final names =
          [item.nameCn, item.name, ...item.alias].join('\n').toLowerCase();
      return terms.every(names.contains);
    }).toList();
  }

  int count(CollectType? type) => type == null
      ? _matches.length
      : _matches.where((entry) => entry.type == type.value).length;

  List<CollectedBangumi> results(CollectType? type, CollectSort sort) {
    final result = _matches
        .where((entry) => type == null || entry.type == type.value)
        .toList();
    result.sort((a, b) {
      final comparison = switch (sort) {
        CollectSort.recentlyChanged => b.time.compareTo(a.time),
        CollectSort.title => titleOf(a).toLowerCase().compareTo(
              titleOf(b).toLowerCase(),
            ),
        CollectSort.rating =>
          // 与卡片展示同一口径：关联过的里番条目用 bgmAssoc 里的评分参与排序。
          effectiveRatingOf(b).compareTo(effectiveRatingOf(a)),
        CollectSort.airDate => _airDate(b).compareTo(_airDate(a)),
      };
      if (comparison != 0) return comparison;
      final byTime = b.time.compareTo(a.time);
      return byTime != 0
          ? byTime
          : a.bangumiItem.id.compareTo(b.bangumiItem.id);
    });
    return result;
  }

  static String titleOf(CollectedBangumi entry) {
    final item = entry.bangumiItem;
    return item.nameCn.trim().isNotEmpty ? item.nameCn : item.name;
  }

  static DateTime _airDate(CollectedBangumi entry) =>
      DateTime.tryParse(entry.bangumiItem.airDate) ?? DateTime(0);
}
