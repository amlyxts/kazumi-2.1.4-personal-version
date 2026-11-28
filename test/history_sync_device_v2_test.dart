import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/bangumi/bangumi_tag.dart';
import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/modules/history/history_sync.dart';
import 'package:kazumi/services/storage/settings_keys.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/history_sync_service.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// [my修复 F2 20261128] 历史同步设备身份 V2 单测：
/// 1. V2 身份落在排除名单键 historyDeviceIdV2（每设备本地），一次生成终身复用；
/// 2. 旧键 historySyncDeviceId 不再被读写（保留旧值不动）；
/// 3. 事件流使用 V2 身份；
/// 4. bootstrapSequenceFromFiles 把本地序列计数抬到云端现存日志最大 seq。
void main() {
  late Directory directory;
  late PathProviderPlatform originalPaths;
  late HistorySyncService service;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_histv2_test_');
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
      SettingsKeys.historyDeviceIdV2,
      SettingsKeys.historySyncDeviceId,
      SettingsKeys.historySyncSequence,
    ]);
    final appDir = await directory.createTemp('app-');
    service = HistorySyncService.forTesting(appDir);
  });

  test('V2 身份首次生成且稳定复用，旧键不动', () async {
    // 模拟旧版本遗留的共享身份值：必须原样保留。
    await GStorage.putSetting(SettingsKeys.historySyncDeviceId, 'legacy-shared-id');

    final first = await service.getDeviceId();
    final second = await service.getDeviceId();

    expect(first, second);
    expect(first, isNot('legacy-shared-id'));
    expect(GStorage.getSetting(SettingsKeys.historyDeviceIdV2), first);
    // 旧键值保留不删（旧构建回滚锚点）
    expect(GStorage.getSetting(SettingsKeys.historySyncDeviceId),
        'legacy-shared-id');
    // V2 键必须在云同步排除名单（每设备本地）
    expect(SettingsKeys.settingsSyncExcluded.contains('historyDeviceIdV2'),
        isTrue);
    expect(SettingsKeys.settingsSyncExcluded.contains('historySyncSequence'),
        isTrue);
    // 且已注册（排除名单只对注册键生效）
    expect(SettingsKeys.byName('historyDeviceIdV2'), isNotNull);
  });

  test('事件流使用 V2 身份', () async {
    final deviceId = await service.getDeviceId();
    final history = _fakeHistory();
    await service.appendUpsertProgress(
      history: history,
      episode: 1,
      road: 1,
      progressMs: 1000,
    );
    final logFile = await service.localChangeLogFile();
    final lines = (await logFile.readAsString())
        .split('\n')
        .where((line) => line.isNotEmpty)
        .toList();
    expect(lines, isNotEmpty);
    for (final line in lines) {
      final event = HistorySyncEvent.fromJson(
        Map<String, dynamic>.from(jsonDecode(line) as Map),
      );
      expect(event.deviceId, deviceId,
          reason: '事件必须以 V2 身份发布（而非旧共享键值）');
    }
  });

  test('bootstrapSequenceFromFiles 抬升本地序列计数到云端最大 seq', () async {
    final cloudDir = await directory.createTemp('cloud-');
    final cloudLog = File(
        '${cloudDir.path}${Platform.pathSeparator}legacy-id.jsonl');
    await cloudLog.writeAsString(
      [
        jsonEncode({'deviceId': 'legacy-id', 'seq': 42, 'op': 'noop'}),
        jsonEncode({'deviceId': 'legacy-id', 'seq': 17, 'op': 'noop'}),
        'not-a-json-line',
      ].join('\n'),
      flush: true,
    );
    await GStorage.putSetting(SettingsKeys.historySyncSequence, 3);

    await service.bootstrapSequenceFromFiles([cloudLog]);

    expect(GStorage.getSetting(SettingsKeys.historySyncSequence), 42);
    // 幂等：已有更大计数时不回退
    await service.bootstrapSequenceFromFiles([cloudLog]);
    expect(GStorage.getSetting(SettingsKeys.historySyncSequence), 42);
  });

  test('V2 身份与旧身份的事件合并互不覆盖（并集语义）', () async {
    final merged = HistorySyncMerger.merge(
      snapshot: HistorySyncSnapshot.empty(),
      events: [
        ..._upsertPair(
          deviceId: 'legacy-shared-id',
          seq: 5,
          updatedAt: 1000,
          episode: 1,
          road: 1,
          progressMs: 10 * 1000,
        ),
        ..._upsertPair(
          deviceId: 'new-v2-id',
          seq: 1,
          updatedAt: 2000,
          episode: 2,
          road: 1,
          progressMs: 20 * 1000,
        ),
      ],
    );
    final history = merged.histories.single;
    expect(history.lastWatchEpisode, 2);
    expect(history.progresses.length, 2);
  });
}

List<HistorySyncEvent> _upsertPair({
  required String deviceId,
  required int seq,
  required int updatedAt,
  required int episode,
  required int road,
  required int progressMs,
}) {
  final history = _fakeHistory();
  return [
    HistorySyncEvent.upsertProgress(
      deviceId: deviceId,
      seq: seq,
      history: history,
      episode: episode,
      road: road,
      progressMs: progressMs,
      updatedAt: updatedAt,
    ),
    HistorySyncEvent.upsertWatchState(
      deviceId: deviceId,
      seq: seq + 1,
      history: history,
      episode: episode,
      updatedAt: updatedAt,
    ),
  ];
}

History _fakeHistory() {
  return History(
    _fakeBangumiItem(),
    1,
    'test',
    DateTime.fromMillisecondsSinceEpoch(1000),
    'https://example.com/1',
    'EP1',
  );
}

// 最小可用 BangumiItem（与 history_sync_test.dart 同构）。
BangumiItem _fakeBangumiItem() {
  return BangumiItem(
    id: 1,
    type: 2,
    name: 'subject 1',
    nameCn: '条目 1',
    summary: '',
    airDate: '2026-01-01',
    airWeekday: 4,
    rank: 0,
    images: const {
      'large': '',
      'common': '',
      'medium': '',
      'small': '',
      'grid': '',
    },
    tags: const <BangumiTag>[],
    alias: const [],
    ratingScore: 0,
    votes: 0,
    votesCount: const [],
    info: '',
  );
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.basePath);
  final String basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}
