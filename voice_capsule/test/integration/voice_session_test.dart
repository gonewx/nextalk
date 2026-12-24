import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:voice_capsule/app/nextalk_app.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/constants/settings_window_geometry.dart';
import 'package:voice_capsule/constants/window_constants.dart';
import 'package:voice_capsule/services/asr/asr_engine.dart';
import 'package:voice_capsule/services/asr/deepseek_asr_client.dart';
import 'package:voice_capsule/services/asr/deepseek_asr_engine.dart';
import 'package:voice_capsule/main.dart' show setUpPunctuatorIfZipformer;
import 'package:voice_capsule/services/audio_capture.dart';
import 'package:voice_capsule/services/audio_inference_pipeline.dart';
import 'package:voice_capsule/services/cancel_key_service.dart';
import 'package:voice_capsule/services/fcitx_client.dart';
import 'package:voice_capsule/services/gnome_inject_client.dart';
import 'package:voice_capsule/services/hotkey_controller.dart';
import 'package:voice_capsule/services/language_service.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/services/polish/polish_service.dart';
import 'package:voice_capsule/services/punctuation_service.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/services/tray_service.dart';
import 'package:voice_capsule/services/window_service.dart';
import 'package:voice_capsule/state/capsule_state.dart';
import 'package:voice_capsule/ui/settings/settings_window.dart';
import 'package:voice_capsule/ui/voice_card.dart';
import 'package:voice_capsule/ui/voice_orb.dart';
import '../services/microphone_stall_test.dart'
    show ListeningEngine, StallingCapture, newSound;

const original = '明天下午三点开会';
const polished = '明天下午三点，开会。';
const translated = 'Meeting at three tomorrow.';

class _ReadyModelManager extends ModelManager {
  @override
  bool isEngineReady(EngineType engineType) => true;
}

/// 假的云端服务：可以卡住、失败，记下每次上传的声音有多长
class _Cloud extends DeepSeekAsrClient {
  Completer<void>? gate;
  Object? error;
  final uploaded = <int>[];
  @override
  Future<String> transcribe(Uint8List wav, String apiKey,
      {CancelToken? cancelToken}) async {
    uploaded.add(wav.length);
    await Future.any([
      if (gate != null) gate!.future else Future<void>.value(),
      if (cancelToken != null) cancelToken.whenCancel,
    ]);
    if (cancelToken?.isCancelled ?? false) {
      throw const DeepSeekException('cancelled');
    }
    if (error != null) throw error!;
    return original;
  }
}

class _CloudEngine extends DeepSeekAsrEngine {
  _CloudEngine(_Cloud cloud) : super(client: cloud);
  Object? acceptError;
  @override
  Future<ASRError> initialize(ASRConfig config) =>
      super.initialize(const DeepSeekConfig(apiKey: 'test'));
  @override
  void acceptWaveform(int sampleRate, Pointer<Float> samples, int n) {
    if (acceptError != null) throw acceptError!;
    super.acceptWaveform(sampleRate, samples, n);
  }
}

/// 假麦克风和识别引擎：每一步都可以卡住
class _Pipeline extends AudioInferencePipeline {
  _Pipeline()
      : super(
            audioCapture: AudioCapture(),
            asrEngine: DeepSeekAsrEngine(),
            modelManager: ModelManager());

  final results = StreamController<String>.broadcast();
  final endpoints = StreamController<EndpointEvent>.broadcast();
  bool cloud = false;
  String transcript = original;
  Object? stopError;
  PipelineError startError = PipelineError.none;
  Object? startException;
  Completer<void>? startGate;
  Completer<void>? stopGate;
  Completer<void> ready = Completer();

  /// 麦克风是否开着，以及是否有两次启动重叠
  bool running = false;
  bool starting = false;
  bool overlapped = false;
  int starts = 0;

  int cancels = 0;

  /// 不为 null 时录音交给真实的流水线，只有麦克风和识别引擎是假的
  AudioInferencePipeline? real;

  /// 每次启动时 Esc 是否已经被捕获
  final armedAtStart = <bool>[];

  /// 每次启动时已经上屏了几段
  final sentAtStart = <int>[];
  late int Function() sentCount;

  void useReal(AudioInferencePipeline pipeline) {
    real = pipeline;
    pipeline.resultStream.listen(results.add);
    pipeline.endpointStream.listen(endpoints.add);
  }

  @override
  bool get isCloud => cloud;
  @override
  bool get isRunning => real?.isRunning ?? super.isRunning;
  @override
  void abandonStop() => real?.abandonStop();
  @override
  bool get isTextIncomplete => real?.isTextIncomplete ?? false;
  @override
  Stream<String> get resultStream => results.stream;
  @override
  Stream<EndpointEvent> get endpointStream => endpoints.stream;
  @override
  Future<void> get micReady => real?.micReady ?? ready.future;

  @override
  Future<PipelineError> start() async {
    starts++;
    if (real != null) return real!.start();
    overlapped |= starting || running;
    starting = true;
    ready = Completer();
    armedAtStart.add(CancelKeyService.instance.isArmed);
    sentAtStart.add(sentCount());
    await startGate?.future;
    starting = false;
    if (startException != null) throw startException!;
    if (startError == PipelineError.none) running = true;
    return startError;
  }

  @override
  Future<String> stop() async {
    if (real != null) return real!.stop();
    if (!running) return '';
    await stopGate?.future;
    running = false;
    if (stopError != null) throw stopError!;
    return transcript;
  }

  @override
  Future<void> cancel() async {
    cancels++;
    if (real != null) return real!.cancel();
    if (stopGate?.isCompleted == false) stopGate!.complete();
    running = false;
  }
}

class _Fcitx extends FcitxClient {
  bool available = true;

  /// 文字已经发出之后报告的失败
  Object? error;
  Completer<void>? gate;

  /// 接下来几次回复没有焦点，文字没有上屏
  int withoutFocus = 0;

  /// 每次收到文字距离窗口隐藏完成多久
  final sentAfterHide = <Duration>[];
  late Duration Function() sinceHidden;

  /// 还在连接，文字没有发出；之后连不上时报告 [connectError]
  Completer<void>? connectGate;
  FcitxError? connectError;
  final sent = <String>[];

  /// 每次发送时窗口是否还挡着目标应用
  final mappedWhenSent = <bool>[];

  /// 每次发送时 Esc 是否还被捕获
  final armedWhenSent = <bool>[];
  late bool Function() isMapped;

  /// 每次记录输入位置时是否已经请求显示窗口
  final shownWhenCaptured = <bool>[];
  Completer<void>? captureGate;

  @override
  Future<bool> isAvailable() async => available;

  /// 绝不能用真实的实现：它会连接用户正在运行的插件
  @override
  Future<void> captureTarget() async {
    shownWhenCaptured.add(WindowService.instance.showRequested);
    await captureGate?.future;
  }

  @override
  Future<bool> sendText(String text, {bool Function()? isCancelled}) async {
    await connectGate?.future;
    if (isCancelled?.call() ?? false) return false;
    if (connectError != null) throw connectError!;
    sentAfterHide.add(sinceHidden());
    if (withoutFocus > 0) {
      withoutFocus--;
      throw FcitxError.noFocus;
    }
    sent.add(text);
    mappedWhenSent.add(isMapped());
    armedWhenSent.add(CancelKeyService.instance.isArmed);
    await gate?.future;
    if (error != null) throw error!;
    return true;
  }

  @override
  Future<bool> retryText(String text, {bool Function()? isCancelled}) =>
      sendText(text, isCancelled: isCancelled);
}

/// 绝不能用默认的后端：它会往用户当前的窗口上屏
class _Gnome implements GnomeInjectBackend {
  bool available = false;
  String reply = 'OK';
  Completer<void>? gate;
  Completer<void>? probeGate;
  final sent = <String>[];

  @override
  bool hasFocusToken = false;

  @override
  Future<String> focusToken() async => '';

  @override
  Future<String> commitTextIfFocused(String text, String token) =>
      commitText(text);

  @override
  Future<bool> probe() async {
    await probeGate?.future;
    return available;
  }

  @override
  Future<String> commitText(String text) async {
    sent.add(text);
    await gate?.future;
    return reply;
  }

  @override
  Future<void> dispose() async {}
}

class _Polisher implements Polisher {
  Completer<PolishOutcome>? gate;
  late void Function(PolishStage stage, String partial) onPartial;

  @override
  bool get modelReady => true;
  @override
  Future<void> prewarm() async {}
  @override
  Future<PolishOutcome> run(
    String original,
    SubmitMode mode, {
    void Function(PolishStage stage, String partial)? onPartial,
    PolishCancel? cancel,
  }) {
    this.onPartial = onPartial!;
    return (gate = Completer()).future;
  }
}

/// 真实的 HotkeyController、NextalkApp 和窗口后端连在一起；
/// 只有平台通道、录音流水线和上屏客户端是假的。
/// 显示、隐藏和大小以假的原生窗口为准，不看程序内部的状态
void main() {
  const workArea = Rect.fromLTWH(0, 0, 1920, 1080);
  const dotSize = WindowConstants.defaultWindowSize;
  const cardSize = WindowConstants.cardWindowSize;
  const at = Offset(700, 300);

  final controller = HotkeyController.instance;
  final service = WindowService.instance;
  late final tray = TrayService.instance;
  final card = find.byKey(VoicePanel.cardKey);
  final orb = find.byType(VoiceOrb);
  final copied = find.text('已复制到剪贴板，请粘贴');

  late StreamController<CapsuleStateData> states;
  late _Pipeline pipeline;
  late _Fcitx fcitx;
  late _Gnome gnome;
  late _Polisher polisher;
  late Rect bounds;
  late bool mapped;
  late String title;
  late Completer<void>? mapGate;
  late Completer<void>? hideGate;
  late DateTime hiddenAt;

  /// 原生层对 usesX11 的回答，默认和真实程序一样用 X11
  late Future<Object?> Function() usesX11;
  late int backendQueries;
  late List<String> clipboard;
  late bool clipboardFails;
  late Completer<void>? clipboardGate;
  late bool showFails;

  /// 会取得键盘焦点的窗口调用
  late List<String> focusing;
  late bool hideFails;
  late List<String> printed;

  Future<void> run(WidgetTester tester, int ms) async {
    for (var i = 0; i < ms; i += 10) {
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  Future<void> start(WidgetTester tester,
      {Future<Object?> Function()? backend}) async {
    usesX11 = backend ?? () async => true;
    backendQueries = 0;
    SharedPreferences.setMockInitialValues({
      WindowConstants.positionXKey: at.dx,
      WindowConstants.positionYKey: at.dy,
    });
    bounds = Offset.zero & dotSize;
    title = '';
    mapped = false;
    mapGate = null;
    hideGate = null;
    clipboard = [];
    clipboardFails = false;
    clipboardGate = null;
    showFails = false;
    focusing = [];
    hideFails = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = dotSize;

    void setBounds(Map<String, dynamic> a) {
      bounds = Rect.fromLTWH(
          (a['x'] as num?)?.toDouble() ?? bounds.left,
          (a['y'] as num?)?.toDouble() ?? bounds.top,
          (a['width'] as num?)?.toDouble() ?? bounds.width,
          (a['height'] as num?)?.toDouble() ?? bounds.height);
      tester.view.physicalSize = bounds.size;
    }

    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('window_manager'),
        (call) async {
      if (const ['show', 'focus'].contains(call.method)) {
        focusing.add(call.method);
      }
      switch (call.method) {
        case 'setTitle':
          title = (call.arguments as Map)['title'] as String;
        case 'getBounds':
          return {
            'x': bounds.left,
            'y': bounds.top,
            'width': bounds.width,
            'height': bounds.height
          };
        case 'setBounds':
          setBounds((call.arguments as Map).cast<String, dynamic>());
        case 'show':
          mapped = true;
        case 'hide':
          await hideGate?.future;
          if (hideFails) throw PlatformException(code: 'hide');
          mapped = false;
          hiddenAt = tester.binding.clock.now();
      }
      return call.method.startsWith('is') ? false : null;
    });
    messenger.setMockMethodCallHandler(const MethodChannel('nextalk/window'),
        (call) async {
      switch (call.method) {
        case 'showCapsule':
          await mapGate?.future;
          if (showFails) throw PlatformException(code: 'show');
          if (call.arguments != null) {
            setBounds((call.arguments as Map).cast<String, dynamic>());
          }
          mapped = true;
        case 'showConfiguration':
          if (call.arguments != null) {
            setBounds((call.arguments as Map).cast<String, dynamic>());
          }
          mapped = true;
        case 'setBounds':
          setBounds((call.arguments as Map).cast<String, dynamic>());
        case 'getPosition':
          return {'x': bounds.left.toInt(), 'y': bounds.top.toInt()};
        case 'usesX11':
          backendQueries++;
          return usesX11();
      }
      return null;
    });
    final display = {
      'id': '1',
      'name': '1',
      'size': {'width': workArea.width, 'height': workArea.height},
      'visiblePosition': {'dx': 0.0, 'dy': 0.0},
      'visibleSize': {'width': workArea.width, 'height': workArea.height},
      'scaleFactor': 1.0
    };
    messenger.setMockMethodCallHandler(
        const MethodChannel('dev.leanflutter.plugins/screen_retriever'),
        (call) async => switch (call.method) {
              'getCursorScreenPoint' => {'dx': 0.0, 'dy': 0.0},
              'getAllDisplays' => {
                  'displays': [display]
                },
              _ => display,
            });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        await clipboardGate?.future;
        if (clipboardFails) {
          throw PlatformException(
              code: 'clipboard', message: '${call.arguments}');
        }
        clipboard.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });

    for (final name in ['tray', 'menu_manager']) {
      messenger.setMockMethodCallHandler(
          MethodChannel('flutter/system_tray/$name'), (call) async {
        if (call.method == 'InitSystemTray') {
          // 固定不变，桌面才能记住图标的位置
          expect((call.arguments as Map)['tray_id'], 'nextalk');
        }
        return true;
      });
    }
    await tray.initialize();
    expect(tray.isInitialized, isTrue);
    await tray.updateStatus(TrayStatus.normal);

    states = StreamController.broadcast();
    pipeline = _Pipeline();
    fcitx = _Fcitx()
      ..isMapped = (() => mapped)
      ..sinceHidden = () => tester.binding.clock.now().difference(hiddenAt);
    gnome = _Gnome();
    pipeline.sentCount =
        () => fcitx.sent.length + gnome.sent.length + clipboard.length;
    polisher = _Polisher();
    await service.initialize();
    await controller.initialize(
      pipeline: pipeline,
      fcitxClient: fcitx,
      stateController: states,
      gnomeInjectClient:
          GnomeInjectClient(backend: gnome, negativeCacheTtl: Duration.zero),
      polisher: polisher,
    );
    // 读取着色器是真实 I/O，完成和通知都要在 runAsync 里等
    await tester.runAsync(VoiceOrb.preload);
    await tester.pumpWidget(NextalkApp(
        stateController: states, modelManager: _ReadyModelManager()));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await run(tester, 200);
  }

  /// 在用例自己的假时钟里收拾，中途失败也不会卡住后面的用例
  Future<void> finish(WidgetTester tester) async {
    for (final gate in [
      mapGate,
      hideGate,
      pipeline.startGate,
      pipeline.stopGate,
      fcitx.gate,
      fcitx.connectGate,
      fcitx.captureGate,
      gnome.gate,
      gnome.probeGate,
      clipboardGate
    ]) {
      if (gate?.isCompleted == false) gate!.complete();
    }
    await run(tester, 1000);
    // 取消订阅的 Future 不在假时钟里完成，等它会卡住
    unawaited(controller.dispose());
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpWidget(const SizedBox());
    await run(tester, 1000);
    await service.dispose();
    await states.close();
    service.preventAutoHide = false;
    tester.view.reset();
  }

  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('voice-session-test');
    CancelKeyService.markerPathOverride = '${dir.path}/recording';
    CancelKeyService.gnomeEnabled = false;
    controller.rebuildTrayMenu = () async {};
  });
  tearDown(() {
    CancelKeyService.markerPathOverride = null;
    CancelKeyService.gnomeEnabled = true;
    controller.rebuildTrayMenu = () => TrayService.instance.rebuildMenu();
    dir.deleteSync(recursive: true);
  });

  /// 每个用例都检查：识别、润色、翻译的文字没有进入标准输出
  void sessionTest(String name, Future<void> Function(WidgetTester) body,
      {Future<Object?> Function()? backend}) {
    testWidgets(name, (tester) async {
      printed = [];
      await runZoned(() async {
        await start(tester, backend: backend);
        try {
          await body(tester);
        } finally {
          await finish(tester);
        }
      }, zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => printed.add(line),
      ));
      for (final text in [original, polished, translated]) {
        expect(printed.where((line) => line.contains(text)), isEmpty,
            reason: '输出里有用户说的话');
      }
    });
  }

  /// 设置窗口关闭后，位置要到下次映射才恢复，[position] 传 null
  void expectHidden({Offset? position = at}) {
    expect(mapped, isFalse, reason: '窗口应该隐藏');
    expect(bounds, (position ?? bounds.topLeft) & dotSize,
        reason: '隐藏后恢复圆点的大小和位置');
    expect(card, findsNothing);
    expect(orb, findsNothing);
    expect(tray.currentStatus, TrayStatus.normal,
        reason: '没有错误了，托盘不能还是警告');
    expect(CancelKeyService.instance.isArmed, isFalse,
        reason: 'Esc 要还给用户的应用');
  }

  void expectDot(WidgetTester tester, OrbPhase phase) {
    expect(mapped, isTrue, reason: '窗口应该显示');
    expect(card, findsNothing);
    expect(tester.widget<VoiceOrb>(orb).phase, phase);
  }

  void expectCard(Finder content) {
    expect(mapped, isTrue, reason: '窗口应该显示');
    expect(bounds.size, cardSize);
    expect(find.descendant(of: card, matching: content), findsOneWidget);
  }

  /// 按一次快捷键，等窗口和流水线有反应
  Future<void> press(WidgetTester tester,
      [SubmitMode mode = SubmitMode.plain]) async {
    unawaited(controller.toggle(mode: mode));
    await run(tester, 100);
  }

  /// 按键、麦克风就绪、说话，直到卡片上出现文字
  Future<void> speak(WidgetTester tester, [String text = original]) async {
    await press(tester);
    expectDot(tester, OrbPhase.preparing);
    pipeline.ready.complete();
    await run(tester, 20);
    expectDot(tester, OrbPhase.recording);
    pipeline.results.add(text);
    await run(tester, 100);
    expectCard(find.text(text));
  }

  /// 说完一句，上屏失败，停在错误卡片
  Future<void> failCommit(WidgetTester tester,
      [FcitxError error = FcitxError.sendFailed]) async {
    await speak(tester);
    fcitx.error = error;
    await press(tester);
    await run(tester, 600);
    expectCard(find.text('重试提交'));
    expect(fcitx.sent, [original]);
  }

  Future<void> failDeepSeek(WidgetTester tester) async {
    pipeline.cloud = true;
    pipeline.stopError = const DeepSeekException('timeout');
    await speak(tester);
    await press(tester);
    await run(tester, 100);
    expectCard(find.text(const DeepSeekException('timeout').message(true)));
  }

  group('完整会话', () {
    sessionTest('普通：圆点、卡片、上屏一次、消失', (tester) async {
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent, [original]);
      expect(fcitx.mappedWhenSent, [false], reason: '先隐藏再上屏');
      expectHidden();
      expect(clipboard, isEmpty);
    });

    sessionTest('润色：卡片显示原话和润色结果，上屏润色结果', (tester) async {
      await speak(tester);
      await press(tester, SubmitMode.polish);
      expectCard(find.text('正在润色…'));
      expectCard(find.text(original));
      polisher.onPartial(PolishStage.polishing, polished);
      await run(tester, 50);
      expectCard(find.text(polished));
      polisher.gate!
          .complete(const PolishOutcome(text: polished, usedOriginal: false));
      await run(tester, 250);
      expect(fcitx.sent, [polished]);
      expect(fcitx.mappedWhenSent, [false]);
      expectHidden();
    });

    sessionTest('翻译：卡片同时显示原话、润色和译文，上屏译文', (tester) async {
      await speak(tester);
      await press(tester, SubmitMode.translate);
      polisher.onPartial(PolishStage.polishing, polished);
      polisher.onPartial(PolishStage.translating, translated);
      await run(tester, 50);
      for (final text in [original, polished, translated]) {
        expectCard(find.text(text));
      }
      polisher.gate!
          .complete(const PolishOutcome(text: translated, usedOriginal: false));
      await run(tester, 250);
      expect(fcitx.sent, [translated]);
      expectHidden();
    });

    sessionTest('润色出错：上屏原话，异常里的文字不进输出', (tester) async {
      await speak(tester);
      await press(tester, SubmitMode.polish);
      polisher.gate!.completeError(const FormatException('bad', original));
      await run(tester, 250);
      expect(fcitx.sent, [original]);
      expectHidden();
    });

    sessionTest('没有说话：不上屏，窗口消失', (tester) async {
      for (final available in [true, false]) {
        fcitx.available = available;
        pipeline.transcript = '';
        await press(tester);
        await press(tester);
        await run(tester, 200);
        expect(fcitx.sent, isEmpty);
        expect(clipboard, isEmpty);
        expectHidden();
      }
    });

    sessionTest('连续按键：每一次都从圆点开始，各上屏一次', (tester) async {
      for (final text in ['第一句', '第二句', '第三句']) {
        pipeline.transcript = text;
        await speak(tester, text);
        await press(tester);
        await run(tester, 100);
      }
      expect(fcitx.sent, ['第一句', '第二句', '第三句']);
      expect(pipeline.overlapped, isFalse);
      expectHidden();
    });

    sessionTest('准备期间反复按键：只开始一次录音', (tester) async {
      for (var i = 0; i < 4; i++) {
        unawaited(controller.toggle());
      }
      await run(tester, 100);
      expect(pipeline.starts, 1);
      expectDot(tester, OrbPhase.preparing);
    });
  });

  group('上屏前的等待', () {
    const settle = Duration(milliseconds: 100);

    Future<void> say(WidgetTester tester) async {
      await speak(tester);
      await press(tester);
      await run(tester, 800);
    }

    sessionTest('语音窗口用 X11 后端：隐藏后立刻上屏，只问一次后端', (tester) async {
      await say(tester);
      await say(tester);
      expect(fcitx.sent, [original, original]);
      expect(fcitx.sentAfterHide, [Duration.zero, Duration.zero]);
      expect(fcitx.mappedWhenSent, [false, false]);
      expect(backendQueries, 1);
      expectHidden();
    });

    sessionTest('X11 后端，焦点稍后才恢复：短暂重试，上屏一次', (tester) async {
      fcitx.withoutFocus = 2;
      await say(tester);
      expect(fcitx.sentAfterHide, hasLength(3));
      expect(fcitx.sent, [original]);
      expect(clipboard, isEmpty);
      expectHidden();
    });

    for (final (name, backend) in <(String, Future<Object?> Function())>[
      ('是 Wayland', () async => false),
      ('没有实现', () async => throw MissingPluginException()),
      ('调用失败', () async => throw PlatformException(code: 'failed')),
      ('没有结果', () async => null),
      ('一直不返回', () => Completer<Object?>().future),
    ]) {
      sessionTest('后端$name：等 100 毫秒，只上屏一次', (tester) async {
        await say(tester);
        expect(fcitx.sent, [original]);
        expect(fcitx.sentAfterHide.single, greaterThanOrEqualTo(settle));
        expectHidden();

        fcitx.withoutFocus = 9;
        await say(tester);
        expect(fcitx.sentAfterHide, hasLength(2), reason: '没有焦点时不重试');
        expect(clipboard, [original]);
      }, backend: backend);
    }

    sessionTest('Wayland 后端，点重试：同样等 100 毫秒', (tester) async {
      await failCommit(tester);
      fcitx.error = null;
      await tester.tap(find.text('重试提交'));
      await run(tester, 600);
      expect(fcitx.sent, [original, original]);
      expect(fcitx.sentAfterHide, everyElement(greaterThanOrEqualTo(settle)));
    }, backend: () async => false);

    Completer<Object?>? answer;
    sessionTest('后端的回答晚于时限：这一次等，之后不再等', (tester) async {
      await say(tester);
      expect(fcitx.sentAfterHide.single, greaterThanOrEqualTo(settle));
      answer!.complete(true);
      await run(tester, 10);
      await say(tester);
      expect(fcitx.sentAfterHide.last, Duration.zero);
    }, backend: () => (answer ??= Completer()).future);
  });

  group('Esc', () {
    sessionTest('麦克风还没就绪：整段作废', (tester) async {
      await press(tester);
      unawaited(controller.cancel());
      await run(tester, 100);
      expectHidden();
      expect(pipeline.running, isFalse);
      pipeline.ready.complete();
      await run(tester, 100);
      expectHidden();
      expect(fcitx.sent, isEmpty);
    });

    sessionTest('录音中：整段作废，可以再录', (tester) async {
      await speak(tester);
      unawaited(controller.cancel());
      await run(tester, 100);
      expectHidden();
      expect(pipeline.running, isFalse);
      expect(fcitx.sent, isEmpty);
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent, [original]);
      expectHidden();
    });

    for (final cloud in [false, true]) {
      sessionTest('收尾识别中：整段作废 (${cloud ? '云端' : '本地'})', (tester) async {
        pipeline.cloud = cloud;
        pipeline.stopGate = Completer();
        await speak(tester);
        await press(tester);
        unawaited(controller.cancel());
        await run(tester, 50);
        if (!cloud) pipeline.stopGate!.complete();
        await run(tester, 200);
        expectHidden();
        expect(fcitx.sent, isEmpty);
        expect(clipboard, isEmpty);
      });
    }

    sessionTest('润色中：上屏原话', (tester) async {
      await speak(tester);
      await press(tester, SubmitMode.polish);
      expectCard(find.text('正在润色…'));
      unawaited(controller.cancel());
      await run(tester, 250);
      expect(fcitx.sent, [original]);
      expectHidden();
    });

    sessionTest('窗口还没映射完：映射完成后窗口消失，不打开麦克风', (tester) async {
      mapGate = Completer();
      await press(tester);
      expect(mapped, isFalse);
      unawaited(controller.cancel());
      await run(tester, 50);
      mapGate!.complete();
      await run(tester, 300);
      expectHidden();
      expect(pipeline.starts, 0);

      mapGate = null;
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent, [original]);
      expectHidden();
    });

    sessionTest('窗口还没映射完就取消并重新开始：新录音正常', (tester) async {
      mapGate = Completer();
      unawaited(controller.show());
      await run(tester, 50);
      unawaited(controller.cancel());
      await run(tester, 50);
      unawaited(controller.show());
      await run(tester, 50);
      mapGate!.complete();
      await run(tester, 300);
      expectDot(tester, OrbPhase.preparing);
      expect(pipeline.starts, 1);
      expect(pipeline.running, isTrue);
      unawaited(controller.cancel());
      await run(tester, 200);
      expectHidden();
    });

    sessionTest('流水线还在启动就取消并重新开始：两次启动不重叠', (tester) async {
      pipeline.startGate = Completer();
      unawaited(controller.show());
      await run(tester, 200);
      expect(pipeline.starts, 1);
      unawaited(controller.cancel());
      await run(tester, 200);
      expectHidden();
      unawaited(controller.show());
      await run(tester, 200);
      expectDot(tester, OrbPhase.preparing);
      pipeline.startGate!.complete();
      await run(tester, 200);
      expect(pipeline.overlapped, isFalse);
      expect(pipeline.starts, 2);
      expect(pipeline.running, isTrue);
      expectDot(tester, OrbPhase.preparing);
    });

    sessionTest('取消之后启动才失败：不再弹出错误', (tester) async {
      pipeline.startGate = Completer();
      pipeline.startError = PipelineError.audioInitFailed;
      await press(tester);
      unawaited(controller.cancel());
      await run(tester, 100);
      pipeline.startGate!.complete();
      final seen = <CapsuleStateData>[];
      final sub = states.stream.listen(seen.add);
      await run(tester, 200);
      unawaited(sub.cancel());
      expect(seen, isEmpty);
      expectHidden();
    });
  });

  group('上屏失败', () {
    for (final error in [FcitxError.sendFailed, FcitxError.connectionTimeout]) {
      sessionTest('Fcitx5 可能已经收到 (${error.name})：提示一直在，只有用户能重试',
          (tester) async {
        await failCommit(tester, error);
        await run(tester, 12000);
        expectCard(find.text('重试提交'));
        expectCard(find.text('放弃'));
        expectCard(find.text('"$original"'));
        expect(fcitx.sent, [original], reason: '不能自动再提交');
        expect(gnome.sent, isEmpty);
        expect(clipboard, isEmpty);

        fcitx.error = null;
        await tester.tap(find.text('重试提交'));
        await run(tester, 300);
        expect(fcitx.sent, [original, original]);
        expect(fcitx.mappedWhenSent.last, isFalse);
        expectHidden();
      });
    }

    sessionTest('输入位置变了：不上屏，复制并说明原因，2 秒后消失', (tester) async {
      await speak(tester);
      fcitx.connectError = FcitxError.targetChanged;
      await press(tester);
      await run(tester, 200);
      expectCard(find.text('输入位置已改变，已复制，请粘贴'));
      expectCard(find.text(original));
      expect(clipboard, [original]);
      expect(fcitx.sent, isEmpty);
      expect(gnome.sent, isEmpty);
      await run(tester, 1500);
      expectCard(find.text('输入位置已改变，已复制，请粘贴'));
      await run(tester, 500);
      expectHidden();

      // 下一次没有变化时照常上屏，不残留提示。
      fcitx.connectError = null;
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent, [original]);
      expect(clipboard, [original]);
      expectHidden();
    });

    sessionTest('每次录音和重试都记录输入位置，录音时在请求显示窗口之前', (tester) async {
      await failCommit(tester);
      expect(fcitx.shownWhenCaptured, [false]);
      fcitx.error = null;
      await tester.tap(find.text('重试提交'));
      await run(tester, 300);
      expect(fcitx.shownWhenCaptured, hasLength(2));
      expect(fcitx.sent, [original, original]);
      await speak(tester);
      expect(fcitx.shownWhenCaptured, [false, true, false]);
    });

    sessionTest('记录输入位置一直没有结果：录音照常开始', (tester) async {
      fcitx.captureGate = Completer();
      await speak(tester);
      expect(pipeline.starts, 1);
      await press(tester);
      expect(fcitx.sent, isEmpty, reason: '还不知道结果，等它返回');
      fcitx.captureGate!.complete();
      await run(tester, 200);
      expect(fcitx.sent, [original]);
      expectHidden();
    });

    sessionTest('重试又失败：提示再次出现', (tester) async {
      await failCommit(tester);
      await tester.tap(find.text('重试提交'));
      await run(tester, 800);
      expectCard(find.text('重试提交'));
      await run(tester, 3000);
      expectCard(find.text('重试提交'));
      expect(fcitx.sent, hasLength(2));
    });

    sessionTest('连点两次重试：只提交一次', (tester) async {
      await failCommit(tester);
      fcitx.error = null;
      unawaited(controller.retrySubmit());
      unawaited(controller.retrySubmit());
      await run(tester, 400);
      expect(fcitx.sent, [original, original]);
      expectHidden();
    });

    for (final (name, setUp) in [
      ('插件已退出', () => fcitx.available = false),
      ('连接不上', () => fcitx.connectError = FcitxError.reconnectFailed),
    ]) {
      sessionTest('重试时降级到剪贴板 ($name)：已复制显示 2 秒后消失', (tester) async {
        await failCommit(tester);
        setUp();
        await tester.tap(find.text('重试提交'));
        await run(tester, 500);
        expectCard(copied);
        expect(clipboard, [original]);
        await run(tester, 1300);
        expectCard(copied);
        await run(tester, 500);
        expectHidden();
      });
    }

    sessionTest('上屏途中执行过取消命令又失败：之后重试不会把文字丢掉', (tester) async {
      await speak(tester);
      fcitx.gate = Completer();
      fcitx.error = FcitxError.sendFailed;
      await press(tester);
      await run(tester, 100);
      unawaited(controller.cancel());
      await run(tester, 20);
      fcitx.gate!.complete();
      await run(tester, 600);
      expectCard(find.text('重试提交'));
      fcitx.available = false;
      gnome.available = true;
      await tester.tap(find.text('重试提交'));
      await run(tester, 400);
      expect(gnome.sent, [original]);
      expectHidden();
    });

    sessionTest('放弃：窗口消失，不再上屏', (tester) async {
      await failCommit(tester);
      await tester.tap(find.text('放弃'));
      await run(tester, 300);
      expectHidden();
      expect(fcitx.sent, [original]);
    });

    sessionTest('复制文本：卡片里提示已复制，没有盖住按钮的横条，2 秒后消失', (tester) async {
      await failCommit(tester);
      await tester.tap(find.text('复制文本'));
      await run(tester, 100);
      expect(find.byType(SnackBar), findsNothing);
      expect(clipboard, [original]);
      expectCard(copied);
      expectCard(find.text(original));
      await run(tester, 2200);
      expectHidden();
      expect(fcitx.sent, [original]);
    });

    sessionTest('复制文本失败：文字和按钮还在', (tester) async {
      await failCommit(tester);
      clipboardFails = true;
      await tester.tap(find.text('复制文本'));
      await run(tester, 3000);
      expectCard(find.text('"$original"'));
      expectCard(find.text('重试提交'));
      expect(find.byType(SnackBar), findsNothing);
    });

    sessionTest('麦克风断开后复制文本：同样在卡片里提示', (tester) async {
      await speak(tester);
      pipeline.running = false;
      pipeline.endpoints.add(EndpointEvent(
        finalText: original,
        isVadTriggered: false,
        durationMs: 1000,
        latencyStats: LatencyStats.empty(),
        isDeviceLost: true,
      ));
      await run(tester, 100);
      await tester.tap(find.text('复制文本'));
      await run(tester, 100);
      expectCard(copied);
      expect(clipboard, [original]);
      await run(tester, 2200);
      expectHidden();
    });

    sessionTest('连接不上，没有 GNOME 扩展：已复制显示 2 秒后消失', (tester) async {
      await speak(tester);
      fcitx.connectError = FcitxError.reconnectFailed;
      await press(tester);
      await run(tester, 600);
      expectCard(copied);
      expect(clipboard, [original]);
      await run(tester, 1000);
      expectCard(copied);
      await run(tester, 800);
      expectHidden();
    });

    sessionTest('连接不上，GNOME 扩展可用：由它上屏一次', (tester) async {
      await speak(tester);
      fcitx.connectError = FcitxError.reconnectFailed;
      gnome.available = true;
      await press(tester);
      await run(tester, 300);
      expect(gnome.sent, [original]);
      expect(clipboard, isEmpty);
      expectHidden();
    });

    sessionTest('GNOME 扩展没有确认：已复制，不再提交第二次', (tester) async {
      fcitx.available = false;
      gnome.available = true;
      gnome.reply = 'ERR: no focused window';
      await speak(tester);
      await press(tester);
      await run(tester, 600);
      expectCard(copied);
      expect(gnome.sent, [original]);
      expect(clipboard, [original]);
      await run(tester, 2200);
      expectHidden();
    });

    sessionTest('剪贴板也失败：错误和文字留在屏幕上', (tester) async {
      fcitx.available = false;
      clipboardFails = true;
      await speak(tester);
      await press(tester);
      await run(tester, 12000);
      expectCard(find.text('"$original"'));
      expectCard(find.text('重试提交'));
    });

  });

  group('提示显示期间打开设置', () {
    Future<void> openSettings(WidgetTester tester) async {
      tray.onShowSettings!();
      await run(tester, 1000);
      expect(find.byType(SettingsWindow), findsOneWidget);
      expect(mapped, isTrue);
      expect(bounds.size, isNot(cardSize));
    }

    Future<void> closeSettings(WidgetTester tester) async {
      focusing.clear();
      service.onConfigurationClose!();
      await run(tester, 1000);
      expect(focusing, isEmpty, reason: '卡片不能抢键盘焦点');
      expect(find.byType(SettingsWindow), findsNothing);
    }

    sessionTest('关闭后错误卡片回来，可以重试；下一次从圆点开始', (tester) async {
      await failCommit(tester);
      final before = bounds;
      for (var i = 0; i < 2; i++) {
        await openSettings(tester);
        await closeSettings(tester);
        expectCard(find.text('"$original"'));
        expectCard(find.text('复制文本'));
        expectCard(find.text('重试提交'));
        expectCard(find.text('放弃'));
        expect(bounds, before);
        expect(tray.currentStatus, TrayStatus.warning);
        expect(service.preventAutoHide, isTrue);
      }
      await run(tester, 12000);
      expectCard(find.text('重试提交'));
      expect(fcitx.sent, [original], reason: '不能自动再提交');
      fcitx.error = null;
      await tester.tap(find.text('重试提交'));
      await run(tester, 400);
      expect(fcitx.sent, [original, original]);
      expectHidden();
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent, hasLength(3));
      expectHidden();
    });

    sessionTest('在设置里换了识别引擎：卡片回来时托盘仍是警告', (tester) async {
      await failCommit(tester);
      await openSettings(tester);
      // main.dart 的 onEngineSwitch 切换成功后这样做
      await tray.updateStatus(TrayStatus.normal);
      await closeSettings(tester);
      expectCard(find.text('"$original"'));
      expect(tray.currentStatus, TrayStatus.warning);
    });

    sessionTest('翻译结果上屏失败：回来的是译文', (tester) async {
      await speak(tester);
      fcitx.error = FcitxError.sendFailed;
      await press(tester, SubmitMode.translate);
      polisher.gate!
          .complete(const PolishOutcome(text: translated, usedOriginal: false));
      await run(tester, 800);
      await openSettings(tester);
      await closeSettings(tester);
      expectCard(find.text('"$translated"'));
      await tester.tap(find.text('复制文本'));
      await run(tester, 100);
      expect(clipboard, [translated]);
      expectCard(copied);
      await run(tester, 2200);
      expectHidden();
    });

    sessionTest('麦克风断开时保住的文字也回来', (tester) async {
      await speak(tester);
      pipeline.running = false;
      pipeline.endpoints.add(EndpointEvent(
        finalText: original,
        isVadTriggered: false,
        durationMs: 1000,
        latencyStats: LatencyStats.empty(),
        isDeviceLost: true,
      ));
      await run(tester, 100);
      await openSettings(tester);
      await closeSettings(tester);
      expectCard(find.text('"$original"'));
      expectCard(find.text('复制文本'));
    });

    for (final (name, button) in [
      ('重试成功', '重试提交'),
      ('已复制', '复制文本'),
      ('已放弃', '放弃'),
    ]) {
      sessionTest('文字已经处理过 ($name)：不再回来', (tester) async {
        await failCommit(tester);
        fcitx.error = null;
        await tester.tap(find.text(button));
        await run(tester, 400);
        await openSettings(tester);
        await closeSettings(tester);
        expectHidden(position: null);
      });
    }

    sessionTest('正在复制时打开设置：不隐藏设置窗口，关闭后不再回来', (tester) async {
      await failCommit(tester);
      unawaited(controller.copyPreservedText());
      tray.onShowSettings!();
      await run(tester, 4000);
      expect(clipboard, [original]);
      expect(find.byType(SettingsWindow), findsOneWidget);
      expect(mapped, isTrue);
      await closeSettings(tester);
      expectHidden(position: null);
    });

    sessionTest('正在打开设置时点了重试：不上屏到设置窗口，文字还在', (tester) async {
      await failCommit(tester);
      tray.onShowSettings!();
      unawaited(controller.retrySubmit());
      await run(tester, 1000);
      expect(fcitx.sent, [original]);
      expect(mapped, isTrue);
      await closeSettings(tester);
      expectCard(find.text('"$original"'));
    });

    sessionTest('正在打开设置时点了放弃：设置窗口照常显示', (tester) async {
      await failCommit(tester);
      tray.onShowSettings!();
      await tester.pump();
      unawaited(controller.discardPreservedText());
      await run(tester, 1000);
      expect(find.byType(SettingsWindow), findsOneWidget);
      expect(mapped, isTrue);
      await closeSettings(tester);
      expectHidden(position: null);
    });

    sessionTest('重试进行中：不打开设置，重试照常完成', (tester) async {
      await failCommit(tester);
      fcitx.error = null;
      fcitx.gate = Completer();
      await tester.tap(find.text('重试提交'));
      await run(tester, 50);
      tray.onShowSettings!();
      await run(tester, 300);
      tray.onShowSettings!();
      await run(tester, 300);
      expect(find.byType(SettingsWindow), findsNothing);
      fcitx.gate!.complete();
      await run(tester, 300);
      expect(fcitx.sent, [original, original]);
      expectHidden();
    });

    for (final (error, button) in [
      (PipelineError.audioInitFailed, '刷新检测'),
      (PipelineError.modelNotReady, '重新下载'),
    ]) {
      sessionTest('没有文字的错误 (${error.name})：可能已在设置里解决，不再回来',
          (tester) async {
        // 更早一次失败留下的文字也不能冒出来
        await failCommit(tester);
        pipeline.startError = error;
        await press(tester);
        await run(tester, 300);
        expectCard(find.text(button));
        await openSettings(tester);
        await closeSettings(tester);
        expectHidden(position: null);
        await press(tester);
        await run(tester, 300);
        expectCard(find.text(button));
      });
    }

    sessionTest('关闭设置的同时按键：要么开始录音，要么卡片回来', (tester) async {
      for (var delay = 0; delay <= 120; delay += 10) {
        await failCommit(tester);
        final starts = pipeline.starts;
        await openSettings(tester);
        service.onConfigurationClose!();
        await run(tester, delay);
        unawaited(controller.toggle());
        await run(tester, 1000);
        if (pipeline.starts == starts) {
          expect(controller.state, HotkeyState.idle);
          expectCard(find.text('"$original"'));
        } else {
          expect(controller.state, HotkeyState.recording);
          expectDot(tester, OrbPhase.preparing);
          expect(find.text('重试提交'), findsNothing);
        }
        unawaited(controller.cancel());
        await run(tester, 300);
        expectHidden();
        fcitx
          ..sent.clear()
          ..error = null;
      }
    });

    sessionTest('卡片刚要回来就按键：新录音优先，旧卡片不再出现', (tester) async {
      await failCommit(tester);
      await openSettings(tester);
      mapGate = Completer();
      await closeSettings(tester);
      expect(mapped, isFalse);
      unawaited(controller.toggle());
      await run(tester, 50);
      mapGate!.complete();
      await run(tester, 500);
      expectDot(tester, OrbPhase.preparing);
      expect(pipeline.running, isTrue);
      expect(find.text('重试提交'), findsNothing);
    });

    sessionTest('窗口还在映射时取消，再打开设置：不记错大小，设置窗口不消失', (tester) async {
      mapGate = Completer();
      await press(tester);
      unawaited(controller.cancel());
      await run(tester, 50);
      tray.onShowSettings!();
      await run(tester, 50);
      mapGate!.complete();
      await run(tester, 1500);
      expect(find.byType(SettingsWindow), findsOneWidget);
      expect(mapped, isTrue);
      expect(service.isVisible, isTrue);
      expect(bounds.size, const Size(960, 820));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble(SettingsWindowGeometry.widthKey), isNull);
      expect(prefs.getDouble(SettingsWindowGeometry.heightKey), isNull);
      await closeSettings(tester);
      expectHidden(position: null);
    });
  });

  group('取消后托盘恢复', () {
    for (final cloud in [false, true]) {
      sessionTest('取消重试 (${cloud ? '云端' : '本地'})', (tester) async {
        pipeline.cloud = cloud;
        await failCommit(tester);
        expect(tray.currentStatus, TrayStatus.warning);
        fcitx
          ..error = null
          ..withoutFocus = 9;
        unawaited(controller.retrySubmit());
        await run(tester, 50);
        unawaited(controller.cancel());
        await run(tester, 300);
        expect(fcitx.sent, [original]);
        expectHidden();
      });
    }

    sessionTest('上次失败之后没有说话', (tester) async {
      await failCommit(tester);
      pipeline.transcript = '';
      await press(tester);
      await press(tester);
      await run(tester, 200);
      expect(fcitx.sent, [original]);
      expectHidden();
    });
  });

  group('流水线还在启动', () {
    setUp(() => expect(CancelKeyService.instance.isArmed, isFalse));

    sessionTest('启动之前就捕获 Esc', (tester) async {
      await speak(tester);
      expect(pipeline.armedAtStart, [true]);
      await press(tester);
      await run(tester, 100);
      expectHidden();
    });

    sessionTest('窗口还在映射就捕获 Esc，取消后放开', (tester) async {
      mapGate = Completer();
      await press(tester);
      expect(mapped, isFalse);
      expect(CancelKeyService.instance.isArmed, isTrue);
      unawaited(controller.cancel());
      await run(tester, 20);
      expect(CancelKeyService.instance.isArmed, isFalse);
      mapGate!.complete();
      await run(tester, 300);
      expect(pipeline.starts, 0);
      expectHidden();
    });

    sessionTest('圆点显示不出来：不录音，放开 Esc，下一次按键正常', (tester) async {
      showFails = true;
      Object? error;
      unawaited(controller.toggle().catchError((Object e) {
        error = e;
      }));
      await run(tester, 200);
      expect(error, isA<PlatformException>());
      expect(pipeline.starts, 0);
      expect(controller.state, HotkeyState.idle);
      expect(CancelKeyService.instance.isArmed, isFalse);
      showFails = false;
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent, [original]);
      expectHidden();
    });

    sessionTest('启动失败或抛异常：显示错误，放开 Esc', (tester) async {
      for (final fail in [
        () => pipeline.startError = PipelineError.audioInitFailed,
        () => pipeline.startException = StateError('x'),
      ]) {
        fail();
        await press(tester);
        await run(tester, 500);
        expect(CancelKeyService.instance.isArmed, isFalse);
        expect(controller.state, HotkeyState.idle);
        expect(tray.currentStatus, TrayStatus.error);
        expect(card, findsOneWidget);
        unawaited(controller.dismissError());
        await run(tester, 200);
        expectHidden();
      }
    });

    sessionTest('取消后再按键：马上出现圆点，等旧的启动结束后录音', (tester) async {
      pipeline.startGate = Completer();
      await press(tester);
      unawaited(controller.cancel());
      await run(tester, 100);
      expectHidden();

      // 连按几次也只有一次生效
      for (var i = 0; i < 3; i++) {
        unawaited(controller.toggle());
      }
      await run(tester, 100);
      expectDot(tester, OrbPhase.preparing);
      expect(CancelKeyService.instance.isArmed, isTrue);
      expect(pipeline.starts, 1);

      final old = pipeline.startGate!;
      pipeline.startGate = Completer();
      old.complete();
      await run(tester, 100);
      expect(pipeline.starts, 2);
      expect(CancelKeyService.instance.isArmed, isTrue,
          reason: '旧的启动返回时不能放开新录音的 Esc');
      // 旧的按键已经返回，新的仍在处理：这次按键不能同时执行
      unawaited(controller.toggle());
      await run(tester, 100);
      expect(controller.state, HotkeyState.recording);

      pipeline.startGate!.complete();
      await run(tester, 100);
      expect(pipeline.starts, 2);
      expect(pipeline.overlapped, isFalse);
      pipeline.ready.complete();
      await run(tester, 20);
      expectDot(tester, OrbPhase.recording);
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent, [original]);
      expectHidden();
    });

    sessionTest('反复按键和取消：最后一次取消后麦克风关着', (tester) async {
      pipeline.startGate = Completer();
      for (var i = 0; i < 4; i++) {
        await press(tester);
        expectDot(tester, OrbPhase.preparing);
        unawaited(controller.cancel());
        await run(tester, 100);
        expectHidden();
      }
      pipeline.startGate!.complete();
      await run(tester, 300);
      expect(pipeline.starts, 1);
      expect(pipeline.running, isFalse);
      expectHidden();
    });

    sessionTest('云端上屏途中取消：再按键不被忽略', (tester) async {
      pipeline.cloud = true;
      fcitx.gate = Completer();
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      unawaited(controller.cancel());
      await run(tester, 100);
      expectHidden();
      await press(tester);
      expectDot(tester, OrbPhase.preparing);
      fcitx.gate!.complete();
      await run(tester, 100);
      expectDot(tester, OrbPhase.preparing);
      expect(fcitx.sent, [original]);
    });
  });

  group('窗口显示不出来', () {
    /// 上屏之后的状态照常写好，下一次按键可以录音
    Future<void> recovers(WidgetTester tester) async {
      expect(controller.state, HotkeyState.idle);
      showFails = false;
      fcitx
        ..available = true
        ..error = null
        ..connectError = null
        ..sent.clear();
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent, [original]);
      expectHidden();
    }

    sessionTest('复制失败：说明是复制失败，不说成 Fcitx5 出错', (tester) async {
      final seen = <CapsuleStateData>[];
      final sub = states.stream.listen(seen.add);
      await speak(tester);
      fcitx.available = false;
      clipboardFails = true;
      await press(tester);
      await run(tester, 300);
      unawaited(sub.cancel());
      clipboardFails = false;
      expect(seen.last.state, CapsuleState.error);
      expect(seen.last.preservedText, original);
      expect(seen.last.displayMessage, isNot(contains('Fcitx5')));
      expect(seen.last.displayMessage,
          LanguageService.instance.tr('error_copy_failed'));
    });

    sessionTest('上屏失败：错误、文字和托盘都写好', (tester) async {
      final seen = <CapsuleStateData>[];
      final sub = states.stream.listen(seen.add);
      await speak(tester);
      fcitx.error = FcitxError.sendFailed;
      showFails = true;
      await press(tester);
      await run(tester, 300);
      unawaited(sub.cancel());
      expect(seen.last.errorType, CapsuleErrorType.socketError);
      expect(seen.last.preservedText, original);
      expect(controller.preservedText, original);
      expect(tray.currentStatus, TrayStatus.warning);
      await recovers(tester);
    });

    for (final (name, setUp) in [
      ('连接不上', () => fcitx.connectError = FcitxError.reconnectFailed),
      ('其他异常', () => fcitx.error = StateError('x')),
      (
        'GNOME 扩展没有确认',
        () {
          fcitx.available = false;
          gnome
            ..available = true
            ..reply = 'ERR';
        }
      ),
    ]) {
      sessionTest('要提示已复制 ($name)：仍然复制', (tester) async {
        await speak(tester);
        setUp();
        showFails = true;
        await press(tester);
        await run(tester, 300);
        expect(clipboard, [original]);
        await recovers(tester);
      });
    }

    sessionTest('关闭设置后卡片显示不出来：不抛异常，文字还在', (tester) async {
      await failCommit(tester);
      tray.onShowSettings!();
      await run(tester, 1000);
      showFails = true;
      service.onConfigurationClose!();
      await run(tester, 1000);
      expect(controller.preservedText, original);
      await recovers(tester);
    });

    sessionTest('隐藏失败：照常上屏，不停在提交中', (tester) async {
      await speak(tester);
      hideFails = true;
      await press(tester);
      await run(tester, 200);
      expect(fcitx.sent, [original]);
      expect(controller.state, HotkeyState.idle);
      hideFails = false;
    });
  });

  group('隐藏期间开始新录音', () {
    /// 隐藏卡住时执行 [close]，再开始录音；放行后新录音不受影响
    Future<void> restartWhile(
        WidgetTester tester, Future<void> Function() close) async {
      final starts = pipeline.starts;
      hideGate = Completer();
      unawaited(close());
      await run(tester, 50);
      unawaited(controller.show());
      await run(tester, 50);
      hideGate!.complete();
      await run(tester, 500);
      expect(pipeline.starts, starts + 1);
      expectDot(tester, OrbPhase.preparing);
      pipeline.ready.complete();
      await run(tester, 20);
      expectDot(tester, OrbPhase.recording);
      pipeline.results.add('新的一句');
      await run(tester, 100);
      expectCard(find.text('新的一句'));
      fcitx.error = null;
      pipeline.transcript = '新的一句';
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent.last, '新的一句');
      expectHidden();
    }

    sessionTest('放弃', (tester) async {
      await failCommit(tester);
      await restartWhile(tester, controller.discardPreservedText);
    });

    sessionTest('关闭错误', (tester) async {
      await failCommit(tester);
      await restartWhile(tester, controller.dismissError);
    });

    sessionTest('收尾时按 Esc', (tester) async {
      pipeline.stopGate = Completer();
      await speak(tester);
      await press(tester);
      await restartWhile(tester, () async {
        unawaited(controller.cancel());
        pipeline.stopGate!.complete();
      });
      expect(fcitx.sent, ['新的一句']);
    });

    sessionTest('空闲时收到隐藏命令', (tester) async {
      fcitx.available = false;
      await speak(tester);
      await press(tester);
      expectCard(copied);
      await run(tester, 500);
      fcitx.available = true;
      await restartWhile(tester, controller.hide);
    });

    sessionTest('重试提交等待期间：重试的文字先上屏，不混进新录音', (tester) async {
      await failCommit(tester);
      fcitx.error = null;
      await restartWhile(tester, controller.retrySubmit);
      expect(fcitx.sent, [original, original, '新的一句']);
      expect(pipeline.sentAtStart, [0, 2]);
    });
  });

  group('提交中再次开始录音', () {
    /// 按住说话：按下发 show，松开发 hide。云端没有实时文字，只有圆点
    Future<void> hold(WidgetTester tester, [String text = original]) async {
      unawaited(controller.show());
      await run(tester, 100);
      expectDot(tester, OrbPhase.preparing);
      pipeline.transcript = text;
      pipeline.ready.complete();
      await run(tester, 20);
      if (pipeline.cloud) return;
      pipeline.results.add(text);
      await run(tester, 100);
      expectCard(find.text(text));
    }

    void expectWaiting(WidgetTester tester) {
      expect(pipeline.starts, 1, reason: '上一段还没上屏，不能开始');
      expect(controller.state, HotkeyState.submitting);
      if (pipeline.running) {
        expect(tester.widget<VoiceOrb>(orb.first).phase, OrbPhase.processing);
        if (pipeline.cloud) expectDot(tester, OrbPhase.processing);
      }
      expect(pipeline.cancels, 0, reason: '不能取消识别或上传');
    }

    /// 停在提交的某一步，返回放行的方法
    Future<void Function()> stopAt(WidgetTester tester, String stage,
        [void Function()? release]) async {
      final Completer<void> gate = Completer();
      switch (stage) {
        case '识别':
          pipeline.stopGate = gate;
        case '等待焦点':
          // 约 80 毫秒后恢复
          fcitx.withoutFocus = 4;
        case '发送':
          fcitx.gate = gate;
      }
      (release ?? () => unawaited(controller.hide()))();
      await run(tester, stage == '发送' ? 200 : 50);
      expect(controller.state, HotkeyState.submitting);
      expect(fcitx.sent, stage == '发送' ? [original] : isEmpty);
      return gate.complete;
    }

    for (final cloud in [false, true]) {
      final engine = cloud ? 'DeepSeek' : '本地';
      for (final stage in ['识别', '等待焦点', '发送']) {
        for (final (owner, stop) in [
          ('松开', () => unawaited(controller.hide())),
          ('切换键', () => unawaited(controller.toggle())),
        ]) {
          sessionTest('$engine，$stage时按两次，$owner结束：上屏一次，再开始一次',
              (tester) async {
            pipeline.cloud = cloud;
            await hold(tester);
            final finishStage = await stopAt(tester, stage, stop);
            unawaited(controller.show());
            await run(tester, 10);
            unawaited(controller.show());
            await run(tester, 10);
            expectWaiting(tester);
            finishStage();
            await run(tester, 300);
            expect(fcitx.sent, [original]);
            expect(fcitx.mappedWhenSent, [false]);
            expect(pipeline.starts, 2);
            expect(pipeline.sentAtStart, [0, 1], reason: '先上屏再录音');
            expect(pipeline.overlapped, isFalse);
            expect(pipeline.cancels, 0);
            expectDot(tester, OrbPhase.preparing);
            expect(CancelKeyService.instance.isArmed, isTrue);

            pipeline.stopGate = fcitx.gate = null;
            pipeline.transcript = '第二句';
            unawaited(controller.toggle());
            await run(tester, 300);
            expect(fcitx.sent, [original, '第二句'], reason: '新录音可以用按键结束');
            expect(pipeline.starts, 2);
            expectHidden();
          });
        }

        sessionTest('$engine，$stage时很快按下又松开：照常上屏，不录音，没有窗口',
            (tester) async {
          pipeline.cloud = cloud;
          await hold(tester);
          final finishStage = await stopAt(tester, stage);
          for (var i = 0; i < 2; i++) {
            unawaited(controller.show());
            await run(tester, 10);
            unawaited(controller.hide());
            await run(tester, 10);
          }
          finishStage();
          await run(tester, 500);
          expect(fcitx.sent, [original]);
          // 最后一次按下可能赶上提交刚结束：麦克风马上打开，松开后放弃
          expect(pipeline.starts, 1 + pipeline.cancels);
          expect(pipeline.running, isFalse);
          expectHidden();
        });

        sessionTest('$engine，$stage时按下后 Esc：不再录音', (tester) async {
          pipeline.cloud = cloud;
          await hold(tester);
          final finishStage = await stopAt(tester, stage);
          unawaited(controller.show());
          await run(tester, 10);
          expect(CancelKeyService.instance.isArmed, isTrue,
              reason: '等待期间 Esc 要能取消');
          unawaited(controller.cancel());
          await run(tester, 10);
          if (!(cloud && stage == '识别')) finishStage();
          await run(tester, 500);
          expect(fcitx.sent, stage == '发送' ? [original] : isEmpty);
          expect(clipboard, isEmpty);
          expect(pipeline.starts, 1);
          expectHidden();
        });
      }

      sessionTest('$engine，等待期间按切换键：忽略，仍然开始录音', (tester) async {
        pipeline.cloud = cloud;
        await hold(tester);
        final finishStage = await stopAt(tester, '识别');
        unawaited(controller.show());
        await run(tester, 10);
        unawaited(controller.toggle());
        await run(tester, 10);
        expectWaiting(tester);
        finishStage();
        await run(tester, 300);
        expect(fcitx.sent, [original]);
        expect(pipeline.starts, 2);
        expectDot(tester, OrbPhase.preparing);
      });

      sessionTest('$engine，等待期间打开设置：照常上屏，不录音', (tester) async {
        pipeline.cloud = cloud;
        await hold(tester);
        final finishStage = await stopAt(tester, '识别');
        unawaited(controller.show());
        await run(tester, 10);
        tray.onShowSettings!();
        await run(tester, 10);
        finishStage();
        await run(tester, 500);
        expect(fcitx.sent, [original]);
        expect(pipeline.starts, 1);
        expectHidden();
        tray.onShowSettings!();
        await run(tester, 1000);
        expect(find.byType(SettingsWindow), findsOneWidget);
        service.onConfigurationClose!();
        await run(tester, 1000);
        expect(pipeline.starts, 1);
        expectHidden(position: null);
      });

      sessionTest('$engine，按住、松开、按住、松开、按住：最后一次按住有效', (tester) async {
        pipeline.cloud = cloud;
        await hold(tester);
        final finishStage = await stopAt(tester, '识别');
        unawaited(controller.show());
        unawaited(controller.hide());
        unawaited(controller.show());
        await run(tester, 10);
        finishStage();
        await run(tester, 300);
        expect(fcitx.sent, [original]);
        expect(pipeline.starts, 2);
        expectDot(tester, OrbPhase.preparing);
      });
    }

    sessionTest('松开正好在提交结束前后：不留窗口，麦克风关掉', (tester) async {
      for (var delay = 0; delay <= 200; delay += 10) {
        final before = pipeline.starts;
        fcitx.sent.clear();
        pipeline.startGate = null;
        await hold(tester);
        unawaited(controller.hide());
        await run(tester, 20);
        pipeline.startGate = Completer();
        unawaited(controller.show());
        await run(tester, delay);
        pipeline.transcript = '';
        unawaited(controller.hide());
        await run(tester, 100);
        pipeline.startGate!.complete();
        await run(tester, 500);
        expect(fcitx.sent, [original], reason: '$delay ms');
        expect(pipeline.running, isFalse, reason: '$delay ms');
        expect(pipeline.starts, lessThanOrEqualTo(before + 2));
        expectHidden();
      }
    });

    sessionTest('退出应用：之后什么都不开始', (tester) async {
      await hold(tester);
      final finishStage = await stopAt(tester, '识别');
      unawaited(controller.show());
      await run(tester, 10);
      unawaited(controller.dispose());
      await run(tester, 10);
      finishStage();
      await run(tester, 500);
      expect(pipeline.starts, 1);
    });

    sessionTest('正在退出、还没轮到释放控制器：也不开始', (tester) async {
      await hold(tester);
      final finishStage = await stopAt(tester, '识别');
      unawaited(controller.show());
      await run(tester, 10);
      controller.dropPendingStart();
      finishStage();
      await run(tester, 500);
      expect(fcitx.sent, [original]);
      expect(pipeline.starts, 1);
      expectHidden();
    });

    sessionTest('重试提交时按下：重试只发一次，再开始录音', (tester) async {
      await failCommit(tester);
      fcitx.error = null;
      fcitx.gate = Completer();
      await tester.tap(find.text('重试提交'));
      await run(tester, 50);
      unawaited(controller.show());
      await run(tester, 200);
      expect(pipeline.starts, 1);
      fcitx.gate!.complete();
      await run(tester, 300);
      expect(fcitx.sent, [original, original]);
      expect(pipeline.sentAtStart, [0, 2]);
      expectDot(tester, OrbPhase.preparing);
    });

    sessionTest('没有说话：直接开始新录音', (tester) async {
      await hold(tester);
      pipeline.transcript = '';
      final finishStage = await stopAt(tester, '识别');
      unawaited(controller.show());
      await run(tester, 10);
      finishStage();
      await run(tester, 300);
      expect(fcitx.sent, isEmpty);
      expect(pipeline.starts, 2);
      expectDot(tester, OrbPhase.preparing);
    });

    for (final (name, setUp) in [
      ('没有插件', () => fcitx.available = false),
      ('连接不上', () => fcitx.connectError = FcitxError.reconnectFailed),
    ]) {
      sessionTest('上一段进了剪贴板 ($name)：照常开始，旧计时器不隐藏新录音', (tester) async {
        setUp();
        await hold(tester);
        final finishStage = await stopAt(tester, '识别');
        unawaited(controller.show());
        await run(tester, 10);
        finishStage();
        await run(tester, 600);
        expect(clipboard, [original]);
        expect(pipeline.starts, 2);
        await run(tester, 3000);
        expect(mapped, isTrue);
        expect(controller.state, HotkeyState.recording);
        expect(tester.widget<VoiceOrb>(orb.first).phase, OrbPhase.preparing);
        expect(copied, findsNothing);
      });
    }

    sessionTest('GNOME 扩展上屏时按下：上屏一次再开始', (tester) async {
      fcitx.available = false;
      gnome.available = true;
      gnome.gate = Completer();
      await hold(tester);
      unawaited(controller.hide());
      await run(tester, 200);
      unawaited(controller.show());
      await run(tester, 50);
      expect(pipeline.starts, 1);
      gnome.gate!.complete();
      await run(tester, 300);
      expect(gnome.sent, [original]);
      expect(clipboard, isEmpty);
      expect(pipeline.sentAtStart, [0, 1]);
      expectDot(tester, OrbPhase.preparing);
    });

    sessionTest('上屏失败：卡片优先，不开始新录音，文字还能重试', (tester) async {
      await hold(tester);
      fcitx.error = FcitxError.sendFailed;
      final finishStage = await stopAt(tester, '识别');
      unawaited(controller.show());
      await run(tester, 10);
      finishStage();
      await run(tester, 800);
      expectCard(find.text('"$original"'));
      unawaited(controller.hide());
      await run(tester, 300);
      expect(pipeline.starts, 1);
      expect(CancelKeyService.instance.isArmed, isFalse);
      fcitx.error = null;
      await tester.tap(find.text('重试提交'));
      await run(tester, 400);
      expect(fcitx.sent, [original, original]);
      expect(pipeline.starts, 1);
      expectHidden();
    });

    sessionTest('DeepSeek 识别失败：先让用户看到错误，不开始新录音', (tester) async {
      pipeline.cloud = true;
      pipeline.stopError = const DeepSeekException('timeout');
      await hold(tester);
      final finishStage = await stopAt(tester, '识别');
      unawaited(controller.show());
      await run(tester, 10);
      finishStage();
      await run(tester, 300);
      expectCard(find.text(const DeepSeekException('timeout').message(true)));
      expect(pipeline.starts, 1);
      pipeline.stopError = null;
      pipeline.stopGate = null;
      await press(tester);
      expect(pipeline.starts, 2);
    });

    for (final cloud in [false, true]) {
      final message =
          cloud ? const DeepSeekException('timeout').message(true) : '识别出错，请重试';

      /// 停在没有按钮的错误上，说话键还按着
      Future<void> failWhileHeld(WidgetTester tester) async {
        pipeline
          ..cloud = cloud
          ..stopError = cloud
              ? const DeepSeekException('timeout')
              : StateError('native');
        unawaited(controller.show());
        await run(tester, 100);
        final finishStage = await stopAt(tester, '识别');
        unawaited(controller.show());
        await run(tester, 10);
        finishStage();
        await run(tester, 300);
        expectCard(find.text(message));
        pipeline.stopError = pipeline.stopGate = null;
      }

      sessionTest('$message：松开没有开始的说话键不关掉它，照常显示 8 秒', (tester) async {
        await failWhileHeld(tester);
        unawaited(controller.hide());
        await run(tester, 7300);
        expectCard(find.text(message));
        await run(tester, 900);
        expectHidden();
        expect(pipeline.starts, 1);
      });

      sessionTest('$message：松开之后再收到隐藏命令照常关掉', (tester) async {
        await failWhileHeld(tester);
        unawaited(controller.hide());
        await run(tester, 100);
        unawaited(controller.hide());
        await run(tester, 200);
        expectHidden();
      });

      sessionTest('$message：没有按着说话键时，隐藏命令照常关掉', (tester) async {
        pipeline
          ..cloud = cloud
          ..stopError = cloud
              ? const DeepSeekException('timeout')
              : StateError('native');
        await press(tester);
        await press(tester);
        await run(tester, 200);
        expectCard(find.text(message));
        unawaited(controller.hide());
        await run(tester, 200);
        expectHidden();
      });

      sessionTest('$message：还按着时 Esc 马上关掉', (tester) async {
        await failWhileHeld(tester);
        unawaited(controller.cancel());
        await run(tester, 200);
        expectHidden();
        unawaited(controller.hide());
        await run(tester, 200);
        expectHidden();
      });

      sessionTest('$message：松开再按下，开始新录音，松开就上屏', (tester) async {
        await failWhileHeld(tester);
        unawaited(controller.hide());
        await run(tester, 100);
        unawaited(controller.show());
        await run(tester, 200);
        expectDot(tester, OrbPhase.preparing);
        unawaited(controller.hide());
        await run(tester, 300);
        expect(fcitx.sent, [original]);
        expectHidden();
      });
    }

    sessionTest('一直按着到 DeepSeek 120 秒上限后失败：松开不关掉错误', (tester) async {
      pipeline
        ..cloud = true
        ..stopError = const DeepSeekException('timeout');
      unawaited(controller.show());
      await run(tester, 100);
      await tester.pump(const Duration(seconds: 120));
      await run(tester, 300);
      final message = find.text(const DeepSeekException('timeout').message(true));
      expectCard(message);
      unawaited(controller.hide());
      await run(tester, 7000);
      expectCard(message);
      await run(tester, 1200);
      expectHidden();
    });

    sessionTest('收尾时麦克风断开：卡片和文字留着，不开始新录音', (tester) async {
      await hold(tester);
      final finishStage = await stopAt(tester, '识别');
      unawaited(controller.show());
      await run(tester, 10);
      pipeline.endpoints.add(EndpointEvent(
        finalText: original,
        isVadTriggered: false,
        durationMs: 1000,
        latencyStats: LatencyStats.empty(),
        isDeviceLost: true,
      ));
      await run(tester, 10);
      pipeline.transcript = '';
      finishStage();
      await run(tester, 600);
      expectCard(find.text('"$original"'));
      expectCard(find.text('复制文本'));
      expect(pipeline.starts, 1);

      // 之后的会话不受那次按下影响：上屏前把 Esc 还给应用
      pipeline.stopGate = null;
      pipeline.transcript = original;
      await press(tester);
      await press(tester);
      await run(tester, 200);
      expect(fcitx.sent, [original]);
      expect(fcitx.armedWhenSent, [false]);
      expect(pipeline.starts, 2);
      expectHidden();
    });

    for (final (name, setUp) in [
      ('GNOME 探测', () => gnome.probeGate = Completer<void>()),
      ('连接 Fcitx5', () {
        fcitx
          ..available = true
          ..connectError = FcitxError.reconnectFailed
          ..connectGate = Completer<void>();
      }),
      ('GNOME 上屏', () {
        gnome
          ..available = true
          ..reply = 'ERR: no focused window'
          ..gate = Completer<void>();
      }),
    ]) {
      sessionTest('$name时按下后 Esc，之后没有上屏：文字作废，不进剪贴板', (tester) async {
        fcitx.available = false;
        setUp();
        await hold(tester);
        unawaited(controller.hide());
        await run(tester, 200);
        unawaited(controller.show());
        await run(tester, 10);
        unawaited(controller.cancel());
        await run(tester, 10);
        for (final gate in [gnome.probeGate, fcitx.connectGate, gnome.gate]) {
          gate?.complete();
        }
        await run(tester, 500);
        expect(clipboard, isEmpty);
        expect(pipeline.starts, 1);
        expectHidden();
      });
    }

    for (final cloud in [false, true]) {
      final engine = cloud ? 'DeepSeek' : '本地';
      for (final connects in [true, false]) {
        sessionTest('$engine，连接 Fcitx5 时执行取消命令，之后${connects ? '连上了' : '连不上'}：文字作废',
            (tester) async {
          pipeline.cloud = cloud;
          gnome.available = true;
          fcitx.connectGate = Completer();
          if (!connects) fcitx.connectError = FcitxError.reconnectFailed;
          await hold(tester);
          unawaited(controller.hide());
          await run(tester, 200);
          unawaited(controller.cancel());
          await run(tester, 10);
          expect(controller.state,
              cloud ? HotkeyState.idle : HotkeyState.submitting);
          if (cloud) {
            // 旧的还在连接，已经在说下一段
            await hold(tester, '第二句');
          }
          fcitx.connectGate!.complete();
          await run(tester, 500);
          expect(fcitx.sent, isEmpty);
          expect(gnome.sent, isEmpty);
          expect(clipboard, isEmpty);
          fcitx.connectError = null;
          if (!cloud) {
            expectHidden();
            await hold(tester, '第二句');
          }
          expect(controller.state, HotkeyState.recording);
          unawaited(controller.hide());
          await run(tester, 300);
          expect(fcitx.sent, ['第二句']);
          expectHidden();
        });
      }

      sessionTest('$engine，重试提交连接时执行取消命令：不上屏，没有卡片', (tester) async {
        await failCommit(tester);
        pipeline.cloud = cloud;
        fcitx
          ..error = null
          ..connectGate = Completer();
        await tester.tap(find.text('重试提交'));
        await run(tester, 200);
        unawaited(controller.cancel());
        await run(tester, 10);
        fcitx.connectGate!.complete();
        await run(tester, 500);
        expect(fcitx.sent, [original], reason: '只有第一次失败的那次');
        expect(clipboard, isEmpty);
        expectHidden();
      });
    }

    for (final (name, setUp) in [
      ('连不上', () => fcitx.connectError = FcitxError.reconnectFailed),
      ('其他异常', () => fcitx.error = StateError('x')),
      (
        'GNOME 扩展没有确认',
        () {
          fcitx.available = false;
          gnome
            ..available = true
            ..reply = 'ERR';
        }
      ),
    ]) {
      sessionTest('准备复制、窗口还没出来时执行取消命令 ($name)：不动剪贴板', (tester) async {
        setUp();
        await hold(tester);
        mapGate = Completer();
        unawaited(controller.hide());
        await run(tester, 300);
        expect(clipboard, isEmpty);
        unawaited(controller.cancel());
        await run(tester, 10);
        mapGate!.complete();
        await run(tester, 500);
        expect(clipboard, isEmpty);
        expectHidden();
      });
    }

    sessionTest('润色之后连接时执行取消命令：照常上屏', (tester) async {
      fcitx.connectGate = Completer();
      await hold(tester);
      unawaited(controller.toggle(mode: SubmitMode.polish));
      await run(tester, 100);
      polisher.gate!
          .complete(const PolishOutcome(text: polished, usedOriginal: false));
      await run(tester, 200);
      unawaited(controller.cancel());
      await run(tester, 10);
      fcitx.connectGate!.complete();
      await run(tester, 300);
      expect(fcitx.sent, [polished]);
      expectHidden();
    });

    for (final (name, drop) in [
      ('松开', () => unawaited(controller.hide())),
      ('打开设置', () => tray.onShowSettings!()),
    ]) {
      for (final retry in [false, true]) {
        sessionTest('${retry ? '重试' : '发送'}时按下又$name：马上还回 Esc', (tester) async {
          if (retry) {
            await failCommit(tester);
            fcitx.error = null;
            fcitx.gate = Completer();
            await tester.tap(find.text('重试提交'));
            await run(tester, 200);
          } else {
            await hold(tester);
            await stopAt(tester, '发送');
          }
          expect(CancelKeyService.instance.isArmed, isFalse);
          unawaited(controller.show());
          await run(tester, 10);
          expect(CancelKeyService.instance.isArmed, isTrue);
          drop();
          await run(tester, 10);
          expect(controller.state, HotkeyState.submitting);
          expect(CancelKeyService.instance.isArmed, isFalse,
              reason: '文字已经在发送，Esc 属于用户的应用');
        });
      }
    }

    sessionTest('识别时按下又松开：Esc 仍能作废这一段', (tester) async {
      await hold(tester);
      final finishStage = await stopAt(tester, '识别');
      unawaited(controller.show());
      unawaited(controller.hide());
      await run(tester, 10);
      expect(CancelKeyService.instance.isArmed, isTrue);
      unawaited(controller.cancel());
      finishStage();
      await run(tester, 300);
      expect(fcitx.sent, isEmpty);
      expectHidden();
    });

    sessionTest('Esc 之后很快按下又松开：取消还没完成也不会录音', (tester) async {
      await hold(tester);
      hideGate = Completer();
      unawaited(controller.cancel());
      await run(tester, 10);
      unawaited(controller.show());
      await run(tester, 10);
      unawaited(controller.hide());
      await run(tester, 10);
      hideGate!.complete();
      await run(tester, 500);
      expect(pipeline.starts, 1);
      expectHidden();
    });

    sessionTest('Esc、按下、再 Esc：取消还没完成也不会录音', (tester) async {
      await hold(tester);
      hideGate = Completer();
      unawaited(controller.cancel());
      await run(tester, 10);
      unawaited(controller.show());
      await run(tester, 10);
      unawaited(controller.cancel());
      await run(tester, 10);
      hideGate!.complete();
      await run(tester, 500);
      expect(pipeline.starts, 1);
      expectHidden();
    });

    sessionTest('润色键结束，识别时按下：润色照常，上屏后开始录音', (tester) async {
      await hold(tester);
      final finishStage = await stopAt(tester, '识别',
          () => unawaited(controller.toggle(mode: SubmitMode.polish)));
      unawaited(controller.show());
      await run(tester, 10);
      finishStage();
      await run(tester, 100);
      expectCard(find.text('正在润色…'));
      polisher.gate!
          .complete(const PolishOutcome(text: polished, usedOriginal: false));
      await run(tester, 300);
      expect(fcitx.sent, [polished]);
      expect(pipeline.sentAtStart, [0, 1]);
      expectDot(tester, OrbPhase.preparing);
    });

    for (final (name, stop) in [
      ('Esc', controller.cancel),
      ('松开', controller.hide),
    ]) {
      sessionTest('等待期间进入润色，再$name：取消待开始，文字照常上屏', (tester) async {
        await hold(tester);
        final finishStage = await stopAt(tester, '识别',
            () => unawaited(controller.toggle(mode: SubmitMode.polish)));
        unawaited(controller.show());
        await run(tester, 10);
        finishStage();
        await run(tester, 100);
        unawaited(stop());
        await run(tester, 10);
        if (name == '松开') {
          polisher.gate!.complete(
              const PolishOutcome(text: polished, usedOriginal: false));
        }
        await run(tester, 400);
        expect(fcitx.sent, [name == 'Esc' ? original : polished]);
        expect(pipeline.starts, 1);
        expectHidden();
      });
    }
  });

  group('某一步一直不返回', () {
    sessionTest('剪贴板：文字留在卡片里，控制器可用', (tester) async {
      fcitx.available = false;
      clipboardGate = Completer();
      await speak(tester);
      await press(tester);
      await run(tester, 4000);
      expectCard(find.text('"$original"'));
      expectCard(find.text('重试提交'));
      expect(controller.state, HotkeyState.idle);
      clipboardGate!.complete();
      await run(tester, 3000);
      expectCard(find.text('"$original"'));
    });

    sessionTest('隐藏窗口：照常上屏一次', (tester) async {
      await speak(tester);
      hideGate = Completer();
      await press(tester);
      await run(tester, 4000);
      expect(fcitx.sent, [original]);
      expect(controller.state, HotkeyState.idle);
      hideGate!.complete();
      await run(tester, 500);
      expect(fcitx.sent, [original]);
      expectHidden();
    });
  });

  group('收尾识别抛异常', () {
    for (final (name, stop) in [
      ('切换键', controller.toggle),
      ('松开', controller.hide),
    ]) {
      sessionTest('$name结束，已有文字：留在卡片里，可以重试，放开 Esc', (tester) async {
        await speak(tester);
        pipeline.stopError = const FormatException('native', original);
        unawaited(stop());
        await run(tester, 12000);
        expectCard(find.text('识别出错，已保留识别出的文字'));
        expectCard(find.text('"$original"'));
        expect(controller.state, HotkeyState.idle);
        expect(CancelKeyService.instance.isArmed, isFalse);
        expect(tray.currentStatus, TrayStatus.warning);
        expect(fcitx.sent, isEmpty);
        pipeline.stopError = null;
        await tester.tap(find.text('重试提交'));
        await run(tester, 400);
        expect(fcitx.sent, [original]);
        expectHidden();
        await speak(tester);
        await press(tester);
        await run(tester, 100);
        expect(fcitx.sent, [original, original]);
        expectHidden();
      });
    }

    sessionTest('还没有文字：提示错误，到时消失，可以再录', (tester) async {
      await press(tester);
      pipeline.stopError = StateError('native');
      await press(tester);
      await run(tester, 200);
      expectCard(find.text('识别出错，请重试'));
      expect(CancelKeyService.instance.isArmed, isFalse);
      await run(tester, 8500);
      expectHidden();
      pipeline.stopError = null;
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent, [original]);
    });

    sessionTest('英文界面的提示也是英文', (tester) async {
      LanguageService.instance.localeNotifier.value = const Locale('en');
      addTearDown(() => LanguageService.instance.localeNotifier.value =
          const Locale('zh'));
      await speak(tester);
      pipeline.stopError = StateError('native');
      await press(tester);
      await run(tester, 300);
      expectCard(find.text('Recognition failed. Recognized text was kept'));
    });

    sessionTest('已经按了 Esc：照常作废，不提示', (tester) async {
      pipeline.stopGate = Completer();
      await speak(tester);
      await press(tester);
      unawaited(controller.cancel());
      pipeline.stopError = StateError('native');
      pipeline.stopGate!.complete();
      await run(tester, 300);
      expectHidden();
    });
  });

  group('没有按钮的错误', () {
    sessionTest('8 秒后消失，之后可以正常录音', (tester) async {
      await failDeepSeek(tester);
      await run(tester, 7500);
      expectCard(find.text(const DeepSeekException('timeout').message(true)));
      await run(tester, 600);
      expectHidden();
      pipeline.stopError = null;
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      expect(fcitx.sent, [original]);
      expectHidden();
    });

    sessionTest('快要消失时按键：新录音的圆点不被隐藏', (tester) async {
      await failDeepSeek(tester);
      await run(tester, 7650);
      pipeline.stopError = null;
      await press(tester);
      expectDot(tester, OrbPhase.preparing);
      await run(tester, 9000);
      expectDot(tester, OrbPhase.preparing);
      expect(pipeline.running, isTrue);
    });

    sessionTest('正在自动隐藏时按键：新录音不受影响', (tester) async {
      await failDeepSeek(tester);
      pipeline.stopError = null;
      hideGate = Completer();
      await run(tester, 8100);
      await press(tester);
      hideGate!.complete();
      await run(tester, 500);
      expectDot(tester, OrbPhase.preparing);
      pipeline.ready.complete();
      await run(tester, 20);
      expectDot(tester, OrbPhase.recording);
    });

    sessionTest('期间打开设置：设置窗口不会被隐藏', (tester) async {
      await failDeepSeek(tester);
      await run(tester, 5000);
      TrayService.instance.onShowSettings!();
      await run(tester, 9000);
      expect(find.byType(SettingsWindow), findsOneWidget);
      expect(mapped, isTrue);
      service.onConfigurationClose!();
      await run(tester, 1000);
      expect(mapped, isFalse);
    });

    sessionTest('Esc 马上关闭', (tester) async {
      await failDeepSeek(tester);
      unawaited(controller.cancel());
      await run(tester, 100);
      expectHidden();
    });

    sessionTest('英文界面同样消失', (tester) async {
      LanguageService.instance.localeNotifier.value = const Locale('en');
      addTearDown(() => LanguageService.instance.localeNotifier.value =
          const Locale('zh'));
      pipeline.cloud = true;
      pipeline.stopError = const DeepSeekException('auth');
      await speak(tester);
      await press(tester);
      await run(tester, 100);
      expectCard(find.text(const DeepSeekException('auth').message(false)));
      await run(tester, 8100);
      expectHidden();
    });

    for (final (error, button) in [
      (PipelineError.audioInitFailed, '刷新检测'),
      (PipelineError.modelNotReady, '重新下载'),
    ]) {
      sessionTest('有按钮的错误一直等用户 (${error.name})', (tester) async {
        pipeline.startError = error;
        await press(tester);
        await run(tester, 12000);
        expectCard(find.text(button));
      });
    }
  });

  group('麦克风没有反应', () {
    late StallingCapture mic;
    late ListeningEngine engine;
    late _Cloud cloud;
    late _CloudEngine cloudEngine;

    /// 用真实的流水线，时限也是真实的
    void useRealPipeline({bool online = false}) {
      mic = StallingCapture();
      engine = ListeningEngine()..log = mic.log;
      cloud = _Cloud();
      cloudEngine = _CloudEngine(cloud);
      pipeline.cloud = online;
      final real = AudioInferencePipeline(
          audioCapture: mic,
          asrEngine: online ? cloudEngine : engine,
          modelManager: _ReadyModelManager(),
          vadConfig: const VadConfig(autoStopOnEndpoint: false));
      pipeline.useReal(real);
      addTearDown(() => calloc.free(mic.memory));
    }

    /// 在假时钟里放开所有卡住的调用并停掉录音
    Future<void> release(WidgetTester tester) async {
      for (final gate in [mic.openGate, mic.readGate]) {
        if (gate?.isCompleted == false) gate!.complete();
      }
      mic.openGate = mic.readGate = null;
      mic.readFails = mic.lost = false;
      if (cloud.gate?.isCompleted == false) cloud.gate!.complete();
      unawaited(pipeline.real!.cancel());
      await run(tester, 500);
      unawaited(pipeline.real!.dispose());
      await run(tester, 500);
      expect(mic.overlapped, isFalse);
      expect(mic.log.where((l) => l.contains('已释放')), isEmpty);
    }

    const incomplete = '录音中断，文字可能不完整';
    const copiedIncomplete = '已复制，请粘贴。录音中断，文字可能不完整';
    const stalledKept = '麦克风没有反应，已保留识别出的文字';

    /// 没有按钮的提示，Esc 已经还给应用
    void expectNotice(String text) {
      expectCard(find.text(text));
      for (final button in ['关闭', '复制文本', '复制']) {
        expect(find.text(button), findsNothing);
      }
      expect(CancelKeyService.instance.isArmed, isFalse);
      expect(controller.state, HotkeyState.idle);
    }

    void expectMicrophoneError() {
      expectCard(find.text('音频设备初始化失败'));
      expectCard(find.text('刷新检测'));
      expect(CancelKeyService.instance.isArmed, isFalse);
      expect(controller.state, HotkeyState.idle);
      expect(tray.currentStatus, TrayStatus.error);
    }

    for (final (how, begin) in [
      ('切换键', () => unawaited(controller.toggle())),
      ('按住说话', () => unawaited(controller.show())),
    ]) {
      sessionTest('打开设备一直不返回 ($how)：报错，归还 Esc，设备恢复后能录音', (tester) async {
        useRealPipeline();
        mic.openGate = Completer();
        begin();
        await run(tester, 5000);
        expectDot(tester, OrbPhase.preparing);
        expect(CancelKeyService.instance.isArmed, isTrue);
        await run(tester, 6000);
        expectMicrophoneError();

        // 还没恢复：圆点马上出现，很快再报错
        unawaited(controller.hide());
        await run(tester, 50);
        begin();
        await run(tester, 100);
        expect(mapped, isTrue);
        await run(tester, 1500);
        expectMicrophoneError();
        expect(mic.starts, 1);

        mic.openGate!.complete();
        mic.openGate = null;
        await run(tester, 100);
        expect(mic.open, isFalse, reason: '迟到的设备要关掉');
        expect(mic.reads, 0);
        expectMicrophoneError();

        unawaited(controller.hide());
        begin();
        await run(tester, 400);
        expect(mic.open, isTrue);
        expect(controller.state, HotkeyState.recording);
        how == '切换键'
            ? unawaited(controller.toggle())
            : unawaited(controller.hide());
        await run(tester, 800);
        expect(fcitx.sent, hasLength(1));
        expect(mic.open, isFalse);
        expectHidden();
        await release(tester);
      });
    }

    sessionTest('打开设备途中按 Esc 再按键：圆点马上出现，报错时间不叠加', (tester) async {
      useRealPipeline();
      mic.openGate = Completer();
      await press(tester);
      await run(tester, 3000);
      unawaited(controller.cancel());
      await run(tester, 100);
      expectHidden();
      await press(tester);
      expectDot(tester, OrbPhase.preparing);
      await run(tester, 11000);
      expectMicrophoneError();
      await release(tester);
    });

    sessionTest('读取卡住：Esc 马上有反馈；返回后下一次只有新的声音', (tester) async {
      useRealPipeline();
      await press(tester);
      await run(tester, 300);
      final gate = mic.stallReads();
      await run(tester, 300);
      unawaited(controller.cancel());
      await run(tester, 50);
      expect(mapped, isFalse);
      await run(tester, 400);
      mic.sound = newSound;
      await press(tester);
      expectDot(tester, OrbPhase.preparing);
      mic.readGate = null;
      gate.complete();
      await run(tester, 500);
      expect(controller.state, HotkeyState.recording);
      expect(engine.heard, isNotEmpty);
      expect(engine.heard, everyElement(newSound));
      await press(tester);
      await run(tester, 700);
      expect(fcitx.sent, hasLength(1));
      expectHidden();
      await release(tester);
    });

    sessionTest('停止时读取卡住：到时上屏已经识别的文字，只上屏一次', (tester) async {
      useRealPipeline();
      await press(tester);
      await run(tester, 300);
      final gate = mic.stallReads();
      await run(tester, 300);
      final text = engine.getResult().text;
      expect(text, isNotEmpty);
      focusing.clear();
      await press(tester);
      await run(tester, 2500);
      expect(fcitx.sent, [text]);
      expect(fcitx.mappedWhenSent, [false]);
      expectNotice(incomplete);
      gate.complete();
      await run(tester, 5000);
      expectNotice(incomplete);
      expect(focusing, isEmpty, reason: '提示不能抢键盘焦点');
      await run(tester, 3000);
      expect(fcitx.sent, [text]);
      expectHidden();
      await release(tester);
    });

    sessionTest('停止时读取卡住，GNOME 扩展上屏：同样提示', (tester) async {
      useRealPipeline();
      fcitx.available = false;
      gnome.available = true;
      await press(tester);
      await run(tester, 300);
      mic.stallReads();
      await press(tester);
      await run(tester, 2500);
      expect(gnome.sent, hasLength(1));
      expectNotice(incomplete);
      await release(tester);
    });

    sessionTest('停止时读取卡住，只能复制：一个提示说明两件事', (tester) async {
      useRealPipeline();
      fcitx.available = false;
      await press(tester);
      await run(tester, 300);
      mic.stallReads();
      await press(tester);
      await run(tester, 2500);
      expect(clipboard, hasLength(1));
      const notice = copiedIncomplete;
      expectNotice(notice);
      await tester.tap(find.text(notice), warnIfMissed: false);
      await run(tester, 100);
      expect(clipboard, hasLength(1), reason: '点提示不能覆盖剪贴板里的文字');
      await run(tester, 5000);
      expect(mapped, isTrue);
      await run(tester, 3500);
      expectHidden();
      await release(tester);
    });

    sessionTest('停止时读取卡住，又按下说话键：开始新录音，不显示提示', (tester) async {
      useRealPipeline();
      unawaited(controller.show());
      await run(tester, 300);
      final gate = mic.stallReads();
      unawaited(controller.hide());
      await run(tester, 300);
      unawaited(controller.show());
      await run(tester, 1950);
      expect(fcitx.sent, hasLength(1));
      mic.readGate = null;
      gate.complete();
      await run(tester, 400);
      expect(find.text(incomplete), findsNothing);
      expect(controller.state, HotkeyState.recording);
      unawaited(controller.hide());
      await run(tester, 700);
      expect(fcitx.sent, hasLength(2));
      expectHidden();
      await release(tester);
    });

    sessionTest('停止时读取卡住，上屏又失败：显示上屏错误和文字', (tester) async {
      useRealPipeline();
      fcitx.error = FcitxError.sendFailed;
      await press(tester);
      await run(tester, 300);
      mic.stallReads();
      await press(tester);
      await run(tester, 3000);
      expectCard(find.text('重试提交'));
      expect(find.text(incomplete), findsNothing);
      await release(tester);
    });

    sessionTest('停止时读取卡住，提示显示时再按键：马上开始新录音', (tester) async {
      useRealPipeline();
      await press(tester);
      await run(tester, 300);
      final gate = mic.stallReads();
      await press(tester);
      await run(tester, 2500);
      expectNotice(incomplete);
      mic.readGate = null;
      gate.complete();
      await press(tester);
      await run(tester, 200);
      expect(controller.state, HotkeyState.recording);
      expect(find.text(incomplete), findsNothing);
      await run(tester, 8500);
      expect(controller.state, HotkeyState.recording, reason: '旧提示的计时已取消');
      await release(tester);
    });

    for (final (cause, fail) in [
      ('读取卡住', () => unawaited(mic.stallReads().future)),
      ('读取一直报错', () => mic.readFails = true),
    ]) {
      sessionTest('录音途中$cause：文字留在卡片里，Esc 归还，不自动上屏', (tester) async {
        useRealPipeline();
        unawaited(controller.show());
        await run(tester, 300);
        fail();
        await run(tester, 1500);
        expect(controller.state, HotkeyState.recording);
        await run(tester, 1000);
        final text = controller.preservedText!;
        expect(text, isNotEmpty);
        expectCard(find.text(stalledKept));
        expectCard(find.text('"$text"'));
        expectCard(find.text('复制文本'));
        expect(CancelKeyService.instance.isArmed, isFalse);
        expect(controller.state, HotkeyState.idle);
        expect(tray.currentStatus, TrayStatus.warning);
        unawaited(controller.hide());
        await run(tester, 9000);
        expectCard(find.text(stalledKept));
        expect(fcitx.sent, isEmpty);
        await tester.tap(find.text('复制文本'));
        await run(tester, 100);
        expect(clipboard, [text]);
        await release(tester);
      });
    }

    sessionTest('录音途中读取卡住，还没有文字：显示麦克风错误', (tester) async {
      useRealPipeline();
      mic.stallReads();
      unawaited(controller.show());
      await run(tester, 9000);
      expect(controller.state, HotkeyState.recording);
      await run(tester, 1500);
      expectMicrophoneError();
      unawaited(controller.hide());
      await run(tester, 100);
      expectMicrophoneError();
      await release(tester);
    });

    // === 云端：声音还没有上传 ===

    for (final (cause, fail, message, button) in [
      ('读取卡住', () => unawaited(mic.stallReads().future), '麦克风没有反应，已保留识别出的文字', '复制文本'),
      ('麦克风断开', () => mic.lost = true, '麦克风已断开', '复制文本'),
      ('采集出错', () => cloudEngine.acceptError = StateError('native'), '识别出错，已保留识别出的文字', '重试提交'),
    ]) {
      Future<void> interrupt(WidgetTester tester) async {
        useRealPipeline(online: true);
        cloud.gate = Completer();
        unawaited(controller.show());
        await run(tester, 400);
        fail();
        await run(tester, 2500);
        expect(cloud.uploaded, hasLength(1));
        expect(cloud.uploaded.single, greaterThan(3000));
        expectDot(tester, OrbPhase.processing);
        expect(controller.state, HotkeyState.submitting);
        expect(CancelKeyService.instance.isArmed, isTrue);
        expect(mic.open, isFalse);
      }

      sessionTest('云端录音途中$cause：上传已录下的声音，文字留在卡片里', (tester) async {
        await interrupt(tester);
        unawaited(controller.hide());
        await run(tester, 100);
        cloud.gate!.complete();
        await run(tester, 200);
        expectCard(find.text(message));
        expectCard(find.text('"$original"'));
        expectCard(find.text(button));
        expect(CancelKeyService.instance.isArmed, isFalse);
        expect(tray.currentStatus, TrayStatus.warning);
        await run(tester, 9000);
        expectCard(find.text(message));
        expect(fcitx.sent, isEmpty);
        expect(controller.preservedText, original);
        await release(tester);
      });

      sessionTest('云端录音途中$cause，上传时按 Esc：全部丢弃', (tester) async {
        await interrupt(tester);
        unawaited(controller.cancel());
        await run(tester, 300);
        expectHidden();
        expect(controller.state, HotkeyState.idle);
        cloud.gate!.complete();
        await run(tester, 500);
        expectHidden();
        expect(fcitx.sent, isEmpty);
        await release(tester);
      });

      sessionTest('云端录音途中$cause，上传失败：和普通的上传失败一样', (tester) async {
        await interrupt(tester);
        cloud.error = const DeepSeekException('timeout');
        cloud.gate!.complete();
        await run(tester, 200);
        expectCard(find.text(const DeepSeekException('timeout').message(true)));
        expect(CancelKeyService.instance.isArmed, isFalse);
        expect(fcitx.sent, isEmpty);
        unawaited(controller.hide());
        await run(tester, 8500);
        expectHidden();
        await release(tester);
      });
    }

    // === 切换键：中断之后第一次按键仍然是停止 ===

    const commitHint = '再按一次快捷键，文字就会上屏';

    void interruptWith(String cause) {
      switch (cause) {
        case '读取卡住':
          mic.stallReads();
        case '麦克风断开':
          mic.lost = true;
        default:
          engine.acceptError = cloudEngine.acceptError = StateError('native');
      }
    }

    /// 设备恢复；卡住的读取也返回
    void recover() {
      if (mic.readGate?.isCompleted == false) mic.readGate!.complete();
      mic.readGate = null;
      mic.lost = false;
      engine.acceptError = cloudEngine.acceptError = null;
    }

    /// 上屏一次并提示；之后再按一次开始录音，录到的是新的一段
    Future<void> expectCommitted(WidgetTester tester, [String? text]) async {
      expect(fcitx.sent, [text ?? isNotEmpty]);
      expect(fcitx.mappedWhenSent, [false]);
      expectNotice(incomplete);
      expect(find.text(commitHint), findsNothing);
      recover();
      await press(tester);
      await run(tester, 200);
      expect(controller.state, HotkeyState.recording);
      expect(fcitx.sent, hasLength(1));
      await press(tester);
      await run(tester, 700);
      expect(fcitx.sent, hasLength(2));
      expectHidden();
    }

    for (final online in [false, true]) {
      final engineName = online ? '云端' : '本地';
      for (final cause in ['读取卡住', '麦克风断开', '采集出错']) {
        Future<void> interrupt(WidgetTester tester) async {
          useRealPipeline(online: online);
          await press(tester);
          await run(tester, 300);
          interruptWith(cause);
        }

        for (final late in [0, 300, 60000]) {
          for (final mode in [SubmitMode.plain, SubmitMode.polish]) {
            sessionTest('$engineName$cause，${late}ms 后按切换键 (${mode.name})：上屏一次',
                (tester) async {
              await interrupt(tester);
              for (var i = 0;
                  i < 300 && controller.state == HotkeyState.recording ||
                      controller.state == HotkeyState.submitting;
                  i++) {
                await run(tester, 10);
              }
              await run(tester, late);
              final text = controller.preservedText!;
              if (late > 0) expectCard(find.text(commitHint));
              final starts = mic.starts;
              await press(tester, mode);
              if (mode == SubmitMode.polish) {
                expect(CancelKeyService.instance.isArmed, isTrue);
                expect(controller.state, HotkeyState.submitting);
                polisher.gate!.complete(
                    const PolishOutcome(text: polished, usedOriginal: false));
              }
              await run(tester, 400);
              expect(mic.starts, starts, reason: '这次按键不能开始录音');
              expect(controller.lastOriginalText, text);
              await expectCommitted(
                  tester, mode == SubmitMode.polish ? polished : text);
              await release(tester);
            });
          }
        }

        sessionTest('$engineName$cause，按住说话：切换键照旧开始新录音', (tester) async {
          useRealPipeline(online: online);
          unawaited(controller.show());
          await run(tester, 400);
          interruptWith(cause);
          await run(tester, 2500);
          unawaited(controller.hide());
          await run(tester, 100);
          expect(controller.preservedText, isNotEmpty);
          expect(find.text(commitHint), findsNothing);
          recover();
          await press(tester);
          await run(tester, 200);
          expect(controller.state, HotkeyState.recording);
          expect(fcitx.sent, isEmpty);
          await release(tester);
        });
      }

      // 卡住在第 2000ms 左右被发现，前后都试
      for (var at = 1880; at <= 2120; at += 20) {
        sessionTest('$engineName读取卡住 ${at}ms 时按切换键：文字上屏一次', (tester) async {
          useRealPipeline(online: online);
          await press(tester);
          await run(tester, 300);
          mic.stallReads();
          await run(tester, at);
          await press(tester);
          await run(tester, 2500);
          await expectCommitted(tester);
          await release(tester);
        });
      }
    }

    for (final cause in ['读取卡住', '麦克风断开', '采集出错']) {
      for (final mode in [SubmitMode.plain, SubmitMode.translate]) {
        sessionTest('云端$cause，上传时按切换键 (${mode.name})：记住，结果到了上屏',
            (tester) async {
          useRealPipeline(online: true);
          cloud.gate = Completer();
          await press(tester);
          await run(tester, 300);
          interruptWith(cause);
          await run(tester, 2300);
          expect(cloud.uploaded, hasLength(1));
          await press(tester, mode);
          // 只记住第一次
          await press(tester, SubmitMode.polish);
          expectDot(tester, OrbPhase.processing);
          expect(CancelKeyService.instance.isArmed, isTrue);
          cloud.gate!.complete();
          await run(tester, 50);
          if (mode == SubmitMode.translate) {
            polisher.gate!.complete(
                const PolishOutcome(text: translated, usedOriginal: false));
          }
          await run(tester, 400);
          cloud.gate = null;
          await expectCommitted(
              tester, mode == SubmitMode.translate ? translated : original);
          await release(tester);
        });
      }

      for (final esc in [true, false]) {
        sessionTest('云端$cause，上传时按切换键，再${esc ? '按 Esc' : '上传失败'}：不上屏',
            (tester) async {
          useRealPipeline(online: true);
          cloud.gate = Completer();
          await press(tester);
          await run(tester, 300);
          interruptWith(cause);
          await run(tester, 2300);
          await press(tester);
          if (esc) {
            unawaited(controller.cancel());
            await run(tester, 300);
          } else {
            cloud.error = const DeepSeekException('timeout');
          }
          cloud.gate!.complete();
          await run(tester, 300);
          if (esc) {
            expectHidden();
          } else {
            expectCard(find.text(const DeepSeekException('timeout').message(true)));
          }
          expect(fcitx.sent, isEmpty);
          // 记住的按键不留给下一次
          cloud
            ..gate = Completer()
            ..error = null;
          recover();
          await press(tester);
          await run(tester, 300);
          expect(controller.state, HotkeyState.recording);
          interruptWith('麦克风断开');
          await run(tester, 100);
          cloud.gate!.complete();
          await run(tester, 300);
          expectCard(find.text(commitHint));
          expect(fcitx.sent, isEmpty);
          await release(tester);
        });
      }
    }

    // === 取消之后才中断：作废的文字不能回来 ===

    for (final online in [false, true]) {
      for (final cause in ['读取卡住', '麦克风断开', '采集出错']) {
        for (final (how, begin) in [
          ('切换键', () => unawaited(controller.toggle())),
          ('按住说话', () => unawaited(controller.show())),
        ]) {
          sessionTest(
              '${online ? '云端' : '本地'}，$how，Esc 之后窗口还没隐藏就$cause：文字作废，下一次按键开始新录音',
              (tester) async {
            useRealPipeline(online: online);
            begin();
            await run(tester, 400);
            expect(controller.state, HotkeyState.recording);
            hideGate = Completer();
            unawaited(controller.cancel());
            await run(tester, 10);
            interruptWith(cause);
            await run(tester, cause == '读取卡住' ? 2200 : 100);
            hideGate!.complete();
            hideGate = null;
            await run(tester, 800);
            expectHidden();
            expect(controller.state, HotkeyState.idle);
            expect(controller.preservedText, isNull);
            expect(controller.lastOriginalText, isNull);
            expect(cloud.uploaded, isEmpty);
            recover();
            unawaited(controller.hide());
            await run(tester, 100);
            begin();
            await run(tester, 400);
            expect(controller.state, HotkeyState.recording);
            expect(mic.starts, 2);
            expect(fcitx.sent, isEmpty);
            await release(tester);
          });
        }
      }
    }

    /// 切换键开始的录音卡住，卡片已经显示
    Future<String> keptCard(WidgetTester tester, [String cause = '读取卡住']) async {
      useRealPipeline();
      await press(tester);
      await run(tester, 300);
      interruptWith(cause);
      await run(tester, 2300);
      expectCard(find.text(commitHint));
      return controller.preservedText!;
    }

    for (final (how, end) in <(String, Future<void> Function(WidgetTester))>[
      ('复制', (t) => t.tap(find.text('复制文本'))),
      ('关闭', (t) => t.tap(find.text('关闭'))),
      ('Esc', (t) async => unawaited(controller.cancel())),
    ]) {
      sessionTest('卡片已经用$how结束：切换键开始新录音', (tester) async {
        await keptCard(tester);
        await end(tester);
        await run(tester, 2500);
        expectHidden();
        recover();
        await press(tester);
        await run(tester, 200);
        expect(controller.state, HotkeyState.recording);
        expect(fcitx.sent, isEmpty);
        await release(tester);
      });
    }

    for (final (button, cause) in [('关闭', '读取卡住'), ('放弃', '采集出错')]) {
      sessionTest('点$button，隐藏还没完成就按切换键：开始新录音', (tester) async {
        await keptCard(tester, cause);
        recover();
        hideGate = Completer();
        await tester.tap(find.text(button));
        await press(tester);
        expect(controller.state, HotkeyState.recording);
        hideGate!.complete();
        await run(tester, 500);
        expect(mapped, isTrue);
        expect(controller.state, HotkeyState.recording);
        expect(fcitx.sent, isEmpty);
        expect(clipboard, isEmpty);
        await release(tester);
      });
    }

    for (final (how, begin) in [
      ('切换键', () => unawaited(controller.toggle())),
      ('说话键', () => unawaited(controller.show())),
    ]) {
      sessionTest('点复制文本，还没返回就按$how：只复制，然后开始新录音', (tester) async {
        final text = await keptCard(tester);
        recover();
        clipboardGate = Completer();
        await tester.tap(find.text('复制文本'));
        await run(tester, 50);
        expect(find.text(commitHint), findsNothing);
        begin();
        await run(tester, 300);
        expect(fcitx.sent, isEmpty);
        clipboardGate!.complete();
        await run(tester, 300);
        expect(clipboard, [text]);
        expect(fcitx.sent, isEmpty);
        expect(controller.state, HotkeyState.recording);
        expect(mic.starts, 2);
        await release(tester);
      });

      sessionTest('点复制文本，还没返回就按$how，复制失败：文字留在卡片里', (tester) async {
        final text = await keptCard(tester);
        recover();
        clipboardGate = Completer();
        clipboardFails = true;
        await tester.tap(find.text('复制文本'));
        begin();
        await run(tester, 300);
        clipboardGate!.complete();
        await run(tester, 300);
        expectCard(find.text('"$text"'));
        expect(controller.preservedText, text);
        expect(controller.state, HotkeyState.idle);
        expect(find.text(commitHint), findsNothing);
        expect(fcitx.sent, isEmpty);
        expect(mic.starts, 1);
        unawaited(controller.hide());

        // 文字仍然可以上屏，也仍然可能不完整
        await tester.tap(find.text('重试提交'));
        await run(tester, 400);
        expect(fcitx.sent, [text]);
        expectNotice(incomplete);
        await release(tester);
      });
    }

    for (final (how, end) in [
      ('按 Esc', () => unawaited(controller.cancel())),
      ('松开说话键', () => unawaited(controller.hide())),
    ]) {
      sessionTest('点复制文本，还没返回就按键再$how：不开始录音', (tester) async {
        final text = await keptCard(tester);
        recover();
        clipboardGate = Completer();
        await tester.tap(find.text('复制文本'));
        unawaited(controller.show());
        await run(tester, 50);
        end();
        await run(tester, 50);
        clipboardGate!.complete();
        await run(tester, 2500);
        expect(clipboard, [text]);
        expect(mic.starts, 1);
        expectHidden();
        await release(tester);
      });
    }

    sessionTest('点复制文本再点关闭，复制才失败：卡片不再回来，切换键开始录音', (tester) async {
      await keptCard(tester, '采集出错');
      recover();
      clipboardGate = Completer();
      clipboardFails = true;
      await tester.tap(find.text('复制文本'));
      await run(tester, 50);
      await tester.tap(find.text('放弃'));
      await run(tester, 100);
      expectHidden();
      clipboardGate!.complete();
      await run(tester, 200);
      expectHidden();
      await press(tester);
      await run(tester, 200);
      expect(controller.state, HotkeyState.recording);
      expect(fcitx.sent, isEmpty);
      await release(tester);
    });

    /// 采集出错的卡片，点了复制还没返回，又按了一次键
    Future<String> copyingThenKey(WidgetTester tester, {bool talk = false}) async {
      final text = await keptCard(tester, '采集出错');
      recover();
      clipboardGate = Completer();
      await tester.tap(find.text('复制文本'));
      await run(tester, 50);
      talk ? unawaited(controller.show()) : await press(tester);
      await run(tester, 50);
      return text;
    }

    for (final talk in [false, true]) {
      final how = talk ? '说话键' : '切换键';

      for (final fails in [true, false]) {
        sessionTest(
            '复制时按$how，再点重试提交，上屏前复制${fails ? '失败' : '成功'}：上屏一次，不开始录音',
            (tester) async {
          final text = await copyingThenKey(tester, talk: talk);
          clipboardFails = fails;
          fcitx.gate = Completer();
          await tester.tap(find.text('重试提交'));
          await run(tester, 50);
          clipboardGate!.complete();
          await run(tester, 100);
          fcitx.gate!.complete();
          await run(tester, 400);
          expect(fcitx.sent, [text]);
          expect(mic.starts, 1);
          expectNotice(incomplete);
          await press(tester);
          await run(tester, 300);
          expect(controller.state, HotkeyState.recording);
          await release(tester);
        });
      }

      for (final fails in [false, true]) {
        sessionTest(
            '复制时按$how，按 Esc 再按一次，复制${fails ? '失败：文字留在卡片里' : '成功：开始一次录音'}',
            (tester) async {
          final text = await copyingThenKey(tester, talk: talk);
          clipboardFails = fails;
          expect(CancelKeyService.instance.isArmed, isTrue);
          unawaited(controller.cancel());
          await run(tester, 50);
          expect(CancelKeyService.instance.isArmed, isFalse);
          // 防抖之外的第二次按键，仍等同一次复制
          talk ? unawaited(controller.show()) : await press(tester);
          await run(tester, 300);
          expect(mic.starts, 1);
          clipboardGate!.complete();
          await run(tester, 300);
          expect(fcitx.sent, isEmpty);
          if (fails) {
            expectCard(find.text('"$text"'));
            expect(controller.preservedText, text);
            expect(mic.starts, 1);
            expect(CancelKeyService.instance.isArmed, isFalse);
          } else {
            expect(clipboard, [text]);
            expect(controller.state, HotkeyState.recording);
            expect(mic.starts, 2);
          }
          await release(tester);
        });
      }

      for (final again in [true, false]) {
        sessionTest(
            '复制时按$how，再点放弃：${again ? '第二次按键马上录音' : '之后不会自己录音'}',
            (tester) async {
          await copyingThenKey(tester, talk: talk);
          await tester.tap(find.text('放弃'));
          await run(tester, 100);
          expectHidden();
          expect(CancelKeyService.instance.isArmed, isFalse);
          if (again) {
            talk ? unawaited(controller.show()) : await press(tester);
            await run(tester, 300);
            expect(controller.state, HotkeyState.recording);
            expect(CancelKeyService.instance.isArmed, isTrue);
          }
          clipboardGate!.complete();
          await run(tester, 2500);
          expect(mic.starts, again ? 2 : 1);
          expect(controller.state,
              again ? HotkeyState.recording : HotkeyState.idle);
          if (!again) expectHidden();
          expect(CancelKeyService.instance.isArmed, again);
          await release(tester);
        });
      }
    }

    sessionTest('复制时只按 Esc，复制失败：文字留在卡片里', (tester) async {
      final text = await keptCard(tester, '采集出错');
      clipboardGate = Completer();
      clipboardFails = true;
      await tester.tap(find.text('复制文本'));
      await run(tester, 50);
      unawaited(controller.cancel());
      await run(tester, 50);
      clipboardGate!.complete();
      await run(tester, 300);
      expectCard(find.text('"$text"'));
      expect(controller.preservedText, text);
      // 有了结果之后 Esc 照常关闭
      unawaited(controller.cancel());
      await run(tester, 300);
      expectHidden();
      await release(tester);
    });

    sessionTest('复制时点重试提交，上屏后再按键：不等还没返回的复制', (tester) async {
      final text = await keptCard(tester, '采集出错');
      recover();
      clipboardGate = Completer();
      await tester.tap(find.text('复制文本'));
      await run(tester, 50);
      await tester.tap(find.text('重试提交'));
      await run(tester, 400);
      expect(fcitx.sent, [text]);
      await press(tester);
      await run(tester, 300);
      expect(controller.state, HotkeyState.recording);
      clipboardGate!.complete();
      await run(tester, 300);
      expect(controller.state, HotkeyState.recording);
      await release(tester);
    });

    sessionTest('复制时按说话键，松开后马上再按：开始一次录音', (tester) async {
      final text = await copyingThenKey(tester, talk: true);
      unawaited(controller.hide());
      unawaited(controller.show());
      await run(tester, 50);
      clipboardGate!.complete();
      await run(tester, 300);
      expect(clipboard, [text]);
      expect(controller.state, HotkeyState.recording);
      expect(mic.starts, 2);
      await release(tester);
    });

    for (final fails in [false, true]) {
      sessionTest('复制时重试录音，复制${fails ? '失败：文字留在卡片里' : '成功：开始录音'}',
          (tester) async {
        final text = await keptCard(tester, '采集出错');
        recover();
        clipboardGate = Completer();
        clipboardFails = fails;
        await tester.tap(find.text('复制文本'));
        await run(tester, 50);
        unawaited(controller.retryRecording());
        await run(tester, 50);
        expect(controller.preservedText, text);
        clipboardGate!.complete();
        await run(tester, 300);
        if (fails) expectCard(find.text('"$text"'));
        expect(mic.starts, fails ? 1 : 2);
        await release(tester);
      });
    }

    sessionTest('复制时按键，再点一次复制：只复制一次，按键仍有效', (tester) async {
      final text = await copyingThenKey(tester);
      await tester.tap(find.text('复制文本'));
      await run(tester, 50);
      clipboardGate!.complete();
      await run(tester, 300);
      expect(clipboard, [text]);
      expect(controller.state, HotkeyState.recording);
      expect(mic.starts, 2);
      await release(tester);
    });

    sessionTest('复制时按键，再打开设置，关闭后按键：照常录音，不会自己开始', (tester) async {
      await copyingThenKey(tester);
      controller.configurationOpen = true;
      await run(tester, 50);
      clipboardGate!.complete();
      await run(tester, 300);
      expect(mic.starts, 1);
      expect(CancelKeyService.instance.isArmed, isFalse);
      controller.configurationOpen = false;
      await press(tester);
      await run(tester, 300);
      expect(controller.state, HotkeyState.recording);
      expect(mic.starts, 2);
      await release(tester);
    });

    for (final toggled in [true, false]) {
      final how = toggled ? '切换键' : '按住说话';
      sessionTest('$how打开失败，点刷新检测重录又中断：说明只在照做有效时出现', (tester) async {
        useRealPipeline();
        mic.stallReads();
        unawaited(toggled ? controller.toggle() : controller.show());
        await run(tester, 10500);
        expectMicrophoneError();
        if (!toggled) unawaited(controller.hide());
        recover();
        await run(tester, 50);
        await tester.tap(find.text('刷新检测'));
        await run(tester, 400);
        expect(controller.state, HotkeyState.recording);
        mic.stallReads();
        await run(tester, 2300);
        final text = controller.preservedText!;
        expect(text, isNotEmpty);
        expectCard(find.text('"$text"'));
        if (toggled) {
          expectCard(find.text(commitHint));
          await press(tester);
          await run(tester, 400);
          await expectCommitted(tester, text);
        } else {
          expect(find.text(commitHint), findsNothing);
        }
        await release(tester);
      });

      sessionTest('$how采集出错，点重试提交：上屏一次并提示可能不完整', (tester) async {
        useRealPipeline();
        unawaited(toggled ? controller.toggle() : controller.show());
        await run(tester, 400);
        interruptWith('采集出错');
        await run(tester, 300);
        if (!toggled) unawaited(controller.hide());
        final text = controller.preservedText!;
        await tester.tap(find.text('重试提交'));
        await run(tester, 400);
        await expectCommitted(tester, text);
        await release(tester);
      });
    }

    sessionTest('切换键上屏失败，再点重试提交：仍提示可能不完整', (tester) async {
      final text = await keptCard(tester);
      fcitx.error = FcitxError.sendFailed;
      await press(tester);
      await run(tester, 400);
      fcitx.error = null;
      // 打开过设置也一样
      tray.onShowSettings!();
      await run(tester, 1000);
      service.onConfigurationClose!();
      await run(tester, 1000);
      await tester.tap(find.text('重试提交'));
      await run(tester, 400);
      expect(fcitx.sent, [text, text]);
      expectNotice(incomplete);
      await release(tester);
    });

    sessionTest('采集出错，重试提交时只能复制：一个提示说明两件事', (tester) async {
      final text = await keptCard(tester, '采集出错');
      fcitx.available = false;
      await tester.tap(find.text('重试提交'));
      await run(tester, 400);
      expect(clipboard, [text]);
      expectNotice(copiedIncomplete);
      await release(tester);
    });

    sessionTest('中断之后正常录的一段，上屏失败再重试：不提示', (tester) async {
      await keptCard(tester);
      await tester.tap(find.text('关闭'));
      await run(tester, 100);
      recover();
      await press(tester);
      await run(tester, 400);
      fcitx.error = FcitxError.sendFailed;
      await press(tester);
      await run(tester, 800);
      fcitx.error = null;
      await tester.tap(find.text('重试提交'));
      await run(tester, 400);
      expect(fcitx.sent, hasLength(2));
      expectHidden();
      await release(tester);
    });

    sessionTest('打开设置再关闭：卡片回来，切换键仍然上屏', (tester) async {
      final text = await keptCard(tester);
      tray.onShowSettings!();
      await run(tester, 1000);
      await press(tester);
      expect(fcitx.sent, isEmpty);
      service.onConfigurationClose!();
      await run(tester, 1000);
      expectCard(find.text(commitHint));
      await press(tester);
      await run(tester, 300);
      await expectCommitted(tester, text);
      await release(tester);
    });

    sessionTest('切换键上屏失败：显示上屏错误，再按照旧开始新录音', (tester) async {
      final text = await keptCard(tester);
      fcitx.error = FcitxError.sendFailed;
      await press(tester);
      await run(tester, 400);
      expect(fcitx.sent, [text]);
      expectCard(find.text('重试提交'));
      expect(find.text(commitHint), findsNothing);
      expect(controller.preservedText, text);
      recover();
      await press(tester);
      await run(tester, 200);
      expect(controller.state, HotkeyState.recording);
      expect(fcitx.sent, [text]);
      await release(tester);
    });

    sessionTest('切换键润色时按 Esc：上屏原话', (tester) async {
      final text = await keptCard(tester);
      await press(tester, SubmitMode.polish);
      unawaited(controller.cancel());
      await run(tester, 400);
      await expectCommitted(tester, text);
      await release(tester);
    });

    sessionTest('切换键上屏时只能复制：复制一次并提示', (tester) async {
      final text = await keptCard(tester);
      fcitx.available = false;
      await press(tester);
      await run(tester, 400);
      expect(clipboard, [text]);
      expectNotice(copiedIncomplete);
      await release(tester);
    });

    sessionTest('中断时没有文字：切换键开始新录音', (tester) async {
      useRealPipeline();
      mic.stallReads();
      await press(tester);
      await run(tester, 10500);
      expectMicrophoneError();
      expect(find.text(commitHint), findsNothing);
      recover();
      await run(tester, 50);
      await press(tester);
      await run(tester, 200);
      expect(controller.state, HotkeyState.recording);
      await release(tester);
    });

    sessionTest('英文卡片也说明，文字放得下', (tester) async {
      LanguageService.instance.localeNotifier.value = const Locale('en');
      addTearDown(() =>
          LanguageService.instance.localeNotifier.value = const Locale('zh'));
      useRealPipeline();
      await press(tester);
      await run(tester, 300);
      mic.stallReads();
      await run(tester, 2300);
      final hint = find.text('Press the hotkey again to insert the text');
      expectCard(hint);
      expect(tester.takeException(), isNull);
      final area = tester.getRect(card);
      for (final item in [hint, find.text('Close')]) {
        expect(area.expandToInclude(tester.getRect(item)), area);
      }
      await release(tester);
    });

    sessionTest('云端停止时读取卡住：上屏一次并提示', (tester) async {
      useRealPipeline(online: true);
      await press(tester);
      await run(tester, 400);
      mic.stallReads();
      await run(tester, 200);
      await press(tester);
      await run(tester, 2500);
      expect(fcitx.sent, [original]);
      expectNotice(incomplete);
      await release(tester);
    });

    sessionTest('云端等第一块声音时松开：照常上传和上屏，不被启动返回取消', (tester) async {
      useRealPipeline(online: true);
      cloud.gate = Completer();
      final gate = mic.stallReads();
      unawaited(controller.show());
      await run(tester, 50);
      expect(pipeline.isRunning, isTrue);
      unawaited(controller.hide());
      await run(tester, 10);
      mic.readGate = null;
      gate.complete();
      await run(tester, 500);
      expect(cloud.uploaded, hasLength(1));
      cloud.gate!.complete();
      await run(tester, 300);
      expect(fcitx.sent, [original]);
      expect(pipeline.cancels, 0);
      expectHidden();
      await release(tester);
    });

    sessionTest('云端等第一块声音时按 Esc：不上传，麦克风关掉', (tester) async {
      useRealPipeline(online: true);
      mic.stallReads();
      unawaited(controller.show());
      await run(tester, 50);
      unawaited(controller.cancel());
      await run(tester, 600);
      expect(cloud.uploaded, isEmpty);
      expect(mic.open, isFalse);
      expectHidden();
      await release(tester);
    });

    sessionTest('停止时读取卡住，再按 Esc：不用等时限就作废', (tester) async {
      useRealPipeline();
      await press(tester);
      await run(tester, 300);
      mic.stallReads();
      await run(tester, 300);
      await press(tester);
      unawaited(controller.cancel());
      await run(tester, 300);
      expect(controller.state, HotkeyState.idle);
      expect(fcitx.sent, isEmpty);
      expectHidden();
      await release(tester);
    });

    sessionTest('一块声音都没收到就停止：提示麦克风错误，松开不关掉', (tester) async {
      useRealPipeline();
      mic.stallReads();
      unawaited(controller.show());
      await run(tester, 500);
      unawaited(controller.hide());
      await run(tester, 2500);
      expect(fcitx.sent, isEmpty);
      expectMicrophoneError();
      await release(tester);
    });

    sessionTest('录音途中采集出错：文字留在卡片里，松开不关掉，重试只上屏一次', (tester) async {
      useRealPipeline();
      unawaited(controller.show());
      await run(tester, 300);
      final text = engine.getResult().text;
      engine.acceptError = StateError('native');
      await run(tester, 300);
      expectCard(find.text('识别出错，已保留识别出的文字'));
      expect(controller.preservedText, startsWith(text));
      expect(mic.open, isFalse);
      expect(CancelKeyService.instance.isArmed, isFalse);
      expect(tray.currentStatus, TrayStatus.warning);
      unawaited(controller.hide());
      await run(tester, 9000);
      expectCard(find.text('重试提交'));
      expect(fcitx.sent, isEmpty);
      final kept = controller.preservedText!;
      unawaited(controller.retrySubmit());
      await run(tester, 300);
      expect(fcitx.sent, [kept]);
      expectNotice(incomplete);
      await run(tester, 8500);
      expectHidden();
      engine.acceptError = null;
      await release(tester);
    });

    sessionTest('还没有文字时采集出错：按着说话键也能看到，8 秒后消失', (tester) async {
      useRealPipeline();
      engine.acceptError = StateError('native');
      unawaited(controller.show());
      await run(tester, 400);
      expectCard(find.text('识别出错，请重试'));
      unawaited(controller.hide());
      await run(tester, 6000);
      expectCard(find.text('识别出错，请重试'));
      await run(tester, 2500);
      expectHidden();
      engine.acceptError = null;
      await release(tester);
    });

    for (final (phase, gate) in [
      ('流水线启动', () => pipeline.startGate = Completer()),
      ('窗口映射', () => mapGate = Completer()),
    ]) {
      sessionTest('$phase途中收到松开：和 Esc 一样，下一次按键马上有反应', (tester) async {
        final pending = gate();
        unawaited(controller.toggle());
        await run(tester, 100);
        unawaited(controller.hide());
        await run(tester, 50);
        expect(controller.state, HotkeyState.idle);
        expect(CancelKeyService.instance.isArmed, isFalse);
        expect(fcitx.sent, isEmpty);

        unawaited(controller.toggle());
        await run(tester, 100);
        expect(controller.state, HotkeyState.recording);
        expect(CancelKeyService.instance.isArmed, isTrue);
        pipeline.startGate = mapGate = null;
        pending.complete();
        await run(tester, 200);
        expectDot(tester, OrbPhase.preparing);
        expect(pipeline.overlapped, isFalse);
        expect(pipeline.running, isTrue);
        await press(tester);
        await run(tester, 200);
        expect(fcitx.sent, [original]);
        expectHidden();
      });
    }

    for (final error in [
      PipelineError.audioInitFailed,
      PipelineError.deviceUnavailable,
      PipelineError.modelNotReady,
      PipelineError.recognizerFailed,
    ]) {
      sessionTest('按着说话键时启动失败 (${error.name})：松开不关掉错误', (tester) async {
        // 松开在错误出现前后各个时刻到达
        for (var delay = 0; delay <= 40; delay += 10) {
          pipeline
            ..startError = error
            ..startGate = Completer();
          unawaited(controller.show());
          await run(tester, 100);
          pipeline.startGate!.complete();
          if (delay > 0) {
            await run(tester, delay);
          } else {
            await tester.idle();
          }
          expect(controller.state, HotkeyState.idle);
          unawaited(controller.hide());
          await run(tester, 9000);
          expect(mapped, isTrue, reason: '$delay ms');
          expect(card, findsOneWidget, reason: '$delay ms');
          unawaited(controller.cancel());
          await run(tester, 200);
          expectHidden();
        }
      });
    }
  });

  EndpointEvent interrupted(
          {bool lost = false, bool stalled = false, bool failed = false}) =>
      EndpointEvent(
        finalText: original,
        isVadTriggered: false,
        durationMs: 1000,
        latencyStats: LatencyStats.empty(),
        isDeviceLost: lost,
        isStalled: stalled,
        isFailed: failed,
      );

  group('取消之后收到中断事件', () {
    for (final (name, event) in [
      ('断开', interrupted(lost: true)),
      ('没有反应', interrupted(stalled: true)),
      ('出错', interrupted(failed: true)),
    ]) {
      sessionTest('收尾时按 Esc，再收到$name：文字作废', (tester) async {
        for (final hiding in [false, true]) {
          await speak(tester);
          final starts = pipeline.starts;
          pipeline.stopGate = Completer();
          hideGate = Completer();
          await press(tester);
          unawaited(controller.cancel());
          await run(tester, 10);
          // 收尾还没返回，或者已经返回、正在隐藏
          if (hiding) {
            pipeline.stopGate!.complete();
            await run(tester, 10);
          }
          pipeline.endpoints.add(event);
          await run(tester, 10);
          if (!hiding) pipeline.stopGate!.complete();
          hideGate!.complete();
          pipeline.stopGate = hideGate = null;
          await run(tester, 600);
          expectHidden();
          expect(controller.preservedText, isNull);
          expect(controller.lastOriginalText, isNull);
          await press(tester);
          expect(controller.state, HotkeyState.recording);
          expect(pipeline.starts, starts + 1);
          expect(fcitx.sent, isEmpty);
          unawaited(controller.cancel());
          await run(tester, 300);
        }
      });

      sessionTest('已经空闲才收到$name：不弹出卡片', (tester) async {
        await speak(tester);
        unawaited(controller.cancel());
        await run(tester, 300);
        pipeline.endpoints.add(event);
        await run(tester, 300);
        expectHidden();
        expect(controller.preservedText, isNull);
      });
    }
  });

  group('复制上一次原文', () {
    late int rebuilds;

    Future<void> copyFromTray(WidgetTester tester) async {
      tray.lastOriginalProvider = () => controller.lastOriginalText;
      addTearDown(() => tray.lastOriginalProvider = null);
      final item = tray.buildCopyLastOriginalItem();
      expect(item.enabled, isTrue);
      item.onClicked!(item);
      await run(tester, 20);
    }

    for (final (name, event) in [
      ('断开', interrupted(lost: true)),
      ('没有反应', interrupted(stalled: true)),
      ('采集出错', interrupted(failed: true)),
      ('识别出错', null),
    ]) {
      sessionTest('$name时保住的文字，按键开始新录音后仍能从托盘取回', (tester) async {
        rebuilds = 0;
        controller.rebuildTrayMenu = () async => rebuilds++;
        unawaited(controller.show());
        await run(tester, 100);
        pipeline.results.add(original);
        await run(tester, 100);
        if (event == null) pipeline.stopError = StateError('native');
        if (event != null) pipeline.endpoints.add(event);
        await run(tester, 200);
        unawaited(controller.hide());
        await run(tester, 300);
        expectCard(find.text('"$original"'));
        expect(rebuilds, 1, reason: '菜单项从禁用变为可用');
        expect(clipboard, isEmpty, reason: '不自动写剪贴板');

        pipeline
          ..running = false
          ..stopError = null;
        unawaited(controller.show());
        await run(tester, 100);
        expect(controller.state, HotkeyState.recording);
        await copyFromTray(tester);
        expect(clipboard, [original]);

        // 新录音作废：它的文字不能替换上一段
        pipeline.results.add('不要的话');
        await run(tester, 50);
        unawaited(controller.cancel());
        await run(tester, 300);
        await copyFromTray(tester);
        // 新录音没有文字
        pipeline.transcript = '';
        unawaited(controller.show());
        await run(tester, 100);
        unawaited(controller.hide());
        await run(tester, 300);
        await copyFromTray(tester);
        expect(clipboard, [original, original, original]);
        expect(fcitx.sent, isEmpty);
        expectHidden();
      });
    }
  });

  sessionTest('收尾时按 Esc，识别随后出错：作废的文字不能从托盘取回', (tester) async {
    await speak(tester);
    pipeline
      ..stopGate = Completer()
      ..stopError = StateError('native');
    await press(tester);
    unawaited(controller.cancel());
    await run(tester, 10);
    pipeline.stopGate!.complete();
    await run(tester, 300);
    expectHidden();
    expect(controller.lastOriginalText, isNull);
    expect(controller.preservedText, isNull);
    expect(fcitx.sent, isEmpty);
  });

  group('Esc、按键、Esc 连按', () {
    final armed = CancelKeyService.instance;
    final keys = [
      ('切换键', () => unawaited(controller.toggle())),
      ('说话键', () => unawaited(controller.show())),
    ];
    // 开始取消，并停在还没完成的地方
    final cancels = <(String, Future<void> Function(WidgetTester))>[
      ('录音中', (tester) async {
        await speak(tester);
        hideGate = Completer();
      }),
      ('云端上传中', (tester) async {
        pipeline.cloud = true;
        await speak(tester);
        pipeline.stopGate = Completer();
        await press(tester);
        hideGate = Completer();
      }),
      ('关闭错误卡片', (tester) async {
        await failCommit(tester);
        fcitx
          ..sent.clear()
          ..error = null;
        hideGate = Completer();
      }),
    ];
    for (final (where, prepare) in cancels) {
      for (final (key, press) in keys) {
        sessionTest('$where，$key：第二次 Esc 放弃这次开始，Esc 归还', (tester) async {
          await prepare(tester);
          final starts = pipeline.starts;
          unawaited(controller.cancel());
          await run(tester, 10);
          press();
          await run(tester, 10);
          expect(armed.isArmed, isTrue, reason: '第二次 Esc 不能落到用户的应用');
          unawaited(controller.cancel());
          await run(tester, 10);
          expect(armed.isArmed, isFalse);
          hideGate!.complete();
          await run(tester, 500);
          expect(pipeline.starts, starts);
          expect(fcitx.sent, isEmpty);
          expectHidden();
        });

        sessionTest('$where，$key：不按第二次 Esc 时正常录音', (tester) async {
          await prepare(tester);
          final starts = pipeline.starts;
          unawaited(controller.cancel());
          await run(tester, 10);
          press();
          press();
          await run(tester, 10);
          hideGate!.complete();
          await run(tester, 300);
          expect(pipeline.starts, starts + 1);
          expect(controller.state, HotkeyState.recording);
          expect(armed.isArmed, isTrue);
          pipeline.cloud = false;
          pipeline.stopGate = null;
          unawaited(controller.hide());
          await run(tester, 300);
          expect(fcitx.sent, [original]);
          expectHidden();
        });
      }
    }

    for (final (where, prepare) in cancels) {
      for (final (key, press) in keys) {
        sessionTest('$where，Esc、$key，隐藏完成之前打开设置：不开始，Esc 归还', (tester) async {
          await prepare(tester);
          final starts = pipeline.starts;
          unawaited(controller.cancel());
          await run(tester, 10);
          press();
          await run(tester, 10);
          expect(armed.isArmed, isTrue);
          tray.onShowSettings!();
          await run(tester, 10);
          expect(armed.isArmed, isFalse);
          hideGate!.complete();
          hideGate = null;
          await run(tester, 1000);
          expect(armed.isArmed, isFalse);
          expect(pipeline.starts, starts);
          expect(fcitx.sent, isEmpty);
          // 已经空闲时设置会打开，不留给后面的用例
          service.onConfigurationClose!();
          await run(tester, 1000);
          expect(pipeline.starts, starts);
        });
      }
    }

    sessionTest('收尾时 Esc、说话键：隐藏期间 Esc 仍然捕获，能放弃', (tester) async {
      await speak(tester);
      pipeline.stopGate = Completer();
      hideGate = Completer();
      await press(tester);
      unawaited(controller.cancel());
      await run(tester, 10);
      unawaited(controller.show());
      await run(tester, 10);
      pipeline.stopGate!.complete();
      await run(tester, 10);
      expect(armed.isArmed, isTrue);
      unawaited(controller.cancel());
      await run(tester, 10);
      hideGate!.complete();
      await run(tester, 500);
      expect(pipeline.starts, 1);
      expect(fcitx.sent, isEmpty);
      expectHidden();
    });
  });

  group('Esc 的提示', () {
    bool shown(WidgetTester tester, String hint) =>
        Visibility.of(tester.element(find.text(hint)));

    /// 卡片还在，停在探测 GNOME 扩展
    void holdCommit() {
      fcitx.available = false;
      gnome.probeGate = Completer();
    }

    sessionTest('开始上屏后不再提示，卡片大小不变', (tester) async {
      await speak(tester);
      pipeline.stopGate = Completer();
      holdCommit();
      await press(tester);
      // 等卡片展开完
      await run(tester, 400);
      expect(shown(tester, 'Esc 取消'), isTrue, reason: '识别中 Esc 有效');
      final size = tester.getRect(card);
      pipeline.stopGate!.complete();
      await run(tester, 30);
      expect(CancelKeyService.instance.isArmed, isFalse);
      expectCard(find.text(original));
      expect(shown(tester, 'Esc 取消'), isFalse);
      expect(tester.getRect(card), size);
    });

    sessionTest('等待新录音时 Esc 有效，仍然提示；松开后不再提示', (tester) async {
      await speak(tester);
      pipeline.stopGate = Completer();
      holdCommit();
      await press(tester);
      unawaited(controller.show());
      await run(tester, 10);
      pipeline.stopGate!.complete();
      await run(tester, 30);
      expect(CancelKeyService.instance.isArmed, isTrue);
      expect(shown(tester, 'Esc 取消'), isTrue);
      unawaited(controller.hide());
      await run(tester, 20);
      expect(CancelKeyService.instance.isArmed, isFalse);
      expect(shown(tester, 'Esc 取消'), isFalse);
    });

    sessionTest('收尾时按下说话键，窗口隐藏后、还在上屏时松开：旧文字不回到界面', (tester) async {
      await speak(tester);
      fcitx.gate = Completer();
      pipeline.stopGate = Completer();
      await press(tester);
      unawaited(controller.show());
      await run(tester, 20);
      pipeline.stopGate!.complete();
      await run(tester, 100);
      expect(mapped, isFalse);
      final events = <CapsuleStateData>[];
      final sub = states.stream.listen(events.add);
      unawaited(controller.hide());
      await run(tester, 20);
      expect(CancelKeyService.instance.isArmed, isFalse);
      expect(events.where((e) => e.recognizedText.isNotEmpty), isEmpty);
      unawaited(sub.cancel());
      fcitx.gate!.complete();
      await run(tester, 200);
      expect(fcitx.sent, [original]);
      expectHidden();
    });

    sessionTest('润色完成、开始上屏后不再提示', (tester) async {
      await speak(tester);
      holdCommit();
      await press(tester, SubmitMode.polish);
      polisher.onPartial(PolishStage.polishing, polished);
      await run(tester, 400);
      expect(shown(tester, 'Esc 用原话'), isTrue);
      final size = tester.getRect(card);
      polisher.gate!
          .complete(const PolishOutcome(text: polished, usedOriginal: false));
      await run(tester, 30);
      expect(shown(tester, 'Esc 用原话'), isFalse);
      expect(tester.getRect(card), size);
    });

    sessionTest('切换键上屏中断时保住的文字：没有捕获 Esc，不提示', (tester) async {
      await speak(tester);
      pipeline.endpoints.add(interrupted(lost: true));
      await run(tester, 300);
      holdCommit();
      unawaited(controller.toggle());
      await run(tester, 20);
      expect(CancelKeyService.instance.isArmed, isFalse);
      expectCard(find.text(original));
      expect(shown(tester, 'Esc 取消'), isFalse);
    });
  });

  group('设置窗口关闭途中按键', () {
    /// 打开设置再关闭，停在隐藏设置窗口
    Future<void> closing(WidgetTester tester) async {
      tray.onShowSettings!();
      await run(tester, 1000);
      expect(find.byType(SettingsWindow), findsOneWidget);
      hideGate = Completer();
      service.onConfigurationClose!();
      await run(tester, 20);
      expect(controller.configurationOpen, isTrue);
    }

    Future<void> closed(WidgetTester tester) async {
      hideGate!.complete();
      hideGate = null;
      await run(tester, 1000);
      expect(find.byType(SettingsWindow), findsNothing);
    }

    for (final (key, press) in [
      ('切换键', () => unawaited(controller.toggle())),
      ('润色键', () => unawaited(controller.toggle(mode: SubmitMode.polish))),
      ('说话键', () => unawaited(controller.show())),
    ]) {
      sessionTest('$key：关完就开始一次录音，照常上屏', (tester) async {
        await closing(tester);
        press();
        press();
        await run(tester, 20);
        expect(pipeline.starts, 0);
        expect(CancelKeyService.instance.isArmed, isTrue);
        await closed(tester);
        expect(pipeline.starts, 1);
        expect(controller.state, HotkeyState.recording);
        expectDot(tester, OrbPhase.preparing);
        unawaited(controller.hide());
        await run(tester, 300);
        expect(fcitx.sent, [original]);
        expectHidden(position: null);
      });

      for (final (how, drop) in [
        ('松开', () => unawaited(controller.hide())),
        ('按 Esc', () => unawaited(controller.cancel())),
      ]) {
        sessionTest('$key，关完之前又$how：不开始，Esc 归还', (tester) async {
          await closing(tester);
          press();
          await run(tester, 20);
          drop();
          await run(tester, 20);
          expect(CancelKeyService.instance.isArmed, isFalse);
          await closed(tester);
          expect(pipeline.starts, 0);
          expectHidden(position: null);
        });
      }

      sessionTest('$key，有上屏失败的文字：卡片回来，不开始', (tester) async {
        await failCommit(tester);
        await closing(tester);
        press();
        await closed(tester);
        expectCard(find.text('"$original"'));
        expect(pipeline.starts, 1);
        expect(fcitx.sent, [original]);
        expect(CancelKeyService.instance.isArmed, isFalse);
      });

      sessionTest('$key，原来是没有文字的错误：照常开始', (tester) async {
        pipeline.startError = PipelineError.audioInitFailed;
        unawaited(controller.toggle());
        await run(tester, 300);
        expectCard(find.text('刷新检测'));
        pipeline.startError = PipelineError.none;
        await closing(tester);
        press();
        await closed(tester);
        expect(pipeline.starts, 2);
        expect(controller.state, HotkeyState.recording);
        expectDot(tester, OrbPhase.preparing);
      });
    }

    sessionTest('放弃之后再按一次：开始一次', (tester) async {
      await closing(tester);
      unawaited(controller.show());
      await run(tester, 10);
      unawaited(controller.hide());
      await run(tester, 10);
      unawaited(controller.show());
      await closed(tester);
      expect(pipeline.starts, 1);
      expect(controller.state, HotkeyState.recording);
    });

    sessionTest('设置开着时按键：照旧说明原因，不录音', (tester) async {
      tray.onShowSettings!();
      await run(tester, 1000);
      unawaited(controller.toggle());
      await run(tester, 500);
      expect(pipeline.starts, 0);
      expect(CancelKeyService.instance.isArmed, isFalse);
      service.onConfigurationClose!();
      await run(tester, 1000);
      expect(pipeline.starts, 0, reason: '关闭之前的按键不补');
    });
  });

  sessionTest('设置窗口的标题跟随界面语言，在设置里换语言也马上更新', (tester) async {
    final lang = LanguageService.instance;
    addTearDown(() => lang.switchLanguage('zh'));
    for (final (code, expected) in [
      ('zh', 'Nextalk — 设置'),
      ('en', 'Nextalk — Settings')
    ]) {
      await lang.switchLanguage(code);
      tray.onShowSettings!();
      await run(tester, 1000);
      expect(title, expected);
      service.onConfigurationClose!();
      await run(tester, 1000);
      expect(title, 'Nextalk');
    }
    tray.onShowSettings!();
    await run(tester, 1000);
    tester
        .widgetList<DropdownButton<String>>(
            find.byType(DropdownButton<String>, skipOffstage: false))
        .firstWhere((b) => b.value == 'en')
        .onChanged!('zh');
    await run(tester, 100);
    expect(title, 'Nextalk — 设置');
    service.onConfigurationClose!();
    await run(tester, 1000);
    expect(title, 'Nextalk');
  });

  group('错误卡片的重新下载', () {
    for (final (type, name) in [
      (CapsuleErrorType.modelNotFound, '没有模型'),
      (CapsuleErrorType.modelIncomplete, '模型不完整'),
      (CapsuleErrorType.modelLoadFailed, '加载失败'),
    ]) {
      sessionTest('$name：打开正在用的引擎的页面', (tester) async {
        final settings = SettingsService.instance..resetForTest();
        addTearDown(settings.resetForTest);
        settings.setActualEngineType(EngineType.sensevoice);
        expect(settings.engineType, isNot(EngineType.sensevoice));
        mapped = true;
        unawaited(service.show());
        states.add(CapsuleStateData.error(type));
        await run(tester, 400);
        await tester.tap(find.text('重新下载'));
        await run(tester, 1000);
        expect(
            tester.widget<SettingsWindow>(find.byType(SettingsWindow))
                .initialEngine,
            EngineType.sensevoice);
        service.onConfigurationClose!();
        await run(tester, 1000);
      });
    }
  });

  group('标点模型在录音途中下载完', () {
    late int loads;
    late _PunctuationModels models;

    setUp(() {
      loads = 0;
      models = _PunctuationModels();
      SettingsService.instance.setActualEngineType(EngineType.zipformer);
      PunctuationService.resetForTest();
      PunctuationService.create = (_) {
        loads++;
        return null;
      };
    });
    tearDown(() {
      PunctuationService.resetForTest();
      SettingsService.instance.resetForTest();
    });

    sessionTest('录音和上屏时不加载，上屏后才加载', (tester) async {
      unawaited(setUpPunctuatorIfZipformer(models));
      await speak(tester);
      models.ready.complete(ModelError.none);
      await run(tester, 100);
      expect(loads, 0);
      fcitx.gate = Completer();
      await press(tester);
      await run(tester, 100);
      expect(controller.state, HotkeyState.submitting);
      expect(loads, 0);
      fcitx.gate!.complete();
      await run(tester, 100);
      expect(fcitx.sent, [original]);
      expect(loads, 1);
    });

    sessionTest('按 Esc 取消后加载', (tester) async {
      unawaited(setUpPunctuatorIfZipformer(models));
      await speak(tester);
      models.ready.complete(ModelError.none);
      await run(tester, 100);
      expect(loads, 0);
      unawaited(controller.cancel());
      await run(tester, 300);
      expect(loads, 1);
    });

    sessionTest('空闲时模型已经装好：马上加载', (tester) async {
      models.ready.complete(ModelError.none);
      unawaited(setUpPunctuatorIfZipformer(models));
      await tester.idle();
      expect(loads, 1);
    });
  });
}

class _PunctuationModels extends _ReadyModelManager {
  /// 第一次用到时在假时钟里创建
  late final ready = Completer<ModelError>();

  @override
  Future<ModelError> ensurePunctuationModelReady(
          {ProgressCallback? onProgress,
          String? urlOverride,
          String? sha256Override}) =>
      ready.future;

  @override
  Future<bool> discardDamagedPunctuationModel() async => false;
}
