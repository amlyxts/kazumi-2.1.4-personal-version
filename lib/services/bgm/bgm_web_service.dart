// [my新增] bgm.tv 网页搜索服务 — 里番收藏 bgm 关联的自动找 ID 通道。
//
// 背景: bgm API 搜索端点对 nsfw 条目硬过滤 (合规, 认证无效, 实测搜索/
// 收藏列表双端一致), 但网页版登录态搜索放行。传输层分派 (单一入口在
// search): Windows 走 app 内嵌 WebView, 其余平台走系统 curl + 手动贴的
// cookie (bgm 边缘按 TLS/HTTP 指纹拦 dart 栈)。详情按 ID 直取须带认证
// token, 未认证一律 404 (见 BangumiApi.getBangumiInfoByIDAuth)。
//
// 解析 = bgm 网页搜索是服务端渲染 HTML, 结构稳定多年:
//   多结果: <li id="item_{id}" class="item"> 内含 <a href="/subject/{id}" title="名">
//   单结果: 302 直达 /subject/{id} (整页为条目页, 无 item 块)
// 挑战/未登录: 返回页无结果块 → 空列表 (调用方提示 cookie 失效)。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/adult_bgm_assoc_merge.dart';
import 'package:kazumi/pages/direct_search/series_detector.dart';
import 'package:kazumi/services/plugin/captcha_ocr_service.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/plugin/webview_page_fetch_service.dart';
import 'package:kazumi/utils/curl_runner.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:path_provider/path_provider.dart';

class BgmWebSubject {
  const BgmWebSubject({required this.id, required this.name});
  final int id;
  final String name; // 页面展示名 (日文原名或中文, 用于相似度匹配)
}

/// [my新增 B1 20261209] 自动匹配裁决结果 (纯函数 decideBgmMatch 产出)。
class BgmMatchDecision {
  const BgmMatchDecision({
    required this.best,
    required this.bestScore,
    required this.runnerUpScore,
    required this.auto,
    required this.ambiguous,
  });

  final BgmWebSubject? best;
  final double bestScore;

  /// 次优分 (候选不足 2 条时为 0)。
  final double runnerUpScore;

  /// 达阈值且无歧义 → 自动关联。
  final bool auto;

  /// 最优/次优分差 < margin → 进手动确认队列 (即使已达阈值)。
  final bool ambiguous;
}

/// [A3.3] 关联变更来源 — 同步服务只允许订阅 localUserChange (remoteApplied
/// 是同步自身落地的回声, 再推送会成环)。
enum AdultBgmAssocChangeSource { localUserChange, remoteApplied }

class AdultBgmAssocChangeEvent {
  const AdultBgmAssocChangeEvent(this.key, this.source);
  final String key;
  final AdultBgmAssocChangeSource source;
}

class BgmWebService {
  BgmWebService._();

  // —— [my新增] 自动登录 (bgm 表单 POST, 验证码默认不触发) ——

  /// 表单登录: GET /login (formhash + cookie jar) → POST /FollowTheRabbit。
  /// bgm 2026-11 起登录必带验证码 (captcha_challenge_field 必填): 首轮
  /// 裸 POST 必被 "验证码错误" 拒, 从失败响应页提取验证码图 src → OCR →
  /// 重试 (最多 3 轮)。成功 = 302 且 Set-Cookie 含登录态。
  /// 返回完整 cookie 串; 失败抛异常 (信息含原因)。
  static Future<String> webLogin(String email, String password) async {
    final jar = <String, String>{};
    String cookieHeader() =>
        jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
    void eat(List<String> setCookies) {
      for (final set in setCookies) {
        final pair = set.split(';').first;
        final i = pair.indexOf('=');
        if (i > 0) jar[pair.substring(0, i)] = pair.substring(i + 1);
      }
    }

    // [my发现] bgm 主 JS (min/g=js) 内 chiiLib.login.genCaptcha: 注入
    // img src='/signup/captcha?<时间戳>' — 验证码图唯一来源; 服务端强制
    // captcha_challenge_field (缺 = "验证码错误"), 每次登录都必须取图。
    for (var attempt = 1; attempt <= 5; attempt++) {
      // 1) GET /login: formhash + 会话 cookie
      final lr = await _curlRequest(
        'GET',
        'https://bgm.tv/login',
        cookie: cookieHeader(),
      );
      eat(lr.setCookies);
      final formhash =
          RegExp(
            r'name="formhash"[^>]*value="([^"]*)"',
          ).firstMatch(lr.body)?.group(1) ??
          '';
      if (formhash.isEmpty) {
        throw Exception(
          'bgm 登录失败: 登录页不可达 (HTTP ${lr.statusCode}, 疑似限流, 请稍后再试)',
        );
      }
      // 2) 取验证码图 → OCR (每轮新图)
      final captchaUrl =
          'https://bgm.tv/signup/captcha?${DateTime.now().millisecondsSinceEpoch}';
      final ir = await _curlRequest('GET', captchaUrl, cookie: cookieHeader());
      KazumiLogger().i(
        'BgmLogin: captcha HTTP ${ir.statusCode} ${ir.bytes.length}B',
      );
      if (ir.statusCode != 200 || ir.bytes.isEmpty) {
        throw Exception('bgm 登录失败: 验证码获取失败 (HTTP ${ir.statusCode})');
      }
      final captchaAnswer = await CaptchaOcrService.solve(ir.bytes);
      KazumiLogger().i(
        'BgmLogin: OCR result=${captchaAnswer == null ? "null" : captchaAnswer}',
      );
      if (captchaAnswer == null || captchaAnswer.trim().isEmpty) {
        throw Exception('bgm 登录失败: 验证码识别失败 (检查 OCR 渠道配置)');
      }
      // 3) POST /FollowTheRabbit
      final fields = <String, String>{
        'formhash': formhash,
        'referer': '',
        'dreferer': '',
        'email': email,
        'password': password,
        'captcha_challenge_field': captchaAnswer.trim(),
        'cookietime': '2592000',
        'loginsubmit': '登录',
      };
      final pr = await _curlRequest(
        'POST',
        'https://bgm.tv/FollowTheRabbit',
        cookie: cookieHeader(),
        formFields: fields,
      );
      eat(pr.setCookies);
      // 成功 = 302 (且 Set-Cookie 发了记忆登录态)
      if (pr.statusCode == 302 &&
          (jar['chii_sec_id'] ?? '').isNotEmpty &&
          !(jar['chii_sec_id'] ?? '').startsWith('deleted')) {
        return cookieHeader();
      }
      final errText = RegExp(
        r'(验证码错误|密码错误|邮箱或密码|账号不存在|过于频繁|已停用|已删除)[^<]{0,40}',
      ).firstMatch(pr.body)?.group(0);
      KazumiLogger().w(
        'BgmLogin: attempt $attempt failed (HTTP ${pr.statusCode}) err=$errText',
      );
    }
    throw Exception(
      'bgm 登录失败: 5 次尝试后仍未成功 (bgm 对非浏览器指纹强制验证码; 请改用手动贴 cookie: F12 → 网络 → 复制 Cookie 头)',
    );
  }

  /// [my新增] webview 取页通道支持平台 — bgm 搜索共享登录态走此通道
  /// (Windows = WebView2; iOS/Android = flutter_inappwebview, 登录页与
  /// headless 共享默认 cookie store)。其余平台走 curl + cookie。
  static bool get webviewFetchSupported =>
      Platform.isWindows || Platform.isIOS || Platform.isAndroid;

  /// [核心] 使用前自动检查: cookie 空/失效 → 用存储的账号自动重登。
  /// 账号未配置时抛异常 (调用方引导填写)。返回可用 cookie。
  static Future<String> ensureCookie() async {
    // [my方案] webview 通道平台搜索走共享登录会话, 无需 cookie;
    // 自动登录 (webLogin) 被 bgm 指纹反爬封死, 保留给其余平台
    if (webviewFetchSupported) return '';
    final cookie = _cookie;
    if (cookie.isNotEmpty) {
      try {
        final ok = (await search('bangumi')).isNotEmpty;
        if (ok) return cookie;
      } catch (_) {}
    }
    final email = GStorage.getSetting(SettingsKeys.bgmAccountEmail).trim();
    final password = GStorage.getSetting(
      SettingsKeys.bgmAccountPassword,
    ).trim();
    if (email.isEmpty || password.isEmpty) {
      throw Exception('bgm 网页 cookie 缺失且未配置自动登录账号');
    }
    final fresh = await webLogin(email, password);
    GStorage.putSetting(SettingsKeys.bgmWebCookie, fresh);
    _cookieOverride = fresh;
    return fresh;
  }

  static String? _cookieOverride;

  /// [my新增] 手动保存 cookie 后调用: 清内存 override, 下次读设置里的新值
  static void resetCookieOverride() {
    _cookieOverride = null;
  }

  static String get _cookie =>
      _cookieOverride ?? GStorage.getSetting(SettingsKeys.bgmWebCookie).trim();

  // —— [my新增] curl 传输层 — bgm 边缘按 TLS/HTTP 指纹拦 dart 栈
  // (实测同 UA/代理/参数: dart HttpClient 400, 系统 curl 200; 与
  // direct_search 的 CF 拦截同型, 系统 curl 走 Schannel 指纹可过)。
  // [my重构] 现仅两条路径使用: 非 Windows 平台的 search 与 webLogin
  // (Windows 搜索/删除已全量走 WebView, 见上方传输层分派说明)。
  // [my修复 F17+F18 20261128] curl 可执行解析走 PATH 化共享判定 (POSIX
  // 恢复可用——原 System32 硬编码使 Linux/macOS 恒报 curl.exe 不可用),
  // 执行/响应解析收口统一 runCurl (Clash 代理缺省/UA/表单 POST/超时不变)。
  static Future<_BgmCurlResponse> _curlRequest(
    String method,
    String url, {
    String cookie = '',
    bool followRedirects = false,
    Map<String, String>? formFields,
  }) async {
    // 代理语义与原 dart 栈一致: 默认走 Clash, KAZUMI_NO_CLASH=1 直连
    final proxyArgs = Platform.environment['KAZUMI_NO_CLASH'] == '1'
        ? const <String>[]
        : const ['--proxy', 'http://127.0.0.1:7897'];
    final r = await runCurl(
      CurlHttpRequest(
        url: url,
        method: method,
        cookie: cookie,
        userAgent:
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36',
        body: method == 'POST'
            ? (formFields ?? const {}).entries
                  .map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}')
                  .join('&')
            : null,
        contentType: method == 'POST'
            ? 'application/x-www-form-urlencoded'
            : null,
        followRedirects: followRedirects,
        maxTimeSeconds: 25,
        proxyArgs: proxyArgs,
      ),
    );
    if (r.exitCode != 0) {
      throw Exception('curl 传输失败 (exit ${r.exitCode})');
    }
    KazumiLogger().i(
      'BgmCurl: $method ${Uri.parse(url).host}${Uri.parse(url).path} -> ${r.statusCode}, ${r.bodyBytes.length}B, redirects=${followRedirects ? "on" : "off"}, loc=${r.location ?? "-"}',
    );
    return _BgmCurlResponse(
      statusCode: r.statusCode,
      setCookies: r.setCookies,
      location: r.location,
      body: r.bodyText,
      bytes: r.bodyBytes,
    );
  }

  /// 网页搜索: 返回候选条目 (id + 展示名)。空列表 = 无结果或未登录。
  ///
  /// [my方案] Windows 走 app 内嵌 WebView 抓取: bgm 边缘按 TLS 指纹给
  /// 降级会话 (curl/dart 带有效登录 cookie 也按未登录处理 — R18 过滤、
  /// 登录 POST 恒拒, 2026-11-20 全链实测), WebView 与登录页共享
  /// WebView2 用户数据目录 = 登录态 + 真指纹, nsfw 结果可见。
  /// 其余平台回落 curl cookie 线。
  /// [my新增] bgm 搜索词清洗: 剥裸尾集数 ("櫻春女學院的男優 1" →
  /// "櫻春女學院的男優") — bgm 条目是系列级 (无集数), 尾数字既拖累
  /// 搜索命中率也拉低相似度。用户实测反馈的 7 条失败里 4 条此模式。
  static String cleanSearchTitle(String raw) =>
      raw.replaceFirst(RegExp(r'[\s　]+\d+$'), '').trim();

  // —— [my新增 B1 20261209] 自动匹配纯逻辑 (阈值可配 + 歧义判定) ——

  /// [B1.2] 歧义边距: 最优与次优分差小于该值 → 即使最优达阈值也进手动
  /// 确认队列 (防"阈值一降就乱配"); 候选不足 2 条时不适用。
  static const double bgmMatchAmbiguityMargin = 0.08;

  /// [B1.1] 阈值合法区间与默认值 (0.5 保持旧行为可用; 默认自 0.5 上调
  /// 0.6 — 0.5 偏低致错配, 用户已确认)。
  static const double bgmMatchThresholdMin = 0.5;
  static const double bgmMatchThresholdMax = 0.95;
  static const double bgmMatchThresholdDefault = 0.6;

  /// [B1.1] 读取阈值 — 存储值 NaN/越界/非数字 → 回退默认 0.6 并记日志
  /// (不抛错不崩); 合法值原样返回 (判定含等号: score >= threshold)。
  static double readBgmMatchThreshold() {
    final raw = GStorage.getSetting(SettingsKeys.bgmMatchThreshold);
    if (raw.isNaN || raw < bgmMatchThresholdMin || raw > bgmMatchThresholdMax) {
      KazumiLogger().w(
        'BgmMatch: 阈值存储值非法 ($raw), 回退默认 $bgmMatchThresholdDefault',
      );
      return bgmMatchThresholdDefault;
    }
    return raw;
  }

  /// [B1] 三路相似度打分 (原题/中文名/清洗名 vs 候选名, 取最大) — 纯函数,
  /// 相似度实现经参数注入 (生产传 SkipTimeService.similarity, 测试可注入
  /// 替身); 值域 [0.0, 1.0]。
  static double bgmMatchScore({
    required String title,
    required String nameCn,
    required String cleanTitle,
    required String candidateName,
    required double Function(String, String) similarity,
  }) {
    var best = 0.0;
    for (final a in [title, nameCn, cleanTitle]) {
      final s = similarity(a, candidateName);
      if (s > best) best = s;
    }
    return best;
  }

  /// 自动匹配裁决结果 (B1): best/bestScore 供展示与关联; auto = 达阈值
  /// 且无歧义 (候选 ≥2 时要求分差 ≥ margin); ambiguous = 分差不足, 进
  /// 手动确认队列。candidates 为空 → best null / auto false。
  static BgmMatchDecision decideBgmMatch({
    required List<BgmWebSubject> candidates,
    required List<double> scores,
    required double threshold,
  }) {
    BgmWebSubject? best;
    var bestScore = 0.0;
    var runnerUp = 0.0;
    for (var i = 0; i < candidates.length && i < scores.length; i++) {
      final s = scores[i];
      if (s > bestScore) {
        runnerUp = bestScore;
        bestScore = s;
        best = candidates[i];
      } else if (s > runnerUp) {
        runnerUp = s;
      }
    }
    final passThreshold = best != null && bestScore >= threshold; // 含等号
    final ambiguous =
        best != null &&
        candidates.length >= 2 &&
        (bestScore - runnerUp) < bgmMatchAmbiguityMargin;
    return BgmMatchDecision(
      best: best,
      bestScore: bestScore,
      runnerUpScore: runnerUp,
      auto: passThreshold && !ambiguous,
      ambiguous: ambiguous,
    );
  }

  /// [my新增] 搜索关键词变体派生 — 源站命名多样 (纯名 / 标签 ～副标题～ /
  /// 带量词集数), 单关键词命中实测约五成。派生序: 原始全名 (search 内部
  /// 自带尾数字清洗) → 命名清洗 (剥量词集数标记) → 首个 ～ 前段 (去副
  /// 标题尾, 常命中主条目) → 首个 ～ 后段 (副标题, 部分条目以副标题命名)。
  /// 去重保序, 每项 ≥2 字。
  static List<String> searchKeywordVariants(String rawTitle) {
    final raw = rawTitle.trim();
    final variants = <String>[];
    void add(String k) {
      final v = k.trim();
      if (v.length >= 2 && !variants.contains(v)) variants.add(v);
    }

    add(raw);
    add(SeriesDetector.namingName(raw));
    for (final sep in const ['～', '〜', '~']) {
      final idx = raw.indexOf(sep);
      if (idx > 0) {
        add(raw.substring(0, idx));
        add(
          raw
              .substring(idx + sep.length)
              .replaceAll(RegExp('[～〜~]'), '')
              .trim(),
        );
        break;
      }
    }
    return variants;
  }

  /// [my新增] 多变体合并搜索 — 逐变体取页解析, 候选按 subject id 去重
  /// 合并 (覆盖面优先), 全部空结果返回空表。单次收藏流程最多 3 次取页
  /// (~3s/次, webview 通道串行), 供收藏流候选弹窗使用。
  static Future<List<BgmWebSubject>> searchWithVariants(String rawTitle) async {
    final merged = <int, BgmWebSubject>{};
    for (final kw in searchKeywordVariants(rawTitle)) {
      try {
        for (final c in await search(kw)) {
          merged[c.id] = c;
        }
      } catch (e) {
        KazumiLogger().w('BgmWeb: variant search failed "$kw"', error: e);
      }
    }
    return merged.values.toList();
  }

  static Future<List<BgmWebSubject>> search(
    String keyword, {
    String? cookieOverride,
  }) async {
    keyword = cleanSearchTitle(keyword);
    final encoded = Uri.encodeComponent(keyword);
    final url = 'https://bgm.tv/subject_search/$encoded?cat=2';
    String html;
    if (webviewFetchSupported) {
      try {
        html = await WebviewPageFetchService.instance.fetchHtml(url);
        KazumiLogger().i('BgmWeb: webview fetch ok -> ${html.length}B');
      } catch (e) {
        KazumiLogger().w('BgmWeb: webview fetch FAILED $url', error: e);
        rethrow;
      }
    } else {
      final cookie = cookieOverride ?? _cookie;
      if (cookie.isEmpty) {
        throw Exception('bgm 网页 cookie 未配置 (设置→里番收藏→bgm 关联设置)');
      }
      final rs = await _curlRequest(
        'GET',
        url,
        cookie: cookie,
        followRedirects: true,
      );
      html = rs.body;
    }

    KazumiLogger().i(
      'BgmWeb: parse ${html.length}B, containsItem=${html.contains('id="item_')}, containsLi=${html.contains('<li')}',
    );
    // 单结果重定向: 最终落在条目页 (无 item 块, 有 nameSingle)
    if (!html.contains('id="item_')) {
      final single = RegExp(
        r'class="nameSingle"[^>]*>.*?href="/subject/(\d+)"',
        dotAll: true,
      ).firstMatch(html);
      if (single != null) {
        final name =
            RegExp(r'<h1[^>]*title="([^"]*)"').firstMatch(html)?.group(1) ??
            RegExp(r'<h1[^>]*>([^<]+)</h1>').firstMatch(html)?.group(1) ??
            '';
        return [BgmWebSubject(id: int.parse(single.group(1)!), name: name)];
      }
      return const [];
    }

    // 多结果: 逐个 item 块解析
    final out = <BgmWebSubject>[];
    final itemSpans = RegExp(r'<li id="item_(\d+)"').allMatches(html).toList();
    for (var i = 0; i < itemSpans.length; i++) {
      final start = itemSpans[i].end;
      final end = i + 1 < itemSpans.length
          ? itemSpans[i + 1].start
          : html.length;
      final block = html.substring(start, end);
      final id = int.parse(itemSpans[i].group(1)!);
      // [my修复] 标题提取适配真实标记 (2026-11 实测 bgm 搜索结果块:
      // 封面锚点无文字 + <a href class="l">标题</a>, 无 title 属性也无
      // h3 — 原两种形状都不匹配, 全部条目被空标题丢弃 → 恒 0 条,
      // 搜索线自上线从未真正工作过)
      var title = '';
      for (final a in RegExp(
        r'<a[^>]*href="/subject/\d+"[^>]*>([^<]{2,120})</a>',
      ).allMatches(block)) {
        final t = a.group(1)!.trim();
        if (t.isNotEmpty) {
          title = t;
          break;
        }
      }
      if (title.isEmpty) {
        title =
            RegExp(
              r'<a[^>]*href="/subject/\d+"[^>]*title="([^"]*)"',
            ).firstMatch(block)?.group(1) ??
            RegExp(
              r'<h3[^>]*>\s*<a[^>]*>([^<]+)</a>',
            ).firstMatch(block)?.group(1) ??
            '';
      }
      if (title.trim().isEmpty) continue;
      out.add(BgmWebSubject(id: id, name: title.trim()));
    }
    return out;
  }

  /// [my新增] webview 删除 bgm 收藏 — bgm 官方 API 无删除端点 (实测
  /// DELETE 405/404), 网页端删除 = GET /subject/{id}/remove?gh={formhash}
  /// (eraseSubjectCollect JS 复刻; GET 不触发指纹墙)。gh 从条目页
  /// interest/update?gh= 参数提取。返回是否成功。
  static Future<bool> removeSubjectCollectWeb(int subjectId) async {
    try {
      final html = await WebviewPageFetchService.instance.fetchHtml(
        'https://bgm.tv/subject/$subjectId',
      );
      final gh =
          RegExp(
            r'interest/update\?gh=([0-9a-f]+)',
          ).firstMatch(html)?.group(1) ??
          RegExp(
            r'name="formhash"[^>]*value="([0-9a-f]+)"',
          ).firstMatch(html)?.group(1);
      if (gh == null || gh.isEmpty) {
        KazumiLogger().w('BgmRemove: gh 提取失败 (subject $subjectId)');
        return false;
      }
      final after = await WebviewPageFetchService.instance.fetchHtml(
        'https://bgm.tv/subject/$subjectId/remove?gh=$gh',
      );
      // 校验: 已收藏态的收藏框含"修改"内联窗链接; 移除后消失
      final stillCollected =
          after.contains('#TB_inline') && after.contains('修改');
      KazumiLogger().i(
        'BgmRemove: subject $subjectId remove done, stillCollected=$stillCollected',
      );
      return !stillCollected;
    } catch (e) {
      KazumiLogger().w('BgmRemove: remove failed', error: e);
      return false;
    }
  }

  // —— 登录凭据工具 ——

  /// [my新增 20261206] 从 cookie 串提取 chii_auth 的有效值（不存在或
  /// deleted → null）。cookie 串形态与 WebView2 getCookies 输出一致
  /// （`name=value; name=value`）。
  ///
  /// 自 BgmLoginWebviewPage 移入服务层：登录页的自动抓取判定与“bgm 网页
  /// 登录”页的状态展示共用同一实现。
  static String? chiiAuthValue(String cookies) {
    for (final part in cookies.split(';')) {
      final seg = part.trim();
      final eq = seg.indexOf('=');
      if (eq <= 0) continue;
      if (seg.substring(0, eq).trim() != 'chii_auth') continue;
      final value = seg.substring(eq + 1).trim();
      if (value.isEmpty || value == 'deleted') return null;
      return value;
    }
    return null;
  }

  /// [my新增 20261206] 是否应当自动抓取：当前 chii_auth 存在且与进入登录
  /// 页时的基线不同（= 用户真的重新登录过）。
  ///
  /// 只判断“存在”会让残留的失效旧凭据触发误判：登录页一闪即退、存回的
  /// 仍是旧 cookie（2026-12-06 实测）。
  static bool shouldAutoCaptureChiiAuth({
    required String? baseline,
    required String cookies,
  }) {
    final current = chiiAuthValue(cookies);
    return current != null && current != baseline;
  }

  // —— 里番 bgm 关联映射 (JSON 持久: 收藏键 → 元数据 + ts; 墓碑键分离) ——
  //
  // [my重构 A3 20261209] 方案C独立同步通道的数据模型升级:
  // - 条目值带 ts (写入毫秒, A1.1 单调化); 解除写墓碑键 (adultBgmMapTombstones),
  //   删除跨设备传播的唯一依据;
  // - 写入顺序硬性 (A3.1, Hive 多键写不原子): 删除先墓碑后删条目 / 重关联
  //   先条目后清墓碑, 各自 flush — 中途崩溃最坏一半状态在下次合并后收敛;
  // - 读取侧墓碑守卫 (A3.4): 删除态 ⇔ tombstoneTs >= entryTs (旧数据按 0),
  //   旧墓碑不得屏蔽 ts 更新的新关联;
  // - 变更事件分源 (A3.3): localUserChange 唤醒同步推送 / remoteApplied 只刷
  //   UI — 同步服务只订阅前者 (防同步回声)。

  /// 本地时间戳来源 (A1.1 测试注入缝; 生产 = 墙钟毫秒)。
  static int Function() assocNowMillis = () =>
      DateTime.now().millisecondsSinceEpoch;

  static Map<String, Map<String, dynamic>>? _rawMapCache;
  static Map<String, int>? _tombstonesCache;
  static AdultBgmAssocWatermark _assocWatermark = AdultBgmAssocWatermark();

  /// [A3.3] 关联变更事件 (广播流): 同步服务订阅 localUserChange 防抖推送;
  /// remoteApplied 由 applyMerged 发, 只允许刷 UI/缓存, 禁止触发推送。
  static final StreamController<AdultBgmAssocChangeEvent> _assocChanges =
      StreamController<AdultBgmAssocChangeEvent>.broadcast();
  static Stream<AdultBgmAssocChangeEvent> get assocChanges =>
      _assocChanges.stream;

  /// [A4.3] 本地变更序号 — 每次本地用户操作 +1; 同步服务在同步前后比对,
  /// 同步期间有新变更则补推一轮 (不丢变更)。
  static int _assocLocalEpoch = 0;
  static int get assocLocalEpoch => _assocLocalEpoch;

  /// [A3.3] 本地用户变更通知: epoch +1 并发 localUserChange 事件。
  static void _notifyLocalAssocChange(String key) {
    _assocLocalEpoch++;
    _assocChanges.add(
      AdultBgmAssocChangeEvent(key, AdultBgmAssocChangeSource.localUserChange),
    );
  }

  /// 原始映射 (未过滤, 与存储一致) — 内部写入/合并 diff 用。
  static Map<String, Map<String, dynamic>> _loadRawMap() {
    if (_rawMapCache != null) return _rawMapCache!;
    final raw = GStorage.getSetting(SettingsKeys.adultBgmMap).trim();
    final parsed = <String, Map<String, dynamic>>{};
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (v is Map) parsed[k.toString()] = Map<String, dynamic>.from(v);
          });
        }
      } catch (_) {}
    }
    _rawMapCache = parsed;
    // 高水位重建 (进程重启后由本地已合并状态恢复, A1.1)
    _assocWatermark.observeAll(entries: parsed, tombstones: loadTombstones());
    return _rawMapCache!;
  }

  /// 存活关联视图 — 读取侧墓碑守卫 (A3.4): `t >= e` 的键剔除 (条目可能因
  /// A3.1 崩溃半态暂存于 map, 但语义已删除)。各消费方 (弹窗/管理页/去重/
  /// 反查) 统一经此, 不直查原始存储。
  static Map<String, Map<String, dynamic>> loadMap() {
    final raw = _loadRawMap();
    final tombstones = loadTombstones();
    final live = <String, Map<String, dynamic>>{};
    for (final e in raw.entries) {
      final t = tombstones[e.key];
      if (t != null && t >= adultBgmAssocTsOf(e.value)) continue;
      live[e.key] = e.value;
    }
    return live;
  }

  /// 本机墓碑 ({收藏键: 解除时刻 ms})。
  static Map<String, int> loadTombstones() {
    if (_tombstonesCache != null) return _tombstonesCache!;
    final raw = GStorage.getSetting(SettingsKeys.adultBgmMapTombstones).trim();
    final parsed = <String, int>{};
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            final ts = (v as num?)?.toInt();
            if (ts != null) parsed[k.toString()] = ts;
          });
        }
      } catch (_) {}
    }
    return _tombstonesCache = parsed;
  }

  static Future<void> saveMap() {
    _rawMapCache ??= {};
    return GStorage.putSetting(
      SettingsKeys.adultBgmMap,
      jsonEncode(_rawMapCache),
    );
  }

  static Future<void> saveTombstones() {
    _tombstonesCache ??= {};
    return GStorage.putSetting(
      SettingsKeys.adultBgmMapTombstones,
      jsonEncode(_tombstonesCache),
    );
  }

  /// [A3.4] 删除态判定: `tombstoneTs >= entryTs` (旧数据/缺 ts 按 0 —
  /// 墓碑时间必然 > 0, 旧条目遇墓碑判删)。
  static bool _isDeletedByTombstone(String key, int entryTs) {
    final t = loadTombstones()[key];
    return t != null && t >= entryTs;
  }

  /// [A1.1] 单调化时间戳 — 高水位含本地条目/墓碑 + 已合并远端 (见
  /// AdultBgmAssocWatermark), 与同步串行化 (A4.3 single-flight) 配合。
  static int _nextMonotonicTs(String key) =>
      _assocWatermark.nextTs(key, nowMillis: assocNowMillis());

  /// 关联一条收藏 (键 = CollectedBangumi.key)
  /// [my新增·问题3] 可选 srcTitle = 源搜索界面的原始名字 (方案 A 按
  /// 名回源检索的前置数据, 关联后条目显示名已换成 bgm 名, 跨站名差大)。
  /// 纯预留: 已关联管理页/合并逻辑不读; 旧条目缺省读 '' 兼容。
  /// [my新增] 双写: 映射值同步落到存活收藏条目身上 (bgmAssoc 字段,
  /// 随 WebDAV 快照/重收藏/换设备走), 读取侧 assocFor 双源兜底。
  /// [my修改 A3] 值带单调 ts; 写入顺序 = 先条目后清墓碑 (A3.1); 触发
  /// localUserChange 事件。
  static Future<void> associate(
    String collectKey, {
    required int bgmId,
    required String nameCn,
    required String name,
    required double score,
    required String coverUrl,
    String srcTitle = '',
  }) async {
    final m = _loadRawMap();
    final ts = _nextMonotonicTs(collectKey);
    final value = {
      'bgmId': bgmId,
      'nameCn': nameCn,
      'name': name,
      'score': score,
      'coverUrl': coverUrl,
      'srcTitle': srcTitle,
      'ts': ts,
    };
    // A3.1: 先写新条目 (落盘) → 再清墓碑。中途崩溃最坏 = 新条目 + 旧墓碑
    // 并存 → e > t 条目保留、墓碑被丢弃, 语义正确。
    m[collectKey] = value;
    _assocWatermark.observe(collectKey, ts);
    await saveMap();
    await GStorage.flushSettings();
    final tombstones = loadTombstones();
    if (tombstones.containsKey(collectKey)) {
      tombstones.remove(collectKey);
      await saveTombstones();
      await GStorage.flushSettings();
    }
    _syncEntryAssoc(collectKey, value);
    _notifyLocalAssocChange(collectKey);
  }

  /// [my修改 A3] 解除关联: 值带单调 ts 的墓碑; 写入顺序 = 先墓碑后删条目
  /// (A3.1, 中途崩溃最坏 = 条目与墓碑并存 → t >= e 判删除, 语义不丢)。
  static Future<void> removeAssociation(String collectKey) async {
    final tombstones = loadTombstones();
    final ts = _nextMonotonicTs(collectKey);
    tombstones[collectKey] = ts;
    _assocWatermark.observe(collectKey, ts);
    await saveTombstones();
    await GStorage.flushSettings();
    final m = _loadRawMap();
    if (m.containsKey(collectKey)) {
      m.remove(collectKey);
      await saveMap();
      await GStorage.flushSettings();
    }
    _syncEntryAssoc(collectKey, null);
    _notifyLocalAssocChange(collectKey);
  }

  /// [my新增] 关联元数据回填/清除到存活收藏条目 (键 id 可解析且条目
  /// 存在才生效, 孤儿键 no-op)。原地置字段 + putCollectible 落盘。
  static void _syncEntryAssoc(String collectKey, Map<String, dynamic>? assoc) {
    final id = int.tryParse(collectKey);
    if (id == null) return;
    final entry = GStorage.collectibles.get(id);
    if (entry == null) return;
    entry.bgmAssoc = assoc;
    GStorage.putCollectible(entry);
  }

  /// [my修改 A3.4] 关联双源读取 (条目自带元数据优先 → 改为双源择新):
  /// 两个来源各自过墓碑守卫 (`t >= candidateTs` 删), 存活者按 ts 择新
  /// (同 ts 条目字段优先, 兼容旧数据双写)。全被墓碑压过 → null。
  static Map<String, dynamic>? assocFor(CollectedBangumi entry) {
    final key = entry.bangumiItem.id.toString();
    Map<String, dynamic>? best;
    var bestTs = -1;
    final field = entry.bgmAssoc;
    if (field != null) {
      final ts = adultBgmAssocTsOf(field);
      if (!_isDeletedByTombstone(key, ts) && ts > bestTs) {
        best = field;
        bestTs = ts;
      }
    }
    final mapped = _loadRawMap()[key];
    if (mapped != null) {
      final ts = adultBgmAssocTsOf(mapped);
      if (!_isDeletedByTombstone(key, ts) && ts > bestTs) {
        best = mapped;
        bestTs = ts;
      }
    }
    return best;
  }

  /// [my新增] bgm id 反查里番区存活收藏的哈希 id (条目自带 bgmAssoc
  /// 优先, 回退本机 map 键)。供详情页 (注入的真实 bgm id 条目) 把收藏
  /// 状态/操作路由回原条目。null = 无对应收藏。
  /// [my修改 A3.4] 逐键过墓碑守卫 (不按墓碑键集合直接排除)。
  static int? reverseCollectId(int bgmId) {
    final collectibles = GStorage.collectibles;
    for (final c in collectibles.values) {
      final assoc = c.bgmAssoc;
      if (assoc == null) continue;
      if (_isDeletedByTombstone(
        c.bangumiItem.id.toString(),
        adultBgmAssocTsOf(assoc),
      )) {
        continue;
      }
      if (mapBgmId(assoc) == bgmId) {
        return c.bangumiItem.id;
      }
    }
    for (final e in loadMap().entries) {
      if (mapBgmId(e.value) != bgmId) continue;
      final keyId = int.tryParse(e.key);
      if (keyId != null && collectibles.containsKey(keyId)) return keyId;
    }
    return null;
  }

  /// [A3.2] 合并落地 (幂等): 先与当前本地原始状态比较, 无差异完全跳过
  /// (不写 Hive、不动条目字段、零事件); 有差异则统一写两个设置键 → 一次
  /// flush → 再逐条同步条目字段 (此步失败可重入, 幂等)。
  /// 返回应用的变更数 (条目增/改/删 + 墓碑变化); 只发 remoteApplied 事件
  /// (绝不触发推送, A3.3)。
  static Future<int> applyMerged(AdultBgmAssocMergeResult merged) async {
    final rawEntries = _loadRawMap();
    final rawTombstones = loadTombstones();
    // diff: entries 增/删/改
    final changedKeys = <String>{};
    final allEntryKeys = <String>{...rawEntries.keys, ...merged.entries.keys};
    for (final key in allEntryKeys) {
      final raw = rawEntries[key];
      final target = merged.entries[key];
      if (target == null) {
        if (raw != null) changedKeys.add(key); // 删
      } else if (raw == null || !adultBgmAssocEntriesEqual(raw, target)) {
        changedKeys.add(key); // 增/改
      }
    }
    // diff: tombstones 增/改/删
    var tombstoneChanges = 0;
    final allTombKeys = <String>{
      ...rawTombstones.keys,
      ...merged.tombstones.keys,
    };
    for (final key in allTombKeys) {
      if (rawTombstones[key] != merged.tombstones[key]) tombstoneChanges++;
    }
    if (changedKeys.isEmpty && tombstoneChanges == 0) {
      return 0; // 幂等: 零写入零事件
    }
    // 统一写两个设置键 → 一次 flush (A3.2)
    _rawMapCache = Map<String, Map<String, dynamic>>.of(merged.entries);
    _tombstonesCache = Map<String, int>.of(merged.tombstones);
    // 高水位灌入已合并状态 (含远端值, A1.1)
    _assocWatermark.observeAll(
      entries: merged.entries,
      tombstones: merged.tombstones,
    );
    await saveMap();
    await saveTombstones();
    await GStorage.flushSettings();
    // 条目字段对齐: 删除态键清字段 (守卫: 仍为删除态且字段非空; 本地已
    // 重新关联则跳过, 防竞态误删), 存活变更键回填新值 (双源一致)。
    for (final key in merged.deletedKeys) {
      final id = int.tryParse(key);
      if (id == null) continue;
      final entry = GStorage.collectibles.get(id);
      if (entry == null) continue;
      final field = entry.bgmAssoc;
      if (field == null) continue;
      if (!_isDeletedByTombstone(key, adultBgmAssocTsOf(field))) continue;
      entry.bgmAssoc = null;
      await GStorage.putCollectible(entry);
    }
    for (final key in changedKeys) {
      if (merged.deletedKeys.contains(key)) continue;
      _syncEntryAssoc(key, merged.entries[key]);
    }
    // A3.3: 只发 remoteApplied — 刷 UI, 不触发推送
    for (final key in changedKeys) {
      _assocChanges.add(
        AdultBgmAssocChangeEvent(key, AdultBgmAssocChangeSource.remoteApplied),
      );
    }
    return changedKeys.length + tombstoneChanges;
  }

  /// [§10] 首次迁移前一次性本地备份: 原始 adultBgmMap 原值 →
  /// `adultBgmMap_pre_migration_<yyyyMMdd>.json` (应用支持目录, 仅本地)。
  /// 自限频: 仅当存在无 ts 旧条目 (尚未迁移) 且当日备份文件不存在时写;
  /// 失败不阻塞同步 (返回 null)。返回备份文件路径, 无动作返回 null。
  static Future<String?> backupRawMapForMigration({Directory? to}) async {
    try {
      final raw = _loadRawMap();
      final hasLegacy = raw.values.any((v) => adultBgmAssocTsOf(v) == 0);
      if (!hasLegacy) return null;
      final dir = to ?? await getApplicationSupportDirectory();
      final now = DateTime.now();
      final name =
          'adultBgmMap_pre_migration_${now.year}${_pad2(now.month)}${_pad2(now.day)}.json';
      final file = File('${dir.path}/$name');
      if (file.existsSync()) return null; // 当日已备份
      await file.writeAsString(jsonEncode(raw), flush: true);
      KazumiLogger().i('BgmAssoc: 迁移前备份完成 → ${file.path}');
      return file.path;
    } catch (e) {
      KazumiLogger().w('BgmAssoc: 迁移前备份失败 (不阻塞同步)', error: e);
      return null;
    }
  }

  static String _pad2(int v) => v.toString().padLeft(2, '0');

  /// [my重构] 映射条目字段读取收口 — 解除页/合并逻辑/同步寻址各处重复
  /// 的 '(v['x'] as T?)' 动态类型解析统一走这两个读法。
  static int? mapBgmId(Map<String, dynamic> v) => (v['bgmId'] as num?)?.toInt();

  /// 展示名: 中文名优先, 空则回退日文原名 (fallback 兜底占位)。
  static String mapName(Map<String, dynamic> v, {String fallback = ''}) =>
      ((v['nameCn'] as String?) ?? '').isNotEmpty
      ? v['nameCn'] as String
      : (v['name'] as String? ?? fallback);

  /// [my重构] 认证详情 → 关联入库收口 — 源直连收藏流/自动匹配/手动确认
  /// 三处调用点重复的字段拼装统一走此帮手。bgmId 显式传参 (与调用方的
  /// 判定值严格一致, 不依赖响应体回传 id)。
  static void associateFromInfo(
    String collectKey,
    int bgmId,
    BangumiItem info, {
    String srcTitle = '',
  }) {
    associate(
      collectKey,
      bgmId: bgmId,
      nameCn: info.nameCn,
      name: info.name,
      score: info.ratingScore,
      coverUrl: info.images['large'] ?? info.images['common'] ?? '',
      srcTitle: srcTitle,
    );
  }

  /// [my重构 A3 20261209] 系列升级换 id 的关联迁移收口 (原
  /// direct_collect_player 内联 map 搬运迁移; loadMap 改存活视图后内联
  /// 变更会丢, 故收口到服务层走标准语义): 旧键关联搬到新键 (同作品语义
  /// 等价), 继承序 = 新键已有关联 (收藏流已建/重放) 优先保留, 否则拾第
  /// 一个旧键。新键走 associate (单调 ts 双写 + 清墓碑), 旧键走
  /// removeAssociation (墓碑跨设备传播, 防旧键在合并中复活), 均发
  /// localUserChange 事件唤醒同步。
  static Future<void> rekeyAssociationsForUpgrade({
    required String newKey,
    required Iterable<String> staleKeys,
  }) async {
    final map = loadMap(); // 存活视图 (墓碑守卫后)
    final heir =
        map[newKey] ?? (staleKeys.isEmpty ? null : map[staleKeys.first]);
    var migrated = 0;
    for (final key in staleKeys) {
      if (key == newKey) continue;
      if (!map.containsKey(key)) continue;
      await removeAssociation(key);
      migrated++;
    }
    if (heir != null && !map.containsKey(newKey)) {
      final v = Map<String, dynamic>.of(heir);
      await associate(
        newKey,
        bgmId: mapBgmId(v) ?? 0,
        nameCn: (v['nameCn'] as String?) ?? '',
        name: (v['name'] as String?) ?? '',
        score: (v['score'] as num?)?.toDouble() ?? 0.0,
        coverUrl: (v['coverUrl'] as String?) ?? '',
        srcTitle: (v['srcTitle'] as String?) ?? '',
      );
    }
    if (migrated > 0) {
      KazumiLogger().i(
        'BgmAssoc: bgm association rekeyed -> $newKey ($migrated stale key(s) removed)',
      );
    }
  }

  /// [A3 测试缝] 重置关联内存态 (缓存/墓碑/高水位/epoch) — 模拟"重启"
  /// (A3.1 崩溃恢复测试重建内存高水位)。生产代码不调用。
  static void resetAssocStateForTest() {
    _rawMapCache = null;
    _tombstonesCache = null;
    _assocWatermark = AdultBgmAssocWatermark();
    _assocLocalEpoch = 0;
  }
}

/// curl 请求结果 (状态码 + set-cookie 列表 + 二进制体)
class _BgmCurlResponse {
  _BgmCurlResponse({
    required this.statusCode,
    required this.setCookies,
    required this.location,
    required this.body,
    required this.bytes,
  });

  final int statusCode;
  final List<String> setCookies;
  final String? location;
  final String body;
  final Uint8List bytes;
}
