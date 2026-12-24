import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/services/punctuation_service.dart';
import 'package:voice_capsule/services/settings_service.dart';

class FakePunctuator extends Punctuator {
  @override
  String addPunct(String text) => '$text。';
}

class FixedPunctuator extends Punctuator {
  final String output;
  FixedPunctuator(this.output);
  @override
  String addPunct(String text) => output;
}

class DisposablePunctuator extends Punctuator {
  bool disposed = false;
  @override
  String addPunct(String text) => text;
  @override
  void dispose() => disposed = true;
}

class ThrowingPunctuator extends Punctuator {
  @override
  String addPunct(String text) => throw StateError('boom');
}

void main() {
  tearDown(PunctuationService.resetForTest);

  test('并发 setUp 只准备一次模型', () async {
    var calls = 0;
    final gate = Completer<ModelError>();
    Future<void> setUp() => PunctuationService.setUp(
        ensureModel: () {
          calls++;
          return gate.future;
        },
        discardDamaged: () async => false,
        modelFile: '/nonexistent/model.onnx');

    final a = setUp();
    final b = setUp();
    gate.complete(ModelError.networkError);
    await Future.wait([a, b]);
    expect(calls, 1);
    expect(PunctuationService.current, isNull);
  });

  test('模型准备好后，等到空闲才加载', () async {
    final idle = Completer<void>();
    var loads = 0, ready = false;
    PunctuationService.create = (_) {
      loads++;
      return null;
    };
    final done = PunctuationService.setUp(
        ensureModel: () async {
          ready = true;
          return ModelError.none;
        },
        discardDamaged: () async => false,
        modelFile: 'model.onnx',
        waitUntilIdle: () => idle.future);
    await pumpEventQueue();
    expect(ready, isTrue);
    expect(loads, 0);
    idle.complete();
    await done;
    expect(loads, 1);
  });

  group('准备失败之后', () {
    late Duration now;
    late int requests, created;
    late ModelError error;
    late List<bool> damaged;

    setUp(() {
      now = Duration.zero;
      requests = created = 0;
      error = ModelError.none;
      damaged = [];
      PunctuationService.clock = () => now;
      PunctuationService.create = (_) {
        created++;
        return null;
      };
    });

    Future<void> run({bool afterRecording = true}) => PunctuationService.setUp(
        ensureModel: () async {
          requests++;
          return error;
        },
        discardDamaged: () async => damaged.removeAt(0),
        modelFile: 'model.onnx',
        afterRecording: afterRecording);

    test('网络错误：录音后按 1、2、4 … 60 分钟的间隔再试，其他时机马上再试', () async {
      error = ModelError.networkError;
      await run(afterRecording: false);
      var expected = 1;
      for (final minutes in [1, 2, 4, 8, 16, 32, 60, 60]) {
        now += Duration(minutes: minutes) - const Duration(seconds: 1);
        await run();
        expect(requests, expected, reason: '$minutes 分钟之前不试');
        now += const Duration(seconds: 1);
        await run();
        expect(requests, ++expected);
      }
      await run(afterRecording: false);
      expect(requests, expected + 1);
    });

    test('其他错误：录音后不再试，启动、切换引擎和打开开关时再试', () async {
      for (error in ModelError.values.where(
          (e) => e != ModelError.none && e != ModelError.networkError)) {
        requests = 0;
        await run(afterRecording: false);
        now += const Duration(days: 1);
        await run();
        expect(requests, 1, reason: '$error');
        await run(afterRecording: false);
        expect(requests, 2);
      }
    });

    test('文件损坏：删除后重新下载一次', () async {
      damaged = [true];
      PunctuationService.create =
          (_) => ++created == 1 ? null : FakePunctuator();
      await run();
      expect(requests, 2);
      expect(PunctuationService.current, isNotNull);
    });

    test('一直加载不了：最多重新下载一次，文件完好就不下载，录音后不再试', () async {
      damaged = [true];
      await run();
      expect((requests, created), (2, 2));
      await run();
      expect(requests, 2);

      PunctuationService.resetForTest();
      PunctuationService.create = (_) => null;
      requests = 0;
      damaged = [false];
      await run();
      await run();
      expect(requests, 1);
    });
  });

  group('换成不补标点的引擎', () {
    Future<void> setUpWith(Punctuator p, {Future<void>? idle}) {
      PunctuationService.create = (_) => p;
      return PunctuationService.setUp(
          ensureModel: () async => ModelError.none,
          discardDamaged: () async => false,
          modelFile: 'x',
          waitUntilIdle: () => idle ?? Future.value());
    }

    test('释放模型，换回来时重新加载', () async {
      final first = DisposablePunctuator();
      await setUpWith(first);
      PunctuationService.release();
      expect(first.disposed, isTrue);
      expect(PunctuationService.current, isNull);
      final second = DisposablePunctuator();
      await setUpWith(second);
      expect(PunctuationService.current, second);
    });

    test('正在准备时换走，准备好后不加载', () async {
      final idle = Completer<void>();
      final done = setUpWith(DisposablePunctuator(), idle: idle.future);
      await pumpEventQueue();
      PunctuationService.release();
      idle.complete();
      await done;
      expect(PunctuationService.current, isNull);
    });
  });

  group('PreviewPunctuationThrottle', () {
    late Duration now;
    late int runs;
    late PreviewPunctuationThrottle throttle;
    // 模拟标点模型：在"会"后加逗号，末尾加句号
    String punct(String s) {
      runs++;
      return '${s.replaceAll('会', '会，')}。';
    }

    setUp(() {
      now = Duration.zero;
      runs = 0;
      throttle = PreviewPunctuationThrottle(clock: () => now);
    });

    test('窗口内复用上次结果的前缀并拼上新尾巴，不重复调用模型', () {
      expect(throttle.apply('今天开会我们', punct), '今天开会，我们。');
      expect(runs, 1);
      now = const Duration(milliseconds: 100);
      // 末尾句号不会出现在句中
      expect(throttle.apply('今天开会我们讨论', punct), '今天开会，我们讨论');
      expect(runs, 1);
      now = const Duration(milliseconds: 200);
      expect(throttle.apply('今天开会我们', punct), '今天开会，我们。');
      expect(runs, 1);
    });

    test('距上次运行满间隔后重新补标点', () {
      throttle.apply('今天开会', punct);
      now = const Duration(milliseconds: 300);
      expect(throttle.apply('今天开会我们讨论', punct), '今天开会，我们讨论。');
      expect(runs, 2);
    });

    test('识别结果改写了末尾时用公共前缀', () {
      throttle.apply('今天开会我们讨', punct);
      now = const Duration(milliseconds: 50);
      expect(throttle.apply('今天开会我们讨论', punct), '今天开会，我们讨论');
      now = const Duration(milliseconds: 60);
      expect(throttle.apply('今天开会我门', punct), '今天开会，我门');
      expect(runs, 1);
    });

    test('无法对应前缀时窗口内显示原文，不调用模型', () {
      String upper(String s) {
        runs++;
        return s.toUpperCase();
      }

      throttle.apply('hello world', upper);
      now = const Duration(milliseconds: 50);
      expect(throttle.apply('hello world again', upper), 'hello world again');
      expect(runs, 1);
      now = const Duration(milliseconds: 300);
      expect(throttle.apply('hello world again!', upper), 'HELLO WORLD AGAIN!');
      expect(runs, 2);
    });

    test('模型删掉中英之间的空格时仍能复用前缀', () {
      // 实测标点模型会去掉中文与英文之间的空格
      String dropSpaces(String s) {
        runs++;
        return '${s.replaceAll(' ', '').replaceAll('PR', 'PR，')}。';
      }

      expect(throttle.apply('我们用 GitHub 提交 PR 然后', dropSpaces),
          '我们用GitHub提交PR，然后。');
      now = const Duration(milliseconds: 50);
      expect(throttle.apply('我们用 GitHub 提交 PR 然后跑 CI', dropSpaces),
          '我们用GitHub提交PR，然后跑 CI');
      expect(runs, 1);
    });

    test('从算完时开始计时，慢的时候不会一直占着界面线程', () {
      String slow(String s) {
        now += const Duration(milliseconds: 250);
        return punct(s);
      }

      throttle.apply('今天开会', slow);
      now += const Duration(milliseconds: 100);
      throttle.apply('今天开会我们', slow);
      expect(runs, 1);
      now += const Duration(milliseconds: 200);
      throttle.apply('今天开会我们讨论', slow);
      expect(runs, 2);
    });

    test('文字很长时只算末尾，前面的结果不变', () {
      var longest = 0;
      // 每 20 字一句
      String sentences(String s) {
        if (s.length > longest) longest = s.length;
        final out = StringBuffer();
        for (var i = 0; i < s.length; i++) {
          out.write(s[i]);
          if (s[i] == '了') out.write('。');
        }
        return out.toString();
      }

      final raw = StringBuffer();
      final expected = StringBuffer();
      for (var i = 0; i < 60; i++) {
        raw.write('我们今天讨论了一下明天的安排事情都说好了');
        expected.write('我们今天讨论了。一下明天的安排事情都说好了。');
        now += const Duration(seconds: 1);
        expect(throttle.apply('$raw', sentences), '$expected');
      }
      expect(raw.length, 1200);
      expect(longest, lessThan(200));
    });

    test('前面已经定下的文字被改写时重新算全文', () {
      String mark(String s) => s.replaceAll('了', '了。');
      final long = '说好了' * 80;
      for (var n = 30; n <= long.length; n += 30) {
        now += const Duration(seconds: 1);
        throttle.apply(long.substring(0, n), mark);
      }
      now += const Duration(seconds: 1);
      expect(throttle.apply('改$long', mark), mark('改$long'));
    });

    test('reset 后第一次调用立即补标点', () {
      throttle.apply('今天开会', punct);
      throttle.reset();
      now = const Duration(milliseconds: 10);
      expect(throttle.apply('明天开会', punct), '明天开会，。');
      expect(runs, 2);
    });
  });

  group('applyPunctuation', () {
    test('非 Zipformer 引擎原样返回', () {
      expect(
          applyPunctuation('你好',
              punctuator: FakePunctuator(), enabled: true, isZipformer: false),
          '你好');
    });
    test('开关关闭时原样返回', () {
      expect(
          applyPunctuation('你好',
              punctuator: FakePunctuator(), enabled: false, isZipformer: true),
          '你好');
    });
    test('标点器为空时原样返回', () {
      expect(
          applyPunctuation('你好',
              punctuator: null, enabled: true, isZipformer: true),
          '你好');
    });
    test('三个条件都满足时补标点', () {
      expect(
          applyPunctuation('你好',
              punctuator: FakePunctuator(), enabled: true, isZipformer: true),
          '你好。');
    });
    test('纯英文结果的全角标点转半角并补空格', () {
      expect(
          applyPunctuation('hello how are you today i am fine',
              punctuator: FixedPunctuator('hello，how are you today？i am fine。'),
              enabled: true,
              isZipformer: true),
          'hello, how are you today? i am fine.');
    });
    test('含中文的结果保持模型输出', () {
      expect(
          applyPunctuation('我们用python写代码',
              punctuator: FixedPunctuator('我们用 python 写代码，hello，world。'),
              enabled: true,
              isZipformer: true),
          '我们用 python 写代码，hello，world。');
    });
    test('addPunct 抛异常时返回原文', () {
      expect(
          applyPunctuation('你好',
              punctuator: ThrowingPunctuator(),
              enabled: true,
              isZipformer: true),
          '你好');
    });
  });

  test('SettingsService.autoPunctuation 默认 true，可由 text.auto_punctuation 关闭',
      () async {
    final dir = Directory.systemTemp.createTempSync('nextalk_punct_settings_');
    final file = File('${dir.path}/settings.yaml');
    final settings = SettingsService.instance;
    try {
      await IOOverrides.runZoned(() async {
        file.writeAsStringSync('model:\n  engine: zipformer\n');
        await settings.reload();
        expect(settings.autoPunctuation, isTrue);
        file.writeAsStringSync('text:\n  auto_punctuation: false\n');
        await settings.reload();
        expect(settings.autoPunctuation, isFalse);
        file.writeAsStringSync('text:\n  auto_punctuation: wrong\n');
        await settings.reload();
        expect(settings.autoPunctuation, isTrue);
      },
          createFile: (path) => Zone.root.run(() => File(
              path == SettingsConstants.settingsFilePath ? file.path : path)));
    } finally {
      await settings.reload();
      dir.deleteSync(recursive: true);
    }
  });
}
