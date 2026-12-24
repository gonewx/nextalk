
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/polish_constants.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/services/model_manager.dart';

class _LocalUrlModels extends ModelManager {
  _LocalUrlModels(this.url);
  final String url;
  int installed = 0;
  @override
  String getDownloadUrlForEngine(EngineType engineType) => url;
  @override
  int installedBytesForEngine(EngineType engineType) => installed;
  @override
  String get vadDownloadUrl => url;
}

/// 能打开，但写什么都报磁盘已满
class _FullDiskFile implements File {
  _FullDiskFile(this.file);
  final File file;
  @override
  String get path => file.path;
  @override
  Directory get parent => file.parent;
  @override
  bool existsSync() => file.existsSync();
  @override
  int lengthSync() => file.lengthSync();
  @override
  void deleteSync({bool recursive = false}) => file.deleteSync();
  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) =>
      Zone.root.run(() => File('/dev/full').openSync(mode: mode));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('ModelManager Story 3-7 Tests', () {
    group('Static Properties Tests', () {
      test('downloadUrl returns non-empty URL', () {
        expect(ModelManager.downloadUrl, isNotEmpty);
        expect(ModelManager.downloadUrl, contains('github.com'));
        expect(ModelManager.downloadUrl, contains('sherpa-onnx'));
      });

      test('modelDirectory returns non-empty path', () {
        expect(ModelManager.modelDirectory, isNotEmpty);
        expect(ModelManager.modelDirectory, contains('nextalk'));
        expect(ModelManager.modelDirectory, contains('models'));
      });
    });

    group('Instance Methods Tests', () {
      late ModelManager manager;

      setUp(() {
        manager = ModelManager();
      });

      test('modelPath returns expected path format', () {
        final path = manager.modelPath;
        expect(path, isNotEmpty);
        expect(path, contains('nextalk/models'));
        expect(path, contains('sherpa-onnx'));
      });

      // 注意: openModelDirectory 测试需要文件系统访问
      // 这里只验证方法存在且可调用
      test('openModelDirectory is callable', () {
        expect(() => manager.openModelDirectory, returnsNormally);
      });
    });

    group('ModelStatus Tests', () {
      test('ModelStatus enum contains all expected values', () {
        expect(ModelStatus.values.length, 6);
        expect(ModelStatus.values, contains(ModelStatus.notFound));
        expect(ModelStatus.values, contains(ModelStatus.incomplete));
        expect(ModelStatus.values, contains(ModelStatus.corrupted));
        expect(ModelStatus.values, contains(ModelStatus.ready));
        expect(ModelStatus.values, contains(ModelStatus.downloading));
        expect(ModelStatus.values, contains(ModelStatus.extracting));
      });
    });

    group('ModelError Tests', () {
      test('ModelError enum contains all expected values', () {
        expect(ModelError.values.length, 9);
        expect(ModelError.values, contains(ModelError.none));
        expect(ModelError.values, contains(ModelError.networkError));
        expect(ModelError.values, contains(ModelError.diskSpaceError));
        expect(ModelError.values, contains(ModelError.checksumMismatch));
        expect(ModelError.values, contains(ModelError.extractionFailed));
        expect(ModelError.values, contains(ModelError.permissionDenied));
        expect(ModelError.values, contains(ModelError.downloadCancelled));
      });
    });
  });

  // ============================================
  // Story 2-7 Task 4.6: 多引擎模型管理测试
  // ============================================

  group('ModelManager Story 2-7 Multi-Engine Tests', () {
    group('EngineType Enum Tests', () {
      test('EngineType should contain zipformer', () {
        expect(EngineType.values, contains(EngineType.zipformer));
      });

      test('EngineType should contain sensevoice', () {
        expect(EngineType.values, contains(EngineType.sensevoice));
      });

      test('EngineType 应包含四种引擎', () {
        expect(EngineType.values.length, equals(4));
      });
    });

    group('ModelConfig Tests', () {
      test('Zipformer config has correct properties', () {
        final config = ModelConfigs.zipformer;
        expect(config.displayName, equals('Zipformer (流式)'));
        expect(config.dirName, equals('zipformer'));
        expect(config.defaultUrl, contains('sherpa-onnx'));
        expect(config.sha256, isNotNull);
        expect(config.requiredFilePrefixes, contains('encoder'));
        expect(config.requiredFilePrefixes, contains('decoder'));
        expect(config.requiredFilePrefixes, contains('joiner'));
        expect(config.isSingleFile, isFalse);
      });

      test('SenseVoice config has correct properties', () {
        final config = ModelConfigs.sensevoice;
        expect(config.displayName, equals('SenseVoice (离线)'));
        expect(config.dirName, equals('sensevoice'));
        expect(config.defaultUrl, contains('sense-voice'));
        expect(config.requiredFilePrefixes, contains('model'));
        expect(config.isSingleFile, isFalse);
      });

      test('VAD config has correct properties', () {
        final config = ModelConfigs.sileroVad;
        expect(config.displayName, equals('Silero VAD'));
        expect(config.dirName, equals('vad'));
        expect(config.defaultUrl, contains('silero_vad.onnx'));
        expect(config.requiredFilePrefixes, contains('silero_vad'));
        expect(config.isSingleFile, isTrue);
      });

      test('forEngine returns correct config for Zipformer', () {
        final config = ModelConfigs.forEngine(EngineType.zipformer);
        expect(config.dirName, equals('zipformer'));
      });

      test('forEngine returns correct config for SenseVoice', () {
        final config = ModelConfigs.forEngine(EngineType.sensevoice);
        expect(config.dirName, equals('sensevoice'));
      });
    });

    group('Multi-Engine Path Tests', () {
      late ModelManager manager;

      setUp(() {
        manager = ModelManager();
      });

      test('getModelPathForEngine returns correct path for Zipformer', () {
        final path = manager.getModelPathForEngine(EngineType.zipformer);
        expect(path, isNotEmpty);
        expect(path, contains('nextalk/models'));
        expect(path, endsWith('/zipformer'));
      });

      test('getModelPathForEngine returns correct path for SenseVoice', () {
        final path = manager.getModelPathForEngine(EngineType.sensevoice);
        expect(path, isNotEmpty);
        expect(path, contains('nextalk/models'));
        expect(path, endsWith('/sensevoice'));
      });

      test('vadModelPath returns correct path', () {
        final path = manager.vadModelPath;
        expect(path, isNotEmpty);
        expect(path, contains('nextalk/models'));
        expect(path, endsWith('/vad'));
      });

      test('vadModelFilePath returns correct file path', () {
        final path = manager.vadModelFilePath;
        expect(path, isNotEmpty);
        expect(path, endsWith('/vad/silero_vad.onnx'));
      });
    });

    group('Multi-Engine Status Tests', () {
      late ModelManager manager;

      setUp(() {
        manager = ModelManager();
      });

      test('checkModelStatusForEngine returns valid status', () {
        // 测试两种引擎都应返回有效状态
        final zipformerStatus = manager.checkModelStatusForEngine(EngineType.zipformer);
        final sensevoiceStatus = manager.checkModelStatusForEngine(EngineType.sensevoice);
        
        // 状态应该是 ModelStatus 枚举值之一
        expect(ModelStatus.values, contains(zipformerStatus));
        expect(ModelStatus.values, contains(sensevoiceStatus));
      });

      test('checkVadModelStatus returns valid status', () {
        final status = manager.checkVadModelStatus();
        // 状态应该是 notFound 或 ready (VAD 不会是 incomplete，因为它是单文件)
        expect(status, anyOf(ModelStatus.notFound, ModelStatus.ready));
      });

      test('isModelReadyForEngine returns boolean', () {
        final zipformerReady = manager.isModelReadyForEngine(EngineType.zipformer);
        final sensevoiceReady = manager.isModelReadyForEngine(EngineType.sensevoice);
        expect(zipformerReady, isA<bool>());
        expect(sensevoiceReady, isA<bool>());
      });

      test('isVadModelReady returns boolean', () {
        final ready = manager.isVadModelReady;
        expect(ready, isA<bool>());
      });

      test('isSenseVoiceReady returns boolean', () {
        final ready = manager.isSenseVoiceReady;
        expect(ready, isA<bool>());
      });

      test('isSenseVoiceReady requires both model and VAD', () {
        // isSenseVoiceReady 应该是两者的 AND 关系
        final sensevoiceModelReady = manager.isModelReadyForEngine(EngineType.sensevoice);
        final vadReady = manager.isVadModelReady;
        final combinedReady = manager.isSenseVoiceReady;
        
        // 如果 SenseVoice 完全就绪，则两者都应就绪
        if (combinedReady) {
          expect(sensevoiceModelReady, isTrue);
          expect(vadReady, isTrue);
        }
      });
    });

    group('Multi-Engine URL Tests', () {
      late ModelManager manager;

      setUp(() {
        manager = ModelManager();
      });

      test('getDownloadUrlForEngine returns non-empty URL for Zipformer', () {
        final url = manager.getDownloadUrlForEngine(EngineType.zipformer);
        expect(url, isNotEmpty);
        expect(url, contains('github.com'));
        expect(url, contains('sherpa-onnx'));
      });

      test('getDownloadUrlForEngine returns non-empty URL for SenseVoice', () {
        final url = manager.getDownloadUrlForEngine(EngineType.sensevoice);
        expect(url, isNotEmpty);
        expect(url, contains('github.com'));
        expect(url, contains('sense-voice'));
      });

      test('vadDownloadUrl returns non-empty URL', () {
        final url = manager.vadDownloadUrl;
        expect(url, isNotEmpty);
        expect(url, contains('silero_vad.onnx'));
      });
    });

    group('Multi-Engine Structure Description Tests', () {
      late ModelManager manager;

      setUp(() {
        manager = ModelManager();
      });

      test('getExpectedStructureForEngine returns valid structure for Zipformer', () {
        final structure = manager.getExpectedStructureForEngine(EngineType.zipformer);
        expect(structure, isNotEmpty);
        expect(structure, contains('zipformer'));
        expect(structure, contains('encoder'));
        expect(structure, contains('decoder'));
        expect(structure, contains('joiner'));
        expect(structure, contains('tokens.txt'));
      });

      test('getExpectedStructureForEngine returns valid structure for SenseVoice', () {
        final structure = manager.getExpectedStructureForEngine(EngineType.sensevoice);
        expect(structure, isNotEmpty);
        expect(structure, contains('sensevoice'));
        expect(structure, contains('model.onnx'));
        expect(structure, contains('tokens.txt'));
      });

      test('vadExpectedStructure returns valid structure', () {
        final structure = manager.vadExpectedStructure;
        expect(structure, isNotEmpty);
        expect(structure, contains('vad'));
        expect(structure, contains('silero_vad.onnx'));
      });
    });

    group('Unified Engine Ready Methods Tests', () {
      late ModelManager manager;

      setUp(() {
        manager = ModelManager();
      });

      test('isEngineReady returns boolean for Zipformer', () {
        final ready = manager.isEngineReady(EngineType.zipformer);
        expect(ready, isA<bool>());
      });

      test('isEngineReady returns boolean for SenseVoice', () {
        final ready = manager.isEngineReady(EngineType.sensevoice);
        expect(ready, isA<bool>());
      });

      test('isEngineReady for SenseVoice equals isSenseVoiceReady', () {
        // 统一方法应该与原有方法返回相同结果
        expect(
          manager.isEngineReady(EngineType.sensevoice),
          equals(manager.isSenseVoiceReady),
        );
      });

      test('isEngineReady for Zipformer equals isModelReadyForEngine', () {
        expect(
          manager.isEngineReady(EngineType.zipformer),
          equals(manager.isModelReadyForEngine(EngineType.zipformer)),
        );
      });

      test('hasAnyEngineReady returns boolean', () {
        final ready = manager.hasAnyEngineReady;
        expect(ready, isA<bool>());
      });

      test('hasAnyEngineReady is consistent with individual checks', () {
        final anyReady = manager.hasAnyEngineReady;
        final zipformerReady = manager.isEngineReady(EngineType.zipformer);
        final sensevoiceReady = manager.isEngineReady(EngineType.sensevoice);

        // hasAnyEngineReady 应该是两者的 OR 关系
        expect(anyReady, equals(zipformerReady || sensevoiceReady));
      });
    });
  });

  group('ModelManager 润色模型', () {
    late Directory dir;
    late ModelManager manager;
    HttpServer? server;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('nextalk_polish_model_');
      ModelManager.dataHomeOverride = dir.path;
      manager = ModelManager();
    });
    tearDown(() async {
      await server?.close(force: true);
      server = null;
      ModelManager.dataHomeOverride = null;
      dir.deleteSync(recursive: true);
    });

    Future<String> serve(List<int> bytes) async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server!.listen((req) {
        req.response.contentLength = bytes.length;
        if (req.method != 'HEAD') req.response.add(bytes);
        req.response.close();
      });
      return 'http://127.0.0.1:${server!.port}/m.gguf';
    }

    test('路径位于 models/polish 下', () {
      expect(manager.polishModelFilePath(PolishModel.qwen35_2b),
          '${dir.path}/nextalk/models/polish/Qwen3.5-2B-Q4_K_M.gguf');
    });

    test('custom path missing falls back to built-in', () {
      const m = PolishModel.qwen35_2b;
      final custom = '${dir.path}/custom.gguf';
      expect(manager.resolvePolishModelPath(m, customPath: custom), isNull);
      final builtin = File(manager.polishModelFilePath(m))
        ..createSync(recursive: true);
      expect(manager.resolvePolishModelPath(m, customPath: custom),
          builtin.path);
      expect(manager.resolvePolishModelPath(m), builtin.path);
      File(custom).writeAsStringSync('x');
      expect(manager.resolvePolishModelPath(m, customPath: custom), custom);
    });

    test('校验失败返回 checksumMismatch 并删除 .part', () async {
      const m = PolishModel.qwen35_0_8b;
      final url = await serve([1, 2, 3, 4]);
      final error = await manager.ensurePolishModelReady(m,
          urlOverride: url, sha256Override: 'a' * 64);
      expect(error, ModelError.checksumMismatch);
      final target = manager.polishModelFilePath(m);
      expect(File('$target.part').existsSync(), isFalse);
      expect(File(target).existsSync(), isFalse);
    });

    test('同一模型并发调用只下载一次且结果一致，失败后可重试', () async {
      const m = PolishModel.qwen35_0_8b;
      final bytes = [1, 2, 3, 4, 5];
      var gets = 0;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server!.listen((req) async {
        if (req.method != 'HEAD') gets++;
        req.response.contentLength = bytes.length;
        if (req.method != 'HEAD') {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          req.response.add(bytes);
        }
        await req.response.close();
      });
      final url = 'http://127.0.0.1:${server!.port}/m.gguf';
      var secondProgress = 0;
      final first = manager.ensurePolishModelReady(m,
          urlOverride: url, sha256Override: 'b' * 64);
      final second = manager.ensurePolishModelReady(m,
          urlOverride: url,
          sha256Override: 'b' * 64,
          onProgress: (p, s, {int downloaded = 0, int total = 0}) =>
              secondProgress++);
      final results = await Future.wait([first, second]);
      expect(results, [ModelError.checksumMismatch, ModelError.checksumMismatch]);
      expect(gets, 1);
      expect(secondProgress, greaterThan(0));
      // 失败后条目已清除，再次调用会重新下载。
      final retry = await manager.ensurePolishModelReady(m,
          urlOverride: url, sha256Override: sha256.convert(bytes).toString());
      expect(retry, ModelError.none);
      expect(gets, 2);
    });

    test('离开模型下载页不会中断后台的标点模型下载', () async {
      final config = ModelConfigs.punctuation;
      final source = Directory('${dir.path}/${config.archiveTopDir}')
        ..createSync();
      File('${source.path}/model.int8.onnx').writeAsStringSync('punct');
      final archive = File('${dir.path}/punct.tar.bz2');
      final packed = await Process.run('tar',
          ['-cjf', archive.path, '-C', dir.path, config.archiveTopDir]);
      expect(packed.exitCode, 0);
      final bytes = archive.readAsBytesSync();
      final started = Completer<void>();
      final gate = Completer<void>();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server!.listen((req) async {
        req.response.contentLength = bytes.length;
        if (req.method != 'HEAD') {
          req.response.bufferOutput = false;
          req.response.add(bytes.sublist(0, 10));
          await req.response.flush();
          if (!started.isCompleted) started.complete();
          await gate.future;
          req.response.add(bytes.sublist(10));
        }
        await req.response.close();
      });
      final download = manager.ensurePunctuationModelReady(
          urlOverride: 'http://127.0.0.1:${server!.port}/punct.tar.bz2',
          sha256Override: sha256.convert(bytes).toString());
      await started.future;
      // 同时在下载页下载别的模型，然后取消
      final page = CancelToken();
      final polish = manager.ensurePolishModelReady(PolishModel.qwen35_0_8b,
          urlOverride: 'http://127.0.0.1:${server!.port}/m.gguf',
          sha256Override: sha256.convert(bytes).toString());
      final vad = _LocalUrlModels('http://127.0.0.1:${server!.port}/vad')
          .ensureVadModelReady(cancelToken: page);
      page.cancel();
      expect(await vad, ModelError.downloadCancelled);
      gate.complete();
      expect(await download, ModelError.none);
      expect(manager.isPunctuationModelReady, isTrue);
      expect(await polish, ModelError.none);
    });

    group('网络', () {
      /// HEAD 正常；GET 由 [get] 处理
      Future<String> listen(
          int length, Future<void> Function(HttpRequest req) get) async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server!.listen((req) async {
          try {
            if (req.method != 'HEAD') return await get(req);
            req.response.contentLength = length;
            await req.response.close();
          } catch (_) {/* 客户端已断开 */}
        });
        return 'http://127.0.0.1:${server!.port}/';
      }

      tearDown(() => ModelManager.stallTimeout = const Duration(seconds: 60));

      test('发了一半不再发送：超时后接着下载', () async {
        ModelManager.stallTimeout = const Duration(milliseconds: 300);
        final bytes = List.generate(100, (i) => i);
        final ranges = <String?>[];
        final url = await listen(100, (req) async {
          final range = req.headers.value('range');
          ranges.add(range);
          if (range == null) {
            req.response.bufferOutput = false;
            req.response.contentLength = 100;
            req.response.add(bytes.sublist(0, 40));
            await req.response.flush();
            return; // 不结束
          }
          req.response.statusCode = 206;
          req.response.contentLength = 60;
          req.response.add(bytes.sublist(40));
          await req.response.close();
        });
        expect(
            await manager.ensurePolishModelReady(PolishModel.qwen35_0_8b,
                urlOverride: url,
                sha256Override: sha256.convert(bytes).toString()),
            ModelError.none);
        expect(ranges, [null, 'bytes=40-']);
      });

      test('一直没有响应：三次后报网络错误', () async {
        ModelManager.stallTimeout = const Duration(milliseconds: 200);
        var gets = 0;
        final url = await listen(100, (_) async => gets++);
        expect(await manager.ensurePunctuationModelReady(urlOverride: url),
            ModelError.networkError);
        expect(gets, 3);
      });

      test('已经下载完又拿不到大小 (416)：直接校验', () async {
        final bytes = [1, 2, 3, 4];
        const m = PolishModel.qwen35_0_8b;
        Directory(manager.polishModelDir).createSync(recursive: true);
        File('${manager.polishModelFilePath(m)}.part').writeAsBytesSync(bytes);
        final url = await listen(-1, (req) async {
          expect(req.headers.value('range'), 'bytes=4-');
          req.response.statusCode = 416;
          req.response.headers.set('content-range', 'bytes */4');
          await req.response.close();
        });
        expect(
            await manager.ensurePolishModelReady(m,
                urlOverride: url,
                sha256Override: sha256.convert(bytes).toString()),
            ModelError.none);
      });

      test('HEAD 出错：错误页的长度不当作文件大小', () async {
        final bytes = List.generate(100, (i) => i);
        const m = PolishModel.qwen35_0_8b;
        final part = File('${manager.polishModelFilePath(m)}.part')
          ..createSync(recursive: true);
        for (final have in [0, 40]) {
          for (final status in [403, 404, 503]) {
            part.writeAsBytesSync(bytes.sublist(0, have));
            final page = List.filled(30, 65);
            final ranges = <String?>[];
            final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
            addTearDown(() => local.close(force: true));
            local.listen((req) async {
              if (req.method == 'HEAD') {
                req.response
                  ..statusCode = status
                  ..contentLength = page.length;
              } else {
                ranges.add(req.headers.value('range'));
                req.response
                  ..statusCode = have > 0 ? 206 : 200
                  ..contentLength = 100 - have
                  ..add(bytes.sublist(have));
              }
              await req.response.close();
            });
            expect(
                await manager.ensurePolishModelReady(m,
                    urlOverride: 'http://127.0.0.1:${local.port}/',
                    sha256Override: sha256.convert(bytes).toString()),
                ModelError.none,
                reason: 'HEAD $status，已有 $have 字节');
            expect(ranges, [have > 0 ? 'bytes=$have-' : null]);
            File(manager.polishModelFilePath(m)).deleteSync();
          }
        }
      });

      test('续传返回错误页：不写进文件，之后接着下载', () async {
        final bytes = List.generate(100, (i) => i);
        const m = PolishModel.qwen35_0_8b;
        final part = File('${manager.polishModelFilePath(m)}.part')
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytes.sublist(0, 40));
        final kept = <List<int>>[];
        final url = await listen(100, (req) async {
          kept.add(part.readAsBytesSync());
          if (kept.length == 1) {
            req.response
              ..statusCode = 503
              ..add(List.filled(60, 65));
          } else {
            req.response
              ..statusCode = 206
              ..contentLength = 60
              ..add(bytes.sublist(40));
          }
          await req.response.close();
        });
        expect(
            await manager.ensurePolishModelReady(m,
                urlOverride: url,
                sha256Override: sha256.convert(bytes).toString()),
            ModelError.none);
        expect(kept, [bytes.sublist(0, 40), bytes.sublist(0, 40)]);
      });

      test('经过代理下载也验证 HTTPS 证书', () async {
        final dir = Directory.systemTemp.createTempSync('nextalk_cert_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final made = await Process.run('openssl', [
          ...'req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost'
              .split(' '),
          ...['-keyout', '${dir.path}/key', '-out', '${dir.path}/cert'],
        ]);
        expect(made.exitCode, 0, reason: '${made.stderr}');
        var requests = 0, tunnels = 0;
        final https = await HttpServer.bindSecure(
            InternetAddress.loopbackIPv4,
            0,
            SecurityContext()
              ..useCertificateChain('${dir.path}/cert')
              ..usePrivateKey('${dir.path}/key'));
        addTearDown(() => https.close(force: true));
        https.listen((req) async {
          requests++;
          req.response.add([1, 2, 3]);
          await req.response.close();
        }, onError: (_) {});
        final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => proxy.close(force: true));
        proxy.listen((req) async {
          expect(req.method, 'CONNECT');
          tunnels++;
          final target = await Socket.connect('127.0.0.1', https.port);
          req.response.contentLength = 0;
          final client = await req.response.detachSocket();
          unawaited(client.cast<List<int>>().pipe(target).catchError((_) {}));
          unawaited(target.cast<List<int>>().pipe(client).catchError((_) {}));
        });
        ModelManager.environment = {
          'https_proxy': 'http://127.0.0.1:${proxy.port}'
        };
        addTearDown(() => ModelManager.environment = Platform.environment);
        await expectLater(
            _LocalUrlModels('https://localhost:${https.port}/')
                .downloadModelForEngine(EngineType.zipformer, maxRetries: 1),
            throwsA(isA<HandshakeException>()));
        expect(tunnels, 2, reason: 'HEAD 和 GET 都经过代理');
        expect(requests, 0);
      });

      group('代理', () {
        tearDown(() => ModelManager.environment = Platform.environment);
        String proxy(String url, Map<String, String> env) {
          ModelManager.environment = env;
          return ModelManager.findProxy(Uri.parse(url));
        }

        const url = 'https://github.com/k2-fsa/x';
        test('按网址的协议选，大小写都认', () {
          const both = {'http_proxy': 'http://a:1', 'HTTPS_PROXY': 'http://b:2'};
          expect(proxy(url, both), 'PROXY b:2');
          expect(proxy('http://x.org/', both), 'PROXY a:1');
          expect(proxy(url, {'ALL_PROXY': 'c:3'}), 'PROXY c:3');
          expect(proxy(url, {'http_proxy': 'a:1'}), 'PROXY a:1');
          expect(proxy(url, {'https_proxy': '', 'http_proxy': ''}), 'DIRECT');
          expect(proxy(url, {}), 'DIRECT');
        });
        test('no_proxy 里的地址直连', () {
          for (final (list, direct) in [
            ('github.com', true),
            ('.github.com', true),
            ('localhost, GitHub.com:443', true),
            ('github.com:80', false),
            ('hub.com', false),
            ('*', true),
            ('*.github.com', true),
            ('', false),
          ]) {
            for (final name in ['no_proxy', 'NO_PROXY']) {
              expect(proxy(url, {'https_proxy': 'http://a:1', name: list}),
                  direct ? 'DIRECT' : 'PROXY a:1',
                  reason: list);
            }
          }
          expect(
              proxy('https://objects.github.com/x',
                  {'https_proxy': 'a:1', 'no_proxy': 'github.com'}),
              'DIRECT');
          expect(proxy('http://127.0.0.1:90/', {'http_proxy': 'a:1', 'no_proxy': '127.0.0.1'}),
              'DIRECT');
        });
        test('socks 代理不当作 HTTP 代理', () {
          expect(proxy(url, {'all_proxy': 'socks5://s:1080'}), 'DIRECT');
          expect(
              proxy(url, {'all_proxy': 'socks5h://s:1080', 'http_proxy': 'http://a:1'}),
              'PROXY a:1');
        });
        test('带上账号和密码；写错的地址不影响下载', () {
          expect(proxy(url, {'https_proxy': 'http://me:p%40s%3As@a:1'}),
              'PROXY me:p@s:s@a:1');
          expect(proxy(url, {'https_proxy': 'http://me@a:1'}), 'PROXY a:1');
          for (final bad in ['http://a:b:c', 'http://']) {
            expect(proxy(url, {'https_proxy': bad}), 'DIRECT');
          }
          expect(proxy(url, {'https_proxy': 'http://u:%zz@a:1'}),
              'PROXY u:%zz@a:1');
        });
        test('需要账号的代理能下载，HEAD 也经过它', () async {
          final seen = <String>[];
          final gate = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => gate.close(force: true));
          gate.listen((req) async {
            seen.add('${req.method} ${req.headers.value('proxy-authorization')}');
            req.response.contentLength = 3;
            if (req.method != 'HEAD') req.response.add([1, 2, 3]);
            await req.response.close();
          });
          ModelManager.environment = {
            'http_proxy': 'http://me:secret@127.0.0.1:${gate.port}'
          };
          await _LocalUrlModels('http://nextalk.invalid/m')
              .downloadModelForEngine(EngineType.zipformer, maxRetries: 1);
          final auth = 'Basic ${base64.encode(utf8.encode('me:secret'))}';
          expect(seen, ['HEAD $auth', 'GET $auth']);
        });
      });

      group('磁盘空间', () {
        final original = ModelManager.diskSpace;
        tearDown(() => ModelManager.diskSpace = original);
        File temp() => File('${dir.path}/nextalk/temp_zipformer.tar.bz2');
        final installed = ModelConfigs.zipformer.installedBytes;

        test('放不下时不开始下载，留着已经下载的部分', () async {
          var gets = 0;
          final url = await listen(100, (req) async {
            gets++;
            req.response
              ..statusCode = 206
              ..contentLength = 60
              ..add(List.filled(60, 1));
            await req.response.close();
          });
          temp()
            ..createSync(recursive: true)
            ..writeAsBytesSync(List.filled(40, 1));
          final models = _LocalUrlModels(url)..installed = installed;
          // 同一个分区：剩下的 60 字节加上解压后的大小
          ModelManager.diskSpace = (_) async => ('/', installed + 59);
          expect(await models.ensureModelReadyForEngine(EngineType.zipformer),
              ModelError.diskSpaceError);
          expect(gets, 0);
          expect(temp().lengthSync(), 40);
          // 分区不同时分开算
          ModelManager.diskSpace = (path) async =>
              path.endsWith('/models') ? ('/m', installed) : ('/', 59);
          expect(await models.ensureModelReadyForEngine(EngineType.zipformer),
              ModelError.diskSpaceError);
          ModelManager.diskSpace = (path) async =>
              path.endsWith('/models') ? ('/m', installed) : ('/', 60);
          await models.downloadModelForEngine(EngineType.zipformer);
          expect(temp().lengthSync(), 100);
          // 已经下载完，但放不下解压出来的文件：包留着
          ModelManager.diskSpace = (_) async => ('/', installed - 1);
          expect(await models.ensureModelReadyForEngine(EngineType.zipformer),
              ModelError.diskSpaceError);
          expect(temp().lengthSync(), 100);
        });

        test('查不到剩余空间时照常下载', () async {
          final url = await serve([1, 2, 3]);
          ModelManager.diskSpace = (_) async => null;
          await _LocalUrlModels(url).downloadModelForEngine(EngineType.zipformer);
          expect(temp().lengthSync(), 3);
        });

        test('能读出真实的剩余空间，目录还没有时看上一级', () async {
          final space = await ModelManager.diskSpace('${dir.path}/a/b');
          expect(space!.$1, startsWith('/'));
          expect(space.$2, greaterThan(0));
        });

        test('下载中途磁盘写满：删掉没下完的文件，把空间还回去', () async {
          final url = await listen(100, (req) async {
            req.response
              ..contentLength = 100
              ..add(List.filled(100, 1));
            await req.response.close();
          });
          final file = _FullDiskFile(temp()..createSync(recursive: true));
          final models = _LocalUrlModels(url);
          expect(
              await IOOverrides.runZoned(
                  () => models.ensureModelReadyForEngine(EngineType.zipformer),
                  createFile: (path) => path == file.path
                      ? file
                      : Zone.root.run(() => File(path))),
              ModelError.diskSpaceError);
          expect(temp().existsSync(), isFalse);
        });
      });

      test('取消立即生效，不等下一块数据', () async {
        final token = CancelToken();
        final started = Completer<void>();
        final url = await listen(100, (req) async {
          req.response.bufferOutput = false;
          req.response.contentLength = 100;
          req.response.add([1]);
          await req.response.flush();
        });
        final custom = _LocalUrlModels(url);
        final download = custom.ensureModelReadyForEngine(EngineType.zipformer,
            cancelToken: token,
            onProgress: (p, s, {int downloaded = 0, int total = 0}) {
          if (downloaded > 0 && !started.isCompleted) started.complete();
        });
        await started.future;
        final sw = Stopwatch()..start();
        token.cancel();
        expect(await download, ModelError.downloadCancelled);
        expect(sw.elapsedMilliseconds, lessThan(1000));
      });
    });

    test('包解不开算解压失败，不算网络错误', () async {
      final url = await serve([1, 2, 3]);
      expect(
          await manager.ensurePunctuationModelReady(
              urlOverride: url,
              sha256Override: sha256.convert([1, 2, 3]).toString()),
          ModelError.extractionFailed);
    });

    test('标点模型文件损坏才删除', () async {
      final file = File(manager.punctuationModelFilePath)
        ..createSync(recursive: true)
        ..writeAsStringSync('前一半');
      final official = ModelManager.punctuationFileSha256;
      addTearDown(() => ModelManager.punctuationFileSha256 = official);
      ModelManager.punctuationFileSha256 =
          sha256.convert(file.readAsBytesSync()).toString();
      expect(await manager.discardDamagedPunctuationModel(), isFalse);
      expect(manager.isPunctuationModelReady, isTrue);
      ModelManager.punctuationFileSha256 = official;
      expect(await manager.discardDamagedPunctuationModel(), isTrue);
      expect(manager.isPunctuationModelReady, isFalse);
    });

    test('校验通过后落盘并幂等', () async {
      const m = PolishModel.qwen35_0_8b;
      final bytes = [9, 8, 7, 6, 5];
      final url = await serve(bytes);
      final error = await manager.ensurePolishModelReady(m,
          urlOverride: url, sha256Override: sha256.convert(bytes).toString());
      expect(error, ModelError.none);
      final target = manager.polishModelFilePath(m);
      expect(File(target).readAsBytesSync(), bytes);
      expect(File('$target.part').existsSync(), isFalse);
      expect(await manager.ensurePolishModelReady(m), ModelError.none);
    });
  });
}
