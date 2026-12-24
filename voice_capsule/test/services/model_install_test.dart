import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/main.dart' show cleanUpOnSignal;
import 'package:voice_capsule/services/cancel_key_service.dart';
import 'package:voice_capsule/services/model_manager.dart';

const _z = EngineType.zipformer;
const _files = ['encoder-1.onnx', 'decoder-1.onnx', 'joiner-1.onnx', 'tokens.txt'];

/// 下载好的包就是 [archive]
class _Models extends ModelManager {
  File? archive;
  int vadDownloads = 0;

  @override
  Future<String> downloadVadModel(
      {ProgressCallback? onProgress,
      int maxRetries = 3,
      CancelToken? cancelToken}) async {
    vadDownloads++;
    return vadModelFilePath;
  }

  @override
  Future<String> downloadModelForEngine(EngineType engineType,
      {ProgressCallback? onProgress,
      int maxRetries = 3,
      CancelToken? cancelToken}) async {
    final path = '${ModelManager.dataHomeOverride}/nextalk/temp_zipformer.tar.bz2';
    archive!.copySync(path);
    return path;
  }
}

class _CustomUrl extends _Models {
  @override
  String getDownloadUrlForEngine(EngineType engineType) =>
      'http://127.0.0.1:1/x';
  @override
  Future<String> downloadModelForEngine(EngineType engineType,
      {ProgressCallback? onProgress,
      int maxRetries = 3,
      CancelToken? cancelToken}) async {
    final path = tempPathForEngine(engineType);
    archive!.copySync(path);
    return path;
  }
}

/// 解压模型：失败、取消或中途被结束时，已装好的模型仍可用，也不留下临时文件
void main() {
  late Directory dir, home, base;
  late _Models models;
  late String target;
  final top = ModelConfigs.zipformer.archiveTopDir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nextalk_install_');
    home = Directory('${dir.path}/home')..createSync();
    ModelManager.dataHomeOverride = home.path;
    // cleanUpOnSignal 会归还 Esc，不能碰真实的会话
    CancelKeyService.markerPathOverride = '${dir.path}/recording';
    CancelKeyService.gnomeEnabled = false;
    base = Directory('${home.path}/nextalk/models')..createSync(recursive: true);
    models = _Models();
    target = models.getModelPathForEngine(_z);
  });
  tearDown(() {
    ModelManager.dataHomeOverride = null;
    CancelKeyService.markerPathOverride = null;
    CancelKeyService.gnomeEnabled = true;
    ModelManager.tarCommand = 'tar';
    ModelManager.exiting = CancelToken();
    dir.deleteSync(recursive: true);
  });

  void write(String path, String text) =>
      (File(path)..createSync(recursive: true)).writeAsStringSync(text);

  Future<File> pack(String root, List<String> args) async {
    final archive = File('${dir.path}/${DateTime.now().microsecondsSinceEpoch}.tar.bz2');
    final result = await Process.run('tar', ['-cjPf', archive.path, '-C', root, ...args]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return archive;
  }

  Future<File> packModel({List<String> files = _files, String text = '新'}) {
    final root = Directory('${dir.path}/src')..createSync();
    for (final name in [...files, 'test_wavs/0.wav']) {
      write('${root.path}/$top/$name', text);
    }
    return pack(root.path, [top]);
  }

  void install([String text = '旧']) {
    for (final name in _files) {
      write('$target/$name', text);
    }
  }

  /// 目录里只有模型，没有临时目录
  void expectClean([List<String> names = const ['zipformer']]) => expect(
      base.listSync().map((f) => f.path.split('/').last).toSet(), names.toSet());

  void expectOldModel() {
    expect(models.isModelReadyForEngine(_z), isTrue);
    expect(File('$target/tokens.txt').readAsStringSync(), '旧');
    expectClean();
  }

  test('解压后去掉顶层目录，整个替换原来的模型', () async {
    install();
    write('$target/多余.onnx', '旧');
    await models.extractModelForEngine(_z, (await packModel()).path);
    expect(models.isModelReadyForEngine(_z), isTrue);
    expect(File('$target/tokens.txt').readAsStringSync(), '新');
    expect(File('$target/test_wavs/0.wav').existsSync(), isTrue);
    expect(File('$target/多余.onnx').existsSync(), isFalse);
    expectClean();
  });

  test('SenseVoice 换成 int8 包：不接着旧包续传，已装的旧模型不用重新下载', () async {
    const sense = EngineType.sensevoice;
    final config = ModelConfigs.sensevoice;
    expect(config.defaultUrl, contains('int8'));
    expect(config.sha256, hasLength(64));
    expect(models.tempPathForEngine(sense), endsWith('/temp_sensevoice_int8.tar.bz2'));
    expect(_CustomUrl().tempPathForEngine(sense), endsWith('/temp_sensevoice.tar.bz2'));
    final installed = models.getModelPathForEngine(sense);
    write('$installed/model.onnx', '旧');
    write('$installed/tokens.txt', '旧');
    expect(await models.ensureModelReadyForEngine(sense), ModelError.none);
    expect(File('$installed/model.onnx').readAsStringSync(), '旧');
  });

  test('自定义地址仍指向旧的 SenseVoice 包时照样能装，不核对校验值', () async {
    const sense = EngineType.sensevoice;
    const old = 'sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17';
    final root = '${dir.path}/old';
    write('$root/$old/model.onnx', '新');
    write('$root/$old/tokens.txt', '新');
    final custom = _CustomUrl()..archive = await pack(root, [old]);
    expect(await custom.ensureModelReadyForEngine(sense), ModelError.none);
    expect(custom.isModelReadyForEngine(sense), isTrue);
  });

  test('自定义地址的包没有顶层目录，或名字带 ./，也能用', () async {
    await packModel();
    for (final archive in [
      await pack('${dir.path}/src/$top', _files),
      await pack('${dir.path}/src', ['./$top']),
    ]) {
      if (Directory(target).existsSync()) {
        Directory(target).deleteSync(recursive: true);
      }
      await models.extractModelForEngine(_z, archive.path);
      expect(models.isModelReadyForEngine(_z), isTrue);
    }
  });

  test('包损坏或缺文件：原来的模型不变', () async {
    install();
    final whole = await packModel();
    final half = File('${dir.path}/half.tar.bz2')
      ..writeAsBytesSync(
          whole.readAsBytesSync().sublist(0, whole.lengthSync() ~/ 2));
    Directory('${dir.path}/src').deleteSync(recursive: true);
    final missing = await packModel(files: _files.sublist(1));
    for (final archive in [half, missing]) {
      await expectLater(models.extractModelForEngine(_z, archive.path),
          throwsFormatException);
      expectOldModel();
    }
  });

  test('包里的路径不能写到目录外面', () async {
    install();
    await packModel();
    final outside = Directory('${dir.path}/outside')..createSync();
    final evil = File('${dir.path}/evil.txt')..writeAsStringSync('坏');
    final link = '${dir.path}/src/$top/link';
    Link(link).createSync(outside.path);
    final crafted = [
      // 上级目录
      await pack('${dir.path}/src', ['--transform', 's,^evil,$top/../../../evil,', top, '-C', dir.path, 'evil.txt']),
      // 绝对路径
      await pack('${dir.path}/src', ['--transform', 's,^evil.txt,${outside.path}/evil,', top, '-C', dir.path, 'evil.txt']),
      // 先放一个指向外面的链接，再经过它写文件
      await pack('${dir.path}/src', ['--transform', 's,^evil.txt,$top/link/evil,', top, '-C', dir.path, 'evil.txt']),
      // 只有链接
      await pack('${dir.path}/src', [top]),
    ];
    evil.deleteSync();
    for (final (i, archive) in crafted.indexed) {
      try {
        await models.extractModelForEngine(_z, archive.path);
      } on FormatException catch (_) {}
      expect(outside.listSync(), isEmpty, reason: '第 $i 个包');
      expect(
          dir
              .listSync(recursive: true, followLinks: false)
              .whereType<File>()
              .where((f) =>
                  f.path.contains('evil') && !f.path.startsWith(target)),
          isEmpty,
          reason: '第 $i 个包');
      expect(
          Directory(target)
              .listSync(recursive: true, followLinks: false)
              .whereType<Link>(),
          isEmpty,
          reason: '第 $i 个包');
      expect(models.isModelReadyForEngine(_z), isTrue);
      expectClean();
    }
  });

  /// 代替 tar 的脚本：在目标目录写一些东西，再执行 [body]
  void fakeTar(String body) {
    final script = File('${dir.path}/tar')
      ..writeAsStringSync('#!/bin/bash\n'
          'while [ \$# -gt 0 ]; do [ "\$1" = -C ] && cd "\$2"; shift; done\n'
          'echo x > partial; echo \$\$ > ${dir.path}/pid\n$body\n');
    Process.runSync('chmod', ['+x', script.path]);
    ModelManager.tarCommand = script.path;
  }

  test('磁盘满：报磁盘空间不足，删除包和临时目录', () async {
    models.archive = await packModel();
    for (final (message, error) in [
      ('No space left on device', ModelError.diskSpaceError),
      ('Disk quota exceeded', ModelError.diskSpaceError),
      ('Permission denied', ModelError.permissionDenied),
      ('Unexpected EOF in archive', ModelError.extractionFailed),
    ]) {
      write('$target/tokens.txt', '不完整');
      fakeTar('echo "tar: x: Cannot write: $message" >&2; exit 2');
      expect(await _ensure(models), error, reason: message);
      expect(File('$target/tokens.txt').readAsStringSync(), '不完整');
      expectClean();
      expect(Directory('${home.path}/nextalk').listSync(), hasLength(1));
    }
  });

  test('解压中取消：结束 tar，删除临时目录，保留包下次接着用', () async {
    models.archive = await packModel();
    fakeTar('exec sleep 30');
    final token = CancelToken();
    final result = _ensure(models, token);
    final pidFile = File('${dir.path}/pid');
    while (!pidFile.existsSync() || pidFile.lengthSync() == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final sw = Stopwatch()..start();
    token.cancel();
    expect(await result, ModelError.downloadCancelled);
    expect(sw.elapsedMilliseconds, lessThan(2000));
    expect(Directory('/proc/${pidFile.readAsStringSync().trim()}').existsSync(),
        isFalse);
    expectClean([]);
    expect(File('${home.path}/nextalk/temp_zipformer.tar.bz2').existsSync(),
        isTrue);

    ModelManager.tarCommand = 'tar';
    expect(await _ensure(models), ModelError.none);
    expectClean();
  });

  test('没有 tar 或 bzip2：说明缺哪个，保留包，装好后直接用', () async {
    models.archive = await packModel();
    final package = File('${home.path}/nextalk/temp_zipformer.tar.bz2');
    final tar = (Process.runSync('which', ['tar']).stdout as String).trim();
    // 真正的 tar，但 PATH 里没有 bzip2
    final noBzip2 = File('${dir.path}/no-bzip2')
      ..writeAsStringSync('#!/bin/bash\nPATH=/nonexistent exec $tar "\$@"\n');
    Process.runSync('chmod', ['+x', noBzip2.path]);
    for (final (command, error) in [
      ('${dir.path}/nonexistent', ModelError.tarMissing),
      (noBzip2.path, ModelError.bzip2Missing),
    ]) {
      ModelManager.tarCommand = command;
      expect(await _ensure(models), error);
      expect(package.existsSync(), isTrue);
      expectClean([]);
    }
    ModelManager.tarCommand = 'tar';
    expect(await _ensure(models), ModelError.none);
    expectClean();
  });

  test('解压途中退出应用：马上结束 tar，保留包', () async {
    models.archive = await packModel();
    for (final exit in <FutureOr<void> Function()>[
      ModelManager.stopExtracting,
      cleanUpOnSignal,
    ]) {
      final pidFile = File('${dir.path}/pid');
      if (pidFile.existsSync()) pidFile.deleteSync();
      fakeTar('exec sleep 30');
      final result = _ensure(models);
      while (!pidFile.existsSync() || pidFile.lengthSync() == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final sw = Stopwatch()..start();
      await exit();
      expect(await result.timeout(const Duration(seconds: 2)),
          ModelError.downloadCancelled);
      expect(sw.elapsedMilliseconds, lessThan(1000));
      expect(
          Directory('/proc/${pidFile.readAsStringSync().trim()}').existsSync(),
          isFalse);
      expect(File('${home.path}/nextalk/temp_zipformer.tar.bz2').existsSync(),
          isTrue);
      // 退出途中不再开始新的解压
      pidFile.deleteSync();
      expect(await _ensure(models), ModelError.downloadCancelled);
      expect(pidFile.existsSync(), isFalse);
      ModelManager.exiting = CancelToken();
    }
  });

  group('上次解压中途被结束', () {
    test('替换到一半：恢复原来的模型，临时目录删除', () async {
      install();
      Directory(target).renameSync('$target.old');
      write('${base.path}/zipformer.extract-Ab12/encoder.onnx', '新');
      final cleaning = models.cleanUpInterruptedInstalls();
      expect(models.isModelReadyForEngine(_z), isTrue,
          reason: '同步恢复，之后选引擎时已经可用');
      await cleaning;
      expectOldModel();
    });

    test('已经替换完：只删除留下的；别的目录不动', () async {
      install();
      write('$target.old/tokens.txt', '更旧');
      write('${base.path}/punct.extract-1/model.int8.onnx', '一半');
      write('${base.path}/qwen3-asr.extract-1/encoder.int8.onnx', '一半');
      write('${base.path}/我的模型/a.onnx', '我的');
      await models.cleanUpInterruptedInstalls();
      expect(File('$target/tokens.txt').readAsStringSync(), '旧');
      expectClean(['zipformer', '我的模型']);
    });

    test('正在进行的解压不受影响', () async {
      models.archive = await packModel();
      fakeTar('sleep .5; exec tar -xjf ${models.archive!.path}');
      final result = _ensure(models);
      while (!File('${dir.path}/pid').existsSync()) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await models.cleanUpInterruptedInstalls();
      expect(await result, ModelError.none);
      expectClean();
    });
  });

  test('要求重新下载：文件齐全也重新装，装好之后不再重复', () async {
    install();
    models.archive = await packModel();
    expect(await models.ensureModelReadyForEngine(_z), ModelError.none);
    expectOldModel();

    models.requestRedownload(_z);
    expect(models.isModelReadyForEngine(_z), isTrue, reason: '换入前旧文件还在');
    expect(
        await models.ensureModelReadyForEngine(_z,
            sha256Override: '${sha256.convert(models.archive!.readAsBytesSync())}'),
        ModelError.none);
    expect(File('$target/tokens.txt').readAsStringSync(), '新');

    install();
    expect(await models.ensureModelReadyForEngine(_z), ModelError.none);
    expectOldModel();
  });

  test('重新下载失败：旧模型还在，下次仍然重新下载', () async {
    install();
    models
      ..archive = await packModel()
      ..requestRedownload(_z);
    expect(await models.ensureModelReadyForEngine(_z, sha256Override: '0'),
        ModelError.checksumMismatch);
    expectOldModel();
    expect(await models.ensureModelReadyForEngine(_z, sha256Override: '0'),
        ModelError.checksumMismatch);
  });

  test('只要求重新下载 VAD 时不动识别模型', () async {
    write(models.vadModelFilePath, '坏');
    models.requestRedownload(EngineType.sensevoice, vadOnly: true);
    expect(await models.ensureVadModelReady(), ModelError.none);
    expect(models.vadDownloads, 1);
    expect(await models.ensureVadModelReady(), ModelError.none);
    expect(models.vadDownloads, 1);
  });

  test('标点模型也先解压到临时目录，中途失败不会留下一半的文件', () async {
    final config = ModelConfigs.punctuation;
    write('${dir.path}/p/${config.archiveTopDir}/model.int8.onnx', '标点');
    final archive = await pack('${dir.path}/p', [config.archiveTopDir]);
    final bytes = archive.readAsBytesSync();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.contentLength = bytes.length;
      if (req.method != 'HEAD') req.response.add(bytes);
      await req.response.close();
    });
    Future<ModelError> ensure() => models.ensurePunctuationModelReady(
        urlOverride: 'http://127.0.0.1:${server.port}/',
        sha256Override: sha256.convert(bytes).toString());

    fakeTar('mkdir -p ${config.archiveTopDir}; echo 一半 > '
        '${config.archiveTopDir}/model.int8.onnx; exit 2');
    expect(await ensure(), ModelError.extractionFailed);
    expect(models.isPunctuationModelReady, isFalse);
    expectClean([]);
    final package = File('${home.path}/nextalk/temp_punct.tar.bz2');
    expect(package.existsSync(), isFalse);
    ModelManager.tarCommand = '${dir.path}/nonexistent';
    expect(await ensure(), ModelError.tarMissing);
    expect(package.existsSync(), isTrue);
    fakeTar('exec sleep 30');
    File('${dir.path}/pid').deleteSync();
    final stopped = ensure();
    while (!File('${dir.path}/pid').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    ModelManager.stopExtracting();
    expect(await stopped.timeout(const Duration(seconds: 2)),
        ModelError.downloadCancelled);
    expect(package.existsSync(), isTrue);
    ModelManager.exiting = CancelToken();
    ModelManager.tarCommand = 'tar';
    expect(await ensure(), ModelError.none);
    expect(File(models.punctuationModelFilePath).readAsStringSync(), '标点');
    expectClean(['punct']);
  });
}

/// 跳过校验：包是用例自己打的
Future<ModelError> _ensure(_Models models, [CancelToken? token]) =>
    models.ensureModelReadyForEngine(_z,
        cancelToken: token,
        sha256Override:
            sha256.convert(models.archive!.readAsBytesSync()).toString());
