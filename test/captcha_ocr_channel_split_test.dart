import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/services/plugin/captcha_ocr_service.dart';
import 'package:kazumi/services/storage/settings_keys.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// [my修复 F20 20261128] OCR 渠道配置与 API Key 分离单测（用户决定 2：
/// 普通配置同步、API Key 本地）：
/// 1. 旧格式迁移：内联 key 搬入本地 secrets、同步键剥离 apiKey、补发
///    channelId；重复执行幂等（id 不变、key 不丢）；
/// 2. 新格式（无 key + secrets 键）按 channelId 拼回；
/// 3. 无 key 渠道不视为已配置（solve 侧跳过）；
/// 4. saveChannels 剥离 key + 删除渠道清孤儿 secret；
/// 5. 新旧混用兼容：新格式同步键里永不含 apiKey 字段（旧构建读到只是
///    无 key 渠道，不崩、不泄露）。
void main() {
  late Directory directory;
  late PathProviderPlatform originalPaths;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_ocr_split_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPaths;
    await directory.delete(recursive: true);
  });

  setUp(() async {
    await GStorage.resetSettings([
      SettingsKeys.captchaOcrChannels,
      SettingsKeys.captchaOcrChannelSecrets,
    ]);
  });

  String rawChannels() =>
      GStorage.getSetting(SettingsKeys.captchaOcrChannels);
  Map<String, dynamic> secrets() {
    final raw =
        GStorage.getSetting(SettingsKeys.captchaOcrChannelSecrets);
    return raw.isEmpty ? {} : Map<String, dynamic>.from(jsonDecode(raw));
  }

  test('旧格式迁移：key 搬本地、同步键剥离、补 id，幂等', () async {
    // 旧格式: 无 id + 内联 apiKey
    await GStorage.putSetting(
        SettingsKeys.captchaOcrChannels,
        jsonEncode([
          {
            'name': 'legacy-a',
            'apiBase': 'https://gw.example.com/v1/chat/completions',
            'apiKey': 'sk-legacy-secret',
            'models': [
              {'model': 'vision-1', 'maxTokens': 2048}
            ],
          },
        ]));

    final channels = CaptchaOcrService.loadChannels();
    expect(channels, hasLength(1));
    final ch = channels.single;
    // 补发稳定 id
    expect(ch.id, startsWith('ch_'));
    expect(ch.id.length, 'ch_'.length + 8);
    // key 拼回可用
    expect(ch.apiKey, 'sk-legacy-secret');
    // 同步键已剥离 apiKey、带 id
    final syncRaw = rawChannels();
    expect(syncRaw, isNot(contains('sk-legacy-secret')));
    final syncList = jsonDecode(syncRaw) as List;
    expect((syncList.single as Map)['apiKey'], isNull);
    expect((syncList.single as Map)['id'], ch.id);
    // 本地 secrets 落地
    expect(secrets()[ch.id], 'sk-legacy-secret');

    // 幂等：再次读取 id 不变、key 不丢、不重复迁移
    final again = CaptchaOcrService.loadChannels();
    expect(again.single.id, ch.id);
    expect(again.single.apiKey, 'sk-legacy-secret');
  });

  test('新格式：按 channelId 从本地 secrets 拼回 key', () async {
    await GStorage.putSetting(
        SettingsKeys.captchaOcrChannels,
        jsonEncode([
          {
            'id': 'ch_aa11bb22',
            'name': 'modern',
            'apiBase': 'https://gw2.example.com/v1/chat/completions',
            'models': [
              {'model': 'vision-2'}
            ],
          },
        ]));
    // 同步键不含任何 key 字段
    expect(rawChannels(), isNot(contains('apiKey')));
    await GStorage.putSetting(SettingsKeys.captchaOcrChannelSecrets,
        jsonEncode({'ch_aa11bb22': 'sk-new-format'}));

    final channels = CaptchaOcrService.loadChannels();
    expect(channels.single.apiKey, 'sk-new-format');
    expect(CaptchaOcrService.configured, isTrue);
  });

  test('无 key 渠道不视为已配置（旧构建读新格式 = 静默跳过语义）', () async {
    await GStorage.putSetting(
        SettingsKeys.captchaOcrChannels,
        jsonEncode([
          {
            'id': 'ch_cc33dd44',
            'name': 'keyless',
            'apiBase': 'https://gw3.example.com/v1/chat/completions',
            'models': [
              {'model': 'vision-3'}
            ],
          },
        ]));

    final channels = CaptchaOcrService.loadChannels();
    expect(channels, hasLength(1));
    expect(channels.single.apiKey, isEmpty);
    expect(CaptchaOcrService.configured, isFalse);
  });

  test('saveChannels：同步键剥离 key + 删除渠道清孤儿 secret', () async {
    final keep = OcrChannelConfig(
      id: 'ch_11223344',
      name: 'keep',
      apiBase: 'https://gw4.example.com/v1/chat/completions',
      apiKey: 'sk-keep',
      models: [OcrModelConfig(model: 'vision-4')],
    );
    final drop = OcrChannelConfig(
      id: 'ch_55667788',
      name: 'drop',
      apiBase: 'https://gw5.example.com/v1/chat/completions',
      apiKey: 'sk-drop',
      models: [OcrModelConfig(model: 'vision-5')],
    );
    CaptchaOcrService.saveChannels([keep, drop]);

    expect(secrets()['ch_11223344'], 'sk-keep');
    expect(secrets()['ch_55667788'], 'sk-drop');
    expect(rawChannels(), isNot(contains('sk-keep')));
    expect(rawChannels(), isNot(contains('sk-drop')));

    // 删除 drop 渠道后孤儿 secret 清理
    CaptchaOcrService.saveChannels([keep], previousChannels: [keep, drop]);
    expect(secrets().containsKey('ch_55667788'), isFalse);
    expect(secrets()['ch_11223344'], 'sk-keep');
  });

  test('newChannelId：ch_ + 8 位 hex，全局唯一', () {
    final ids = {for (var i = 0; i < 200; i++) CaptchaOcrService.newChannelId()};
    expect(ids, hasLength(200));
    for (final id in ids) {
      expect(id, matches(RegExp(r'^ch_[0-9a-f]{8}$')));
    }
  });
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
