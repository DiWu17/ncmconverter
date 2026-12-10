import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncmpp_flutter/src/services/ncm_decoder.dart';
import 'package:ncmpp_flutter/src/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('删除选项默认关闭，重新读取时记住勾选和取消勾选', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = SettingsService.instance;
    await settings.init();
    expect(settings.deleteSuccessfulNcm, isFalse);
    for (final value in [true, false]) {
      await settings.setDeleteSuccessfulNcm(value);
      await (await SharedPreferences.getInstance()).reload();
      expect(settings.deleteSuccessfulNcm, value);
    }
  });

  test('混合目录移动音频，保留同名文件，并正确统计重复运行', () async {
    final root = await Directory.systemTemp.createTemp('ncm-batch-');
    addTearDown(() => root.delete(recursive: true));
    final output = await Directory.fromUri(root.uri.resolve('out/')).create();
    File input(String name) => File.fromUri(root.uri.resolve(name));
    File target(String name) => File.fromUri(output.uri.resolve(name));
    final audio = input('歌曲.FLAC');
    final bytes = [0, 1, 127, 255];
    await audio.writeAsBytes(bytes);
    await input('existing.mp3').writeAsString('source');
    await target('existing.mp3').writeAsString('target');
    await input('existing.NCM').create();
    await input('cover.jpg').create();
    final decoder = NcmDecoder.instance;

    Future<BatchDecodeProgress> run(String out) => decoder
        .decodeDirectory(inputDir: root.path, outputDir: out, concurrency: 2)
        .last;

    final mixed = await run(output.path);
    expect(
      [mixed.total, mixed.completed, mixed.failed, mixed.skipped],
      [3, 1, 0, 2],
    );
    expect(mixed.progress, 1);
    expect(await target('歌曲.FLAC').readAsBytes(), bytes);
    expect(await audio.exists(), isFalse);
    expect(await input('existing.mp3').readAsString(), 'source');
    expect(await target('existing.mp3').readAsString(), 'target');
    expect(await input('existing.NCM').exists(), isTrue);
    expect(await input('cover.jpg').exists(), isTrue);

    final repeated = await run(output.path);
    expect([repeated.total, repeated.skipped], [2, 2]);
    final sameDirectory = await run(root.path);
    expect([sameDirectory.total, sameDirectory.skipped], [2, 2]);
    expect(await input('existing.mp3').readAsString(), 'source');
  });

  test('移动部分失败时仍处理其余音频，清理未写入的目标文件', () async {
    final input = await Directory.systemTemp.createTemp('ncm-input-');
    addTearDown(() => input.delete(recursive: true));
    final output = Directory.fromUri(input.uri.resolve('out/'));
    final missing = File.fromUri(input.uri.resolve('missing.wav'));
    final other = File.fromUri(input.uri.resolve('other.mp3'));
    await missing.create();
    await other.writeAsBytes([42]);

    final results = <DecodeResult>[];
    final progress = await NcmDecoder.instance
        .decodeDirectory(
          inputDir: input.path,
          outputDir: output.path,
          onScan: (_) => missing.deleteSync(),
          onFileComplete: results.add,
        )
        .last;
    expect([progress.completed, progress.failed, progress.skipped], [1, 1, 0]);
    expect(
      results.singleWhere((r) => r.inputPath == missing.path).success,
      isFalse,
    );
    expect(
      await File.fromUri(output.uri.resolve('missing.wav')).exists(),
      isFalse,
    );
    expect(await File.fromUri(output.uri.resolve('other.mp3')).readAsBytes(), [
      42,
    ]);
    expect(await other.exists(), isFalse);
  });
}
