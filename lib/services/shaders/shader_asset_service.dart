import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart' show rootBundle, AssetManifest;
import 'package:kazumi/services/logging/logger.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

class ShaderAssetService {
  late Directory shadersDirectory;

  Future<void> copyShadersToExternalDirectory() async {
    final assetManifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    final assets = assetManifest.listAssets();
    final directory = await getApplicationSupportDirectory();
    shadersDirectory = Directory(path.join(directory.path, 'anime_shaders'));

    if (!await shadersDirectory.exists()) {
      await shadersDirectory.create(recursive: true);
      KazumiLogger()
          .i('ShaderManager: Create GLSL Shader: ${shadersDirectory.path}');
    }

    final shaderFiles = assets.where((String asset) =>
        asset.startsWith('assets/shaders/') && asset.endsWith('.glsl'));

    int copiedFilesCount = 0;

    for (var filePath in shaderFiles) {
      final fileName = filePath.split('/').last;
      final targetFile = File(path.join(shadersDirectory.path, fileName));

      try {
        // [my修改 20261208] S5: 采用 upstream-2.4.8 (83b82e7b) 的字节比对,
        // 取代此前本地"长度比对"方案 — 同长不同内容的旧 shader (如本轮
        // Restore_CNN_VL 更换 compute 版) 也能正确覆盖; 目标不变:
        // assets 更新必须能到达用户机器。
        final data = await rootBundle.load(filePath);
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        if (await targetFile.exists()) {
          final existingBytes = await targetFile.readAsBytes();
          if (listEquals(existingBytes, bytes)) {
            KazumiLogger().i(
                'ShaderManager: GLSL Shader up-to-date, skip: ${targetFile.path}');
            continue;
          }
          KazumiLogger()
              .w('ShaderManager: GLSL Shader 更新覆盖: ${targetFile.path}');
        }
        await targetFile.writeAsBytes(bytes, flush: true);
        copiedFilesCount++;
        KazumiLogger().i('ShaderManager: Copy: ${targetFile.path}');
      } catch (e) {
        KazumiLogger().e('ShaderManager: Copy: ($filePath)', error: e);
      }
    }

    KazumiLogger().i(
        'ShaderManager: $copiedFilesCount GLSL files copied to ${shadersDirectory.path}');
  }
}
