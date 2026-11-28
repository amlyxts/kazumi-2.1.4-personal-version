// 验证码自动识别服务 (方案A: WebView 内自动填码的 OCR 后端)
// 渠道列表用户可自定义 (网络设置 → 验证码自动识别 → OCR 渠道管理)。
// 一个渠道一个块: 同网关多模型写在渠道的 models 列表里 (按顺序轮询),
// 不同网关才分开渠道。同步存储 JSON 示例 (F20 起 apiKey 不入同步键):
// [{"id":"ch_xxxxxxxx","name","apiBase","models":[{"model","maxTokens","thinkingDisabled"}]}]
// API Key 存本地键 captchaOcrChannelSecrets (按 channelId 索引, 永不上云)。
// 旧版扁平格式 (渠道级 model 字段) 兼容解析并按 apiBase+apiKey 自动归并。
// 未配置时使用内置种子模板 (key 为空, 静默跳过)。
// 测试器同款经验: 思考型模型必须关思考+大 max_tokens; 统一浏览器 UA 过 CF。
// 密钥只存本地设置, 不进版本控制。
// [my修复 F20 20261128] 渠道配置与 API Key 分离 (用户决定 2): 同步键只带
// 普通配置 + 稳定 channelId; Key 走本地 secrets 键。旧格式 (含 key) 首次
// 读取时幂等迁移 (补 id、key 搬本地、原字段清空); 新旧混用不丢渠道配置、
// 不泄露 key——旧构建读新格式 OCR 静默失败记日志 (渠道无 key 自然跳过)。
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:image/image.dart' as img;
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/utils/constants.dart';
import 'package:kazumi/services/storage/storage.dart';

/// 渠道内的单个模型配置
class OcrModelConfig {
  String model;
  int maxTokens;
  bool thinkingDisabled;

  OcrModelConfig({
    required this.model,
    this.maxTokens = 2048,
    this.thinkingDisabled = false,
  });

  factory OcrModelConfig.fromJson(dynamic json) {
    if (json is String) {
      return OcrModelConfig(model: json);
    }
    if (json is Map) {
      final map = Map<String, dynamic>.from(json);
      return OcrModelConfig(
        model: map['model']?.toString() ?? '',
        maxTokens: int.tryParse(map['maxTokens']?.toString() ?? '') ?? 2048,
        thinkingDisabled: map['thinkingDisabled'] == true,
      );
    }
    return OcrModelConfig(model: '');
  }

  Map<String, dynamic> toJson() => {
        'model': model,
        'maxTokens': maxTokens,
        'thinkingDisabled': thinkingDisabled,
      };

  bool get valid => model.isNotEmpty;
}

/// 单个 OCR 渠道 (一个网关一块, 内含多模型)
class OcrChannelConfig {
  /// [my修复 F20] 稳定渠道 id ('ch_' + 8 位 hex)：改名称/apiBase 不影响
  /// 本地 secrets 关联；首次创建/迁移时生成，此后不可变。
  String id;
  String name;
  String apiBase;
  String apiKey;
  List<OcrModelConfig> models;

  OcrChannelConfig({
    required this.id,
    required this.name,
    required this.apiBase,
    this.apiKey = '',
    required this.models,
  });

  factory OcrChannelConfig.fromJson(Map<String, dynamic> json) {
    final models = <OcrModelConfig>[];
    if (json['models'] is List) {
      models.addAll(
          (json['models'] as List).map(OcrModelConfig.fromJson));
    } else if (((json['model'] as String?) ?? '').isNotEmpty) {
      // 旧版扁平格式: 渠道级 model/maxTokens/thinkingDisabled
      models.add(OcrModelConfig(
        model: json['model'].toString(),
        maxTokens:
            int.tryParse(json['maxTokens']?.toString() ?? '') ?? 2048,
        thinkingDisabled: json['thinkingDisabled'] == true,
      ));
    }
    return OcrChannelConfig(
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? '',
      apiBase: json['apiBase']?.toString() ?? '',
      // [my修复 F20] 旧格式内联 key 兼容读取（loadChannels 迁移时搬走）
      apiKey: json['apiKey']?.toString() ?? '',
      models: models,
    );
  }

  /// 同步序列化（F20 起不含 apiKey——普通配置上云，Key 留本地 secrets 键）。
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'apiBase': apiBase,
        'models': [for (final m in models) m.toJson()],
      };

  bool get valid =>
      name.isNotEmpty && apiBase.isNotEmpty && models.isNotEmpty;

  String get modelNames => models.map((m) => m.model).join(' / ');
}

class CaptchaOcrService {
  CaptchaOcrService._();

  static final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 30),
    validateStatus: (s) => s != null && s < 400,
  ));

  static const _browserUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static const _prompt =
      '识别图中验证码, 验证码为4到6位字符, 仅由数字0-9和英文字母组成。只输出这些字符, 不要任何其他内容';

  /// [my新增] 按魔数识别图片 MIME — bgm 验证码是 GIF, 硬编码 image/png
  /// 会被视觉模型 API 400 拒收 (实测 open.bigmodel.cn)
  static String _mimeOf(Uint8List b) {
    if (b.length >= 3 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) {
      return 'image/gif';
    }
    if (b.length >= 2 && b[0] == 0x89 && b[1] == 0x50) return 'image/png';
    if (b.length >= 2 && b[0] == 0xFF && b[1] == 0xD8) return 'image/jpeg';
    return 'image/png';
  }

  /// 内置种子模板: 用户未自定义时的渠道列表 (key 为空, 填上即用)
  static List<OcrChannelConfig> defaultChannels() => [
        OcrChannelConfig(
          id: 'ch_5f2e91aa',
          name: 'bigmodel',
          apiBase: 'https://open.bigmodel.cn/api/paas/v4/chat/completions',
          models: [
            OcrModelConfig(
                model: 'glm-4.6v',
                maxTokens: 2048,
                thinkingDisabled: true),
            OcrModelConfig(model: 'glm-4v-flash', maxTokens: 1024),
          ],
        ),
        OcrChannelConfig(
          id: 'ch_9d3c07b1',
          name: 'doulor',
          apiBase: 'https://api.doulor.cn/v1/chat/completions',
          models: [OcrModelConfig(
              model: 'workbuddy-glm-5.3-flash',
              maxTokens: 2048,
              thinkingDisabled: true)],
        ),
      ];

  // ===== [my修复 F20 20261128] 渠道配置与 API Key 分离 =====

  static String newChannelId() {
    final random = Random.secure();
    return 'ch_${List.generate(4, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
  }

  /// 本地 secrets（按 channelId 索引，不经 WebDAV 永不上云）。
  static Map<String, String> loadSecrets() {
    final raw = GStorage.getSetting(SettingsKeys.captchaOcrChannelSecrets);
    final out = <String, String>{};
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (v != null) out[k.toString()] = v.toString();
          });
        }
      } catch (_) {}
    }
    return out;
  }

  static void _writeSecrets(Map<String, String> secrets) {
    GStorage.putSetting(
        SettingsKeys.captchaOcrChannelSecrets, jsonEncode(secrets));
  }

  static void setSecret(String channelId, String key) {
    final secrets = loadSecrets();
    if (key.isEmpty) {
      secrets.remove(channelId);
    } else {
      secrets[channelId] = key;
    }
    _writeSecrets(secrets);
  }

  static void removeSecret(String channelId) {
    final secrets = loadSecrets();
    if (secrets.remove(channelId) != null) {
      _writeSecrets(secrets);
    }
  }

  /// 持久化渠道列表（同步键只写普通配置，Key 按 channelId 落本地 secrets）。
  static void saveChannels(List<OcrChannelConfig> channels,
      {List<OcrChannelConfig>? previousChannels}) {
    GStorage.putSetting(SettingsKeys.captchaOcrChannels,
        jsonEncode([for (final c in channels) c.toJson()]));
    // 清掉被删除渠道的孤儿 secret
    final keptIds = channels.map((c) => c.id).toSet();
    if (previousChannels != null) {
      for (final old in previousChannels) {
        if (old.id.isNotEmpty && !keptIds.contains(old.id)) {
          removeSecret(old.id);
        }
      }
    }
    // 当前渠道 Key 写入/更新（空 key = 删除该条 secret）
    for (final c in channels) {
      if (c.id.isEmpty) continue;
      setSecret(c.id, c.apiKey);
    }
  }

  /// 迁移是否已执行（会话内标记；写回幂等，标记只为省重复 IO）。
  static bool _migrated = false;

  /// 读取渠道列表: 设置里的 JSON 优先, 未配置/解析失败回落种子模板。
  /// 兼容旧扁平格式, 并把同 apiBase+apiKey 的条目自动归并为一个渠道。
  /// [my修复 F20] 读取时按 channelId 从本地 secrets 拼回 key；旧格式
  /// （内联 key / 缺 id）首次读取时幂等迁移（补 id、key 搬本地、同步键
  /// 原字段清空）；重复执行 = no-op。
  static List<OcrChannelConfig> loadChannels() {
    final raw = GStorage.getSetting(SettingsKeys.captchaOcrChannels);
    if (raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw);
        if (list is List) {
          final secrets = loadSecrets();
          final parsed = [
            for (final item in list)
              if (item is Map)
                OcrChannelConfig.fromJson(Map<String, dynamic>.from(item)),
          ];
          var migratedInlineKey = false;
          for (final channel in parsed) {
            if (channel.id.isEmpty) {
              channel.id = newChannelId();
              migratedInlineKey = true;
            }
            // 旧格式内联 key → 搬入本地 secrets、原字段清空（幂等:
            // 新格式无内联 key 时 no-op）
            if (channel.apiKey.isNotEmpty) {
              secrets[channel.id] = channel.apiKey;
              channel.apiKey = '';
              migratedInlineKey = true;
            }
            // 按 channelId 拼回 key（新格式主路径）
            final secret = secrets[channel.id];
            if (secret != null) {
              channel.apiKey = secret;
            }
          }
          final merged = <OcrChannelConfig>[];
          for (final channel in parsed) {
            if (!channel.valid) continue;
            final existing = merged.indexWhere((c) =>
                c.apiBase == channel.apiBase && c.apiKey == channel.apiKey);
            if (existing >= 0) {
              merged[existing].models.addAll(channel.models);
            } else {
              merged.add(channel);
            }
          }
          final valid =
              merged.where((c) => c.models.isNotEmpty).toList();
          if (valid.isNotEmpty) {
            if (migratedInlineKey && !_migrated) {
              // 迁移写回：同步键清 key（saveChannels 会把空 key 的
              // secret 清掉——但此时 key 刚拼回，直接写同步键即可）
              GStorage.putSetting(
                  SettingsKeys.captchaOcrChannels,
                  jsonEncode([for (final c in valid) c.toJson()]));
              _writeSecrets(secrets);
              _migrated = true;
              KazumiLogger().i(
                  'CaptchaOcr: 渠道配置迁移完成 (key 移入本地 secrets, 同步键已剥离)');
            }
            return valid;
          }
        }
      } catch (e) {
        KazumiLogger().w('CaptchaOcr: 渠道配置解析失败, 使用默认模板: $e');
      }
    }
    return defaultChannels();
  }

  /// 用户开关 (默认开); 所有渠道都没配 key 时视为功能不可用
  static bool get enabled =>
      !kDisableCaptchaOcr && GStorage.getSetting(SettingsKeys.captchaOcrEnable);

  static bool get configured =>
      loadChannels().any((c) => c.apiKey.isNotEmpty);

  /// 是否应自动尝试 (开关开 且 已配置至少一个渠道)
  static bool get autoEnabled => enabled && configured;

  /// 上次成功渠道名 (会话内记忆): 优先重试上次成功的渠道,
  /// 省去不稳定渠道逐个超时等待; 渠道被删除后自然失效
  static String? _lastSuccessChannelName;

  /// 识别验证码图片, 返回 4 位字母数字码; 全渠道失败返回 null。
  /// 渠道按列表顺序 (粘性优先), 渠道内模型按配置顺序轮询。
  static Future<String?> solve(Uint8List imageBytes) async {
    var mime = _mimeOf(imageBytes);
    var bytes = imageBytes;
    if (mime == 'image/gif') {
      // GLM-4V 等视觉模型不收 GIF (400): 首帧转 PNG
      try {
        final decoded = img.decodeImage(imageBytes);
        if (decoded != null) {
          bytes = Uint8List.fromList(img.encodePng(decoded));
          mime = 'image/png';
        }
      } catch (_) {}
    }
    final imgB64 = base64Encode(bytes);
    final channels = loadChannels()..removeWhere((c) => c.apiKey.isEmpty);
    final sticky = _lastSuccessChannelName;
    if (sticky != null) {
      final idx = channels.indexWhere((c) => c.name == sticky);
      if (idx > 0) {
        channels.insert(0, channels.removeAt(idx));
      }
    }
    for (final channel in channels) {
      for (final model in channel.models) {
        try {
          final code = _sanitize(
              await _request(channel, model, imgB64, mime)
                  .timeout(const Duration(seconds: 30)));
          if (code != null) {
            _lastSuccessChannelName = channel.name;
            return code;
          }
          KazumiLogger().w(
              'CaptchaOcr: ${channel.name}/${model.model} 结果位数异常, 换下一模型');
        } catch (e) {
          KazumiLogger()
              .w('CaptchaOcr: ${channel.name}/${model.model} 失败: $e');
        }
      }
    }
    return null;
  }

  static String? _sanitize(String raw) {
    final code = raw.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '');
    return (code.length >= 4 && code.length <= 6) ? code : null;
  }

  static Future<String> _request(OcrChannelConfig channel,
      OcrModelConfig model, String imgB64, String mime) async {
    final body = <String, dynamic>{
      'model': model.model,
      'max_tokens': model.maxTokens,
      'messages': [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': _prompt},
            {
              'type': 'image_url',
              'image_url': {'url': 'data:$mime;base64,$imgB64'},
            },
          ],
        },
      ],
    };
    if (model.thinkingDisabled) {
      body['thinking'] = {'type': 'disabled'};
    }
    final r = await _dio.post(
      channel.apiBase,
      options: Options(headers: {
        'Authorization': 'Bearer ${channel.apiKey}',
        'Content-Type': 'application/json',
        'User-Agent': _browserUa,
      }),
      data: body,
    );
    final d = r.data;
    if (d is Map && d['choices'] != null) {
      final content =
          (d['choices'][0]['message']['content'] as String?)?.trim() ?? '';
      if (content.isNotEmpty) return content;
    }
    throw Exception('OCR 响应无内容 (${model.model})');
  }
}
