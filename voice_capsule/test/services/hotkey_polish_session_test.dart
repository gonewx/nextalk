import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:voice_capsule/services/window_service.dart';
import 'package:voice_capsule/services/asr/deepseek_asr_engine.dart';
import 'package:voice_capsule/services/audio_capture.dart';
import 'package:voice_capsule/services/audio_inference_pipeline.dart';
import 'package:voice_capsule/services/cancel_key_service.dart';
import 'package:voice_capsule/services/fcitx_client.dart';
import 'package:voice_capsule/services/hotkey_controller.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/services/polish/polish_service.dart';
import 'package:voice_capsule/state/capsule_state.dart';

class PolishPipeline extends AudioInferencePipeline {
  PolishPipeline({required this.cloud})
      : super(
            audioCapture: AudioCapture(),
            asrEngine: DeepSeekAsrEngine(),
            modelManager: ModelManager());
  final bool cloud;
  int starts = 0;
  int cancels = 0;
  String transcript = '原文';
  @override
  bool get isCloud => cloud;
  @override
  Future<PipelineError> start() async {
    starts++;
    return PipelineError.none;
  }

  @override
  Future<String> stop() async => transcript;
  @override
  Future<void> cancel() async {
    cancels++;
  }
}

class RecordingFcitx extends FcitxClient {
  final sent = <String>[];
  final checking = Completer<void>();

  /// 录音开始时也会查询，要等录音开始后再设置，才能停在提交这一步
  Completer<bool>? available;
  @override
  Future<bool> isAvailable() async {
    final gate = available;
    if (gate == null) return true;
    if (!checking.isCompleted) checking.complete();
    return gate.future;
  }

  @override
  Future<void> captureTarget() async {}

  @override
  Future<bool> sendText(String text, {bool Function()? isCancelled}) async {
    if (isCancelled?.call() ?? false) return false;
    sent.add(text);
    return true;
  }
}

class FakePolisher implements Polisher {
  int prewarmCalls = 0;
  int runCalls = 0;
  String? lastOriginal;
  SubmitMode? lastMode;
  PolishCancel? lastCancel;
  void Function(PolishStage stage, String partial)? lastOnPartial;
  Completer<PolishOutcome>? gate;
  final started = Completer<void>();
  PolishOutcome Function(String original)? result;

  @override
  bool get modelReady => true;

  @override
  Future<void> prewarm() async {
    prewarmCalls++;
  }

  @override
  Future<PolishOutcome> run(
    String original,
    SubmitMode mode, {
    void Function(PolishStage stage, String partial)? onPartial,
    PolishCancel? cancel,
  }) async {
    runCalls++;
    lastOriginal = original;
    lastMode = mode;
    lastCancel = cancel;
    lastOnPartial = onPartial;
    if (!started.isCompleted) started.complete();
    if (gate != null) return gate!.future;
    return result?.call(original) ??
        const PolishOutcome(text: '润色后', usedOriginal: false);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late PolishPipeline pipeline;
  late RecordingFcitx fcitx;
  late FakePolisher polisher;
  late StreamController<CapsuleStateData> states;
  late List<CapsuleStateData> emitted;
  final controller = HotkeyController.instance;

  Future<void> setUpController({bool cloud = false}) async {
    pipeline = PolishPipeline(cloud: cloud);
    fcitx = RecordingFcitx();
    polisher = FakePolisher();
    states = StreamController.broadcast(sync: true);
    emitted = [];
    states.stream.listen(emitted.add);
    await controller.initialize(
        pipeline: pipeline,
        fcitxClient: fcitx,
        stateController: states,
        polisher: polisher);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('window_manager'),
        (call) async {
      if (call.method == 'getBounds') {
        return {'x': 0.0, 'y': 0.0, 'width': 400.0, 'height': 120.0};
      }
      if (call.method.startsWith('is')) return false;
      return null;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('nextalk/window'), (call) async => null);
    final display = {
      'id': 'test',
      'name': 'test',
      'size': {'width': 1024.0, 'height': 768.0},
      'visiblePosition': {'dx': 0.0, 'dy': 0.0},
      'visibleSize': {'width': 1024.0, 'height': 768.0},
      'scaleFactor': 1.0
    };
    messenger.setMockMethodCallHandler(
        const MethodChannel('dev.leanflutter.plugins/screen_retriever'),
        (call) async {
      if (call.method == 'getCursorScreenPoint') return {'dx': 0.0, 'dy': 0.0};
      if (call.method == 'getPrimaryDisplay') return display;
      if (call.method == 'getAllDisplays') {
        return {
          'displays': [display]
        };
      }
      return null;
    });
    await WindowService.instance.initialize();
    dir = await Directory.systemTemp.createTemp('polish-session-test');
    CancelKeyService.markerPathOverride = '${dir.path}/recording';
    CancelKeyService.gnomeEnabled = false;
  });
  tearDown(() async {
    controller.onPolishFallback = null;
    await controller.dispose();
    await WindowService.instance.dispose();
    await pipeline.dispose();
    await states.close();
    CancelKeyService.markerPathOverride = null;
    CancelKeyService.gnomeEnabled = true;
    await dir.delete(recursive: true);
  });

  test('plain stop does not call polisher', () async {
    await setUpController();
    await controller.toggle();
    await controller.toggle();
    expect(polisher.runCalls, 0);
    expect(polisher.prewarmCalls, 0);
    expect(fcitx.sent, ['原文']);
    expect(controller.lastOriginalText, '原文');
    expect(controller.state, HotkeyState.idle);
  });

  test('tray menu is rebuilt only when last original becomes available',
      () async {
    await setUpController();
    var rebuilds = 0;
    final original = controller.rebuildTrayMenu;
    controller.rebuildTrayMenu = () async {
      rebuilds++;
      throw StateError('tray failed');
    };
    addTearDown(() => controller.rebuildTrayMenu = original);
    await controller.toggle();
    await controller.toggle();
    expect(rebuilds, 1);
    pipeline.transcript = '第二次';
    await controller.toggle();
    await controller.toggle();
    expect(rebuilds, 1);
    expect(fcitx.sent, ['原文', '第二次']);
    expect(controller.lastOriginalText, '第二次');
  });

  test('窗口一出现就打开麦克风，不等定位完成', () async {
    await setUpController();
    final toggling = controller.toggle();
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(pipeline.starts, 1);
    await toggling;
  });

  test('说话键碰一下就松开：放弃，不上屏；按住再松开才上屏', () async {
    await setUpController();
    await controller.show();
    await controller.hide();
    expect(pipeline.cancels, 1);
    expect(fcitx.sent, isEmpty);
    expect(controller.state, HotkeyState.idle);

    await controller.show();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await controller.hide();
    expect(fcitx.sent, ['原文']);
  });

  test('polish stop commits polished text', () async {
    await setUpController();
    await controller.toggle();
    await controller.toggle(mode: SubmitMode.polish);
    expect(polisher.runCalls, 1);
    expect(polisher.lastOriginal, '原文');
    expect(polisher.lastMode, SubmitMode.polish);
    expect(fcitx.sent, ['润色后']);
    expect(controller.lastOriginalText, '原文');
    expect(controller.state, HotkeyState.idle);
  });

  test('translate stop passes translate mode', () async {
    await setUpController();
    await controller.toggle();
    await controller.toggle(mode: SubmitMode.translate);
    expect(polisher.lastMode, SubmitMode.translate);
    expect(fcitx.sent, ['润色后']);
  });

  test('prewarm only when starting with polish key', () async {
    await setUpController();
    await controller.toggle(mode: SubmitMode.polish);
    expect(polisher.prewarmCalls, 1);
    expect(controller.state, HotkeyState.recording);
    await controller.cancel();
    await controller.toggle();
    expect(polisher.prewarmCalls, 1);
    await controller.cancel();
  });

  for (final cloud in [false, true]) {
    final label = cloud ? ' (cloud)' : '';
    test('esc during polishing commits original$label', () async {
      await setUpController(cloud: cloud);
      polisher.gate = Completer<PolishOutcome>();
      await controller.toggle();
      final stopping = controller.toggle(mode: SubmitMode.polish);
      await polisher.started.future;
      expect(emitted.last.state, CapsuleState.polishing);
      expect(CancelKeyService.instance.isArmed, isTrue);
      await controller.cancel();
      expect(polisher.lastCancel!.isCancelled, isTrue);
      polisher.gate!.complete(const PolishOutcome(
          text: '原文', usedOriginal: true, reason: 'cancelled'));
      await stopping;
      expect(CancelKeyService.instance.isArmed, isFalse);
      expect(fcitx.sent, ['原文']);
      expect(pipeline.cancels, 0);
      expect(controller.lastOriginalText, '原文');
      expect(controller.state, HotkeyState.idle);
    });

    test('esc/hotkeys after polishing but before commit change nothing$label',
        () async {
      await setUpController(cloud: cloud);
      await controller.toggle();
      fcitx.available = Completer<bool>();
      final stopping = controller.toggle(mode: SubmitMode.polish);
      await fcitx.checking.future;
      await controller.cancel();
      await controller.show();
      await controller.toggle();
      fcitx.available!.complete(true);
      await stopping;
      expect(fcitx.sent, ['润色后']);
      expect(pipeline.starts, 1);
      expect(pipeline.cancels, 0);
      expect(controller.state, HotkeyState.idle);
    });

    test('show during polishing commits original and does not record$label',
        () async {
      await setUpController(cloud: cloud);
      polisher.gate = Completer<PolishOutcome>();
      await controller.toggle();
      final stopping = controller.toggle(mode: SubmitMode.polish);
      await polisher.started.future;
      await controller.show();
      await stopping;
      expect(polisher.lastCancel!.isCancelled, isTrue);
      expect(fcitx.sent, ['原文']);
      expect(pipeline.starts, 1);
      expect(controller.state, HotkeyState.idle);
    });
  }

  test('hotkey during polishing commits original and does not record',
      () async {
    await setUpController();
    polisher.gate = Completer<PolishOutcome>();
    await controller.toggle();
    final stopping = controller.toggle(mode: SubmitMode.polish);
    await polisher.started.future;
    await controller.toggle(mode: SubmitMode.translate);
    await stopping;
    expect(polisher.lastCancel!.isCancelled, isTrue);
    expect(fcitx.sent, ['原文']);
    expect(pipeline.starts, 1);
    expect(controller.state, HotkeyState.idle);
  });

  test('late polish result after cancel is not committed', () async {
    await setUpController();
    polisher.gate = Completer<PolishOutcome>();
    await controller.toggle();
    final stopping = controller.toggle(mode: SubmitMode.polish);
    await polisher.started.future;
    await controller.cancel();
    await stopping;
    // 润色器无视取消，之后又返回了润色结果，并继续推送 partial
    polisher.gate!
        .complete(const PolishOutcome(text: '润色后', usedOriginal: false));
    polisher.lastOnPartial!(PolishStage.polishing, '迟到');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(fcitx.sent, ['原文']);
    expect(emitted.last.state, isNot(CapsuleState.polishing));
  });

  test('empty transcript skips polisher', () async {
    await setUpController();
    pipeline.transcript = '';
    await controller.toggle();
    await controller.toggle(mode: SubmitMode.polish);
    expect(polisher.runCalls, 0);
    expect(fcitx.sent, isEmpty);
    expect(controller.state, HotkeyState.idle);
  });

  test('fallback callback fires on model missing', () async {
    await setUpController();
    final fallbacks = <PolishOutcome>[];
    controller.onPolishFallback = fallbacks.add;
    polisher.result = (original) => PolishOutcome(
        text: original, usedOriginal: true, reason: 'model_missing');
    await controller.toggle();
    await controller.toggle(mode: SubmitMode.polish);
    expect(fallbacks, hasLength(1));
    expect(fallbacks.single.reason, 'model_missing');
    expect(fcitx.sent, ['原文']);
  });

  test('fallback callback fires after the text is committed', () async {
    await setUpController();
    final sentAtCallback = <List<String>>[];
    controller.onPolishFallback = (_) => sentAtCallback.add([...fcitx.sent]);
    polisher.result = (original) =>
        PolishOutcome(text: original, usedOriginal: true, reason: 'timeout');
    await controller.toggle();
    await controller.toggle(mode: SubmitMode.polish);
    expect(sentAtCallback, [
      ['原文']
    ]);
  });

  test('fallback callback not fired on cancel', () async {
    await setUpController();
    final fallbacks = <PolishOutcome>[];
    controller.onPolishFallback = fallbacks.add;
    polisher.gate = Completer<PolishOutcome>();
    await controller.toggle();
    final stopping = controller.toggle(mode: SubmitMode.polish);
    await polisher.started.future;
    await controller.cancel();
    polisher.gate!.complete(const PolishOutcome(
        text: '原文', usedOriginal: true, reason: 'cancelled'));
    await stopping;
    expect(fallbacks, isEmpty);
    expect(fcitx.sent, ['原文']);
  });

  test('polisher throwing commits original', () async {
    await setUpController();
    polisher.result = (_) => throw StateError('boom');
    await controller.toggle();
    await controller.toggle(mode: SubmitMode.polish);
    expect(fcitx.sent, ['原文']);
    expect(controller.state, HotkeyState.idle);
  });

  test('partials update capsule; translate stage keeps original and polished',
      () async {
    await setUpController();
    polisher.gate = Completer<PolishOutcome>();
    await controller.toggle();
    final stopping = controller.toggle(mode: SubmitMode.translate);
    await polisher.started.future;
    polisher.lastOnPartial!(PolishStage.polishing, '润色');
    expect(emitted.last.recognizedText, '原文');
    expect(emitted.last.polishPartial, '润色');
    expect(emitted.last.polished, '');
    expect(emitted.last.polishStage, PolishStage.polishing);
    // 译文还没出字时，润色结果已经随状态带上
    polisher.lastOnPartial!(PolishStage.translating, '');
    expect(emitted.last.polished, '润色');
    expect(emitted.last.polishPartial, '');
    expect(emitted.last.polishStage, PolishStage.translating);
    polisher.lastOnPartial!(PolishStage.translating, 'Pol');
    expect(emitted.last.recognizedText, '原文');
    expect(emitted.last.polished, '润色');
    expect(emitted.last.polishPartial, 'Pol');
    expect(emitted.last.polishStage, PolishStage.translating);
    polisher.gate!
        .complete(const PolishOutcome(text: 'Polished', usedOriginal: false));
    await stopping;
    expect(fcitx.sent, ['Polished']);
    expect(controller.lastOriginalText, '原文');
  });

  test('null polisher keeps plain behavior for polish key', () async {
    pipeline = PolishPipeline(cloud: false);
    fcitx = RecordingFcitx();
    polisher = FakePolisher();
    states = StreamController.broadcast();
    await controller.initialize(
        pipeline: pipeline, fcitxClient: fcitx, stateController: states);
    await controller.toggle(mode: SubmitMode.polish);
    await controller.toggle(mode: SubmitMode.polish);
    expect(fcitx.sent, ['原文']);
    expect(controller.state, HotkeyState.idle);
  });
}
