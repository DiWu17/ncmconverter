/// NCM 解密器服务
/// 提供高层封装，支持 Isolate 池后台解密

import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../core/ncm_dump.dart';
import 'isolate_pool.dart';
import 'settings_service.dart';

/// 解密结果
class DecodeResult {
  final String inputPath;
  final String outputPath;
  final bool success;
  final String? errorMessage;

  DecodeResult({
    required this.inputPath,
    required this.outputPath,
    required this.success,
    this.errorMessage,
    this.skipped = false,
  });

  DecodeResult.skipped(this.inputPath)
    : outputPath = '',
      success = false,
      errorMessage = '已跳过（输出文件已存在）',
      skipped = true;

  final bool skipped;

  /// 从 DecodeTaskResult 转换
  factory DecodeResult.fromTaskResult(DecodeTaskResult result) {
    return DecodeResult(
      inputPath: result.inputPath,
      outputPath: result.outputPath,
      success: result.success,
      errorMessage: result.errorMessage,
    );
  }

  @override
  String toString() {
    if (success) {
      return 'DecodeResult(success: $inputPath -> $outputPath)';
    } else {
      return 'DecodeResult(failed: $inputPath, error: $errorMessage)';
    }
  }
}

/// 批量解密进度
class BatchDecodeProgress {
  final int total;
  final int completed;
  final int failed;
  final int skipped;
  final String? currentFile;

  BatchDecodeProgress({
    required this.total,
    required this.completed,
    required this.failed,
    this.skipped = 0,
    this.currentFile,
  });

  double get progress => total > 0 ? (completed + failed + skipped) / total : 0;
  bool get isComplete => completed + failed + skipped >= total;
}

/// NCM 解密器
class NcmDecoder {
  static final NcmDecoder _instance = NcmDecoder._();
  static NcmDecoder get instance => _instance;

  IsolatePool? _pool;
  bool _usePool = true; // 是否使用 Isolate 池

  NcmDecoder._();

  /// 预热 Isolate 池
  /// 建议在应用启动时调用
  Future<void> warmUp([int? count]) async {
    if (!_usePool) return;

    _pool ??= IsolatePool(maxSize: 32);
    await _pool!.warmUp(count);
  }

  /// 销毁 Isolate 池
  Future<void> dispose() async {
    await _pool?.dispose();
    _pool = null;
  }

  /// 解密单个文件（在后台 Isolate 执行）
  /// [useStreaming] 是否使用流式解密，默认 true（减少内存占用）
  /// [bufferSize] 缓冲区大小（字节），默认从设置读取
  /// [flushInterval] 刷新间隔（每 N 块刷新），默认从设置读取
  Future<DecodeResult> decodeFile(
    String inputPath,
    String outputDir, {
    bool useStreaming = true,
    int? bufferSize,
    int? flushInterval,
  }) async {
    // 从设置服务读取默认值
    final effectiveBufferSize = bufferSize ?? 262144; // 256KB 默认值
    final effectiveFlushInterval = flushInterval ?? 8;

    if (_usePool) {
      // 使用 Isolate 池
      _pool ??= IsolatePool(maxSize: 32);
      final result = await _pool!.runDecode(
        DecodeTask(
          inputPath,
          outputDir,
          useStreaming: useStreaming,
          bufferSize: effectiveBufferSize,
          flushInterval: effectiveFlushInterval,
        ),
      );
      return DecodeResult.fromTaskResult(result);
    } else {
      // 回退到 compute
      final result = await compute(_decodeInIsolate, [
        inputPath,
        outputDir,
        useStreaming.toString(),
        effectiveBufferSize.toString(),
        effectiveFlushInterval.toString(),
      ]);
      return result;
    }
  }

  static const _playableExtensions = {
    'mp3',
    'flac',
    'wav',
    'm4a',
    'aac',
    'ogg',
    'opus',
    'wma',
    'aif',
    'aiff',
    'alac',
    'ape',
    'm4b',
    'oga',
  };

  /// 扫描输入目录第一层的 NCM 和可直接移动的音频文件。
  Future<List<String>> scanAudioFiles(String directoryPath) async {
    final files = <String>[];
    try {
      await for (final entry in Directory(
        directoryPath,
      ).list(followLinks: false)) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        final dot = name.lastIndexOf('.');
        if (dot < 0) continue;
        final extension = name.substring(dot + 1).toLowerCase();
        if (extension == 'ncm' || _playableExtensions.contains(extension)) {
          files.add(entry.path);
        }
      }
    } on FileSystemException catch (e) {
      debugPrint('[扫描目录] $e');
    }
    return files;
  }

  Future<DecodeResult> _moveAudio(String inputPath, String outputDir) async {
    final source = File(inputPath);
    final name = source.uri.pathSegments.last;
    final target = File('$outputDir${Platform.pathSeparator}$name');
    if (await FileSystemEntity.type(target.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return DecodeResult.skipped(inputPath);
    }

    // 独占目标文件名，避免在检查与移动之间覆盖同名文件。
    try {
      await target.create(exclusive: true);
    } on PathExistsException {
      return DecodeResult.skipped(inputPath);
    }
    try {
      await source.rename(target.path);
    } on FileSystemException {
      // 跨卷时无法直接重命名，复制成功后才移除源文件。
      try {
        await source.copy(target.path);
      } catch (_) {
        if (await target.exists()) await target.delete();
        rethrow;
      }
      await source.delete();
    }
    return DecodeResult(
      inputPath: inputPath,
      outputPath: target.path,
      success: true,
    );
  }

  /// 批量解密 NCM 文件并移动可播放音频。
  /// 返回一个 Stream，可以监听进度和结果
  /// [concurrency] 参数指定并行解密的数量，默认为1（顺序执行）
  /// [bufferSize] 缓冲区大小（字节），默认从设置读取
  /// [flushInterval] 刷新间隔（每 N 块刷新），默认从设置读取
  Stream<BatchDecodeProgress> decodeDirectory({
    required String inputDir,
    required String outputDir,
    int concurrency = 1,
    int? bufferSize,
    int? flushInterval,
    void Function(List<String>)? onScan,
    void Function(DecodeResult)? onFileComplete,
  }) async* {
    final allFiles = await scanAudioFiles(inputDir);
    onScan?.call(allFiles);

    if (allFiles.isEmpty) {
      yield BatchDecodeProgress(total: 0, completed: 0, failed: 0);
      return;
    }

    // 过滤已转换的文件（检查输出目录是否已存在 .mp3 或 .flac）
    final files = <String>[];
    final playableFiles = <String>[];
    final skippedFiles = <String>[];
    for (final filePath in allFiles) {
      if (!filePath.toLowerCase().endsWith('.ncm')) {
        playableFiles.add(filePath);
        continue;
      }
      final fileName = filePath.split(RegExp(r'[/\\]')).last;
      final baseName = fileName.replaceAll(
        RegExp(r'\.ncm$', caseSensitive: false),
        '',
      );
      final outBase = outputDir.endsWith('/') || outputDir.endsWith('\\')
          ? outputDir
          : outputDir + Platform.pathSeparator;
      final mp3Exists = await File('${outBase}$baseName.mp3').exists();
      final flacExists = await File('${outBase}$baseName.flac').exists();
      if (mp3Exists || flacExists) {
        skippedFiles.add(filePath);
        debugPrint('[解密服务] 跳过已存在: $baseName');
      } else {
        files.add(filePath);
      }
    }

    var skippedCount = skippedFiles.length;
    if (skippedCount > 0) {
      debugPrint('[解密服务] 跳过 $skippedCount 个已转换文件');
    }

    // 通知调用方哪些文件被跳过
    for (final skippedPath in skippedFiles) {
      onFileComplete?.call(DecodeResult.skipped(skippedPath));
    }

    final total = allFiles.length;
    var completed = 0;
    var failed = 0;

    if (skippedCount == total) {
      yield BatchDecodeProgress(
        total: total,
        completed: 0,
        failed: 0,
        skipped: skippedCount,
      );
      return;
    }

    // 确保输出目录存在
    final outDir = Directory(outputDir);
    if (!await outDir.exists()) {
      await outDir.create(recursive: true);
    }

    // 限制并发数在合理范围内
    final effectiveConcurrency = concurrency.clamp(1, 32);
    debugPrint('[解密服务] 使用 $effectiveConcurrency 个并行任务');

    // 从设置服务读取缓冲区参数
    final effectiveBufferSize =
        bufferSize ?? SettingsService.instance.bufferSize;
    final effectiveFlushInterval =
        flushInterval ?? SettingsService.instance.flushInterval;
    debugPrint(
      '[解密服务] 缓冲区: ${effectiveBufferSize ~/ 1024}KB, 刷新间隔: 每 $effectiveFlushInterval 块',
    );

    // 预热 Isolate 池
    if (_usePool && files.isNotEmpty) {
      await warmUp(effectiveConcurrency.clamp(1, files.length));
    }

    // 使用 StreamController 来汇报进度
    final progressController = StreamController<BatchDecodeProgress>();

    Future<void> processBatch(
      List<String> paths,
      Future<DecodeResult> Function(String) process,
    ) async {
      var next = 0;
      Future<void> worker() async {
        while (next < paths.length) {
          final path = paths[next++];
          progressController.add(
            BatchDecodeProgress(
              total: total,
              completed: completed,
              failed: failed,
              skipped: skippedCount,
              currentFile: File(path).uri.pathSegments.last,
            ),
          );
          DecodeResult result;
          try {
            result = await process(path);
          } catch (e) {
            result = DecodeResult(
              inputPath: path,
              outputPath: '',
              success: false,
              errorMessage: e.toString(),
            );
          }
          if (result.skipped) {
            skippedCount++;
          } else if (result.success) {
            completed++;
          } else {
            failed++;
          }
          onFileComplete?.call(result);
        }
      }

      await Future.wait(
        List.generate(
          effectiveConcurrency.clamp(0, paths.length),
          (_) => worker(),
        ),
      );
    }

    () async {
      // 先完成解密，以免移动同名音频时与解密线程争用目标文件。
      await processBatch(
        files,
        (path) => decodeFile(
          path,
          outputDir,
          bufferSize: effectiveBufferSize,
          flushInterval: effectiveFlushInterval,
        ),
      );
      await processBatch(playableFiles, (path) => _moveAudio(path, outputDir));

      // 发送最终进度
      progressController.add(
        BatchDecodeProgress(
          total: total,
          completed: completed,
          failed: failed,
          skipped: skippedCount,
        ),
      );

      await progressController.close();
    }();

    // 转发进度事件
    await for (final progress in progressController.stream) {
      yield progress;
    }
  }

  /// 获取版本
  String getVersion() => '1.1.0';
}

/// Isolate 中执行的解密函数（用于回退模式）
Future<DecodeResult> _decodeInIsolate(List<String> args) async {
  final inputPath = args[0];
  final outputDir = args[1];
  final useStreaming = args.length > 2 ? args[2] == 'true' : true;
  final bufferSize = args.length > 3 ? int.tryParse(args[3]) ?? 262144 : 262144;
  final flushInterval = args.length > 4 ? int.tryParse(args[4]) ?? 8 : 8;

  final ncmDump = NcmDump();
  final (success, outputPath, errorMessage) = useStreaming
      ? await ncmDump.decodeStreaming(
          inputPath,
          outputDir,
          bufferSize: bufferSize,
          flushInterval: flushInterval,
        )
      : await ncmDump.decode(inputPath, outputDir);

  return DecodeResult(
    inputPath: inputPath,
    outputPath: outputPath,
    success: success,
    errorMessage: errorMessage,
  );
}
