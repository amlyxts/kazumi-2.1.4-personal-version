// [my新增] bgm 搜索关键词变体派生单测 — 收藏流命中提升的回归防线:
// 源站命名 (纯名 / 标签 ～副标题～ / 带量词集数) 必须派生出覆盖主条目
// 与副标题的多组关键词。
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';

void main() {
  group('BgmWebService.searchKeywordVariants', () {
    test('标签 ～副标题～ 形态派生全名/头标签/副标题', () {
      final variants = BgmWebService.searchKeywordVariants(
          'so_low ～雙胞胎姐妹的葛4～');
      expect(variants.first, 'so_low ～雙胞胎姐妹的葛4～');
      expect(variants, contains('so_low'));
      expect(variants, contains('雙胞胎姐妹的葛4'));
    });

    test('副标题形态派生去尾主名 (首个 ～ 前段)', () {
      final variants = BgmWebService.searchKeywordVariants(
          '听我的话！催眠女友～奴隶洗...');
      expect(variants.first, '听我的话！催眠女友～奴隶洗...');
      expect(variants, contains('听我的话！催眠女友'));
      expect(variants, contains('奴隶洗...'));
    });

    test('带量词集数形态派生命名清洗名', () {
      final variants = BgmWebService.searchKeywordVariants('作品名 第4话');
      expect(variants, contains('作品名'));
      expect(variants.first, '作品名 第4话');
    });

    test('去重保序且过滤单字符项', () {
      final variants = BgmWebService.searchKeywordVariants('作品名 ～作品名～');
      // 头标签 "作品名" 与命名清洗重复 → 去重; 单字符项不派生
      expect(variants.where((v) => v == '作品名'), hasLength(1));
      expect(variants.every((v) => v.length >= 2), isTrue);
    });
  });
}
