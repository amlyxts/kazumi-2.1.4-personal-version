import 'package:kazumi/modules/collect/collect_module.dart';

/// [my修复 20261206] 收藏条目的展示评分：条目自带评分优先；里番区的源站
/// 直连条目（本地哈希 id）没有 bgm 评分，但做过 bgm 关联的话，关联元数据
/// 里带着 bgm 评分（associateFromInfo 双写给 bgmAssoc['score']）。
///
/// 原先卡片展示与"评分最高"排序都只读 bangumiItem.ratingScore，导致
/// 关联过的里番条目既不显示评分、排序时也一律沉底。展示与排序共用本函数，
/// 保证两处口径一致。
double effectiveRatingOf(CollectedBangumi entry) {
  final own = entry.bangumiItem.ratingScore;
  if (own > 0) return own;
  final raw = entry.bgmAssoc?['score'];
  final score = raw is num ? raw.toDouble() : double.tryParse('$raw');
  return (score != null && score > 0) ? score : 0;
}
