import 'dart:math';
import 'package:kazumi/request/apis/bangumi_api.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/services/bgm/bgm_web_service.dart';
import 'package:kazumi/services/network/bangumi_acceleration.dart';
import 'package:kazumi/utils/constants.dart';
import 'package:mobx/mobx.dart';

part 'popular_controller.g.dart';

class PopularController = _PopularController with _$PopularController;

abstract class _PopularController with Store {
  static const int _trendPageSize = 24;

  int _trendOffset = 0;

  @observable
  String currentTag = '';

  @observable
  ObservableList<BangumiItem> bangumiList = ObservableList.of([]);

  @observable
  ObservableList<BangumiItem> trendList = ObservableList.of([]);

  double scrollOffset = 0.0;

  @observable
  bool isLoadingMore = false;

  @observable
  bool isTimeOut = false;

  bool get _bangumiMirrorEnabled =>
      BangumiAcceleration.current == BangumiAcceleration.mirror;

  void setCurrentTag(String s) {
    currentTag = s;
  }

  void clearBangumiList() {
    bangumiList.clear();
  }

  // Async actions commit each segment between awaits as one transaction,
  // batching the completion writes into a single notification.
  @action
  Future<void> queryBangumiByTrend({String type = 'add'}) async {
    if (type == 'init') {
      trendList.clear();
      _trendOffset = 0;
    }
    isLoadingMore = true;
    final result = _bangumiMirrorEnabled
        ? await BangumiApi.getBangumiMirrorPopularSubjects(
            limit: _trendPageSize,
            offset: _trendOffset,
          )
        : await BangumiApi.getBangumiTrendsList(
            limit: _trendPageSize,
            offset: _trendOffset,
          );
    if (result.isNotEmpty) {
      _trendOffset += _trendPageSize;
    }
    final existingIds = trendList.map((item) => item.id).toSet();
    trendList.addAll(result.where((item) => existingIds.add(item.id)));
    isLoadingMore = false;
    isTimeOut = trendList.isEmpty;
  }

  // [my新增] 里番分类数据通道记忆: 'api'/'web' (init 实测定型, 翻页同
  // 通道; 重进分类时重试 API 优先)
  String _adultChannel = '';

  void _addUnique(List<BangumiItem> result) {
    final existingIds = bangumiList.map((item) => item.id).toSet();
    bangumiList.addAll(result.where((item) => existingIds.add(item.id)));
  }

  @action
  Future<void> queryBangumiByTag({String type = 'add'}) async {
    // [my新增] 里番分类: API nsfw:true 认证分支优先 (热门页同款 v0 搜索
    // 端点), 空/失败回退 web 通道 (bgm 网页标签浏览解析); 通道记忆供翻页
    // 沿用, 重进分类时重试 API 优先
    if (currentTag == kAdultCategoryTag) {
      if (type == 'init') {
        bangumiList.clear();
        _adultChannel = '';
      }
      isLoadingMore = true;
      if (_adultChannel != 'web') {
        final apiResult = await BangumiApi.getBangumiAdultList(
            offset: bangumiList.length);
        if (apiResult.isNotEmpty) {
          _adultChannel = 'api';
          _addUnique(apiResult);
          isLoadingMore = false;
          isTimeOut = bangumiList.isEmpty;
          return;
        }
      }
      final webResult = await BgmWebService.fetchAdultBrowserPage(
          page: bangumiList.length ~/ 24 + 1);
      _adultChannel = 'web';
      _addUnique(webResult);
      isLoadingMore = false;
      isTimeOut = bangumiList.isEmpty;
      return;
    }
    if (type == 'init') {
      bangumiList.clear();
    }
    isLoadingMore = true;
    var tag = currentTag;
    var result = _bangumiMirrorEnabled
        ? await BangumiApi.getBangumiMirrorPopularSubjects(
            tag: tag,
            offset: bangumiList.length,
          )
        : await BangumiApi.getBangumiList(
            rank: Random().nextInt(8000) + 1,
            tag: tag,
          );
    _addUnique(result);
    isLoadingMore = false;
    isTimeOut = bangumiList.isEmpty;
  }
}
