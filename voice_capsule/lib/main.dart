import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';

import 'app/nextalk_app.dart';
import 'constants/app_info.dart';
import 'constants/hotkey_constants.dart';
import 'constants/settings_constants.dart';
import 'services/asr/asr_engine.dart';
import 'services/asr/asr_engine_factory.dart';
import 'services/asr/engine_initializer.dart';
import 'services/audio_capture.dart';
import 'services/audio_inference_pipeline.dart';
import 'services/cancel_key_service.dart';
import 'services/fcitx_client.dart';
import 'services/fcitx_launcher.dart';
import 'services/hotkey_controller.dart';
import 'services/hotkey_service.dart';
import 'services/input_doctor.dart';
import 'services/language_service.dart';
import 'services/model_manager.dart';
import 'services/polish/llama_server_process.dart';
import 'services/polish/polish_service.dart';
import 'services/portal_hotkey_service.dart';
import 'services/punctuation_service.dart';
import 'utils/exit_signal_handler.dart';
import 'services/settings_service.dart';
import 'services/single_instance.dart';
import 'services/tray_service.dart';
import 'services/update_service.dart';
import 'services/window_service.dart';
import 'state/capsule_state.dart';
import 'ui/voice_orb.dart';
import 'utils/diagnostic_logger.dart';
import 'cli/audio_command.dart';

/// Nextalk Voice Capsule 入口
/// Story 3-6: 完整业务流串联
/// Story 3-7: 全局错误边界与诊断日志
/// Story 2-7: 支持多引擎 ASR
/// SCP-002: 极简架构 - 系统快捷键 + --toggle 参数

/// 将 EngineType 转换为 ASREngineType
ASREngineType _toASREngineType(EngineType type) {
  return switch (type) {
    EngineType.zipformer => ASREngineType.zipformer,
    EngineType.sensevoice => ASREngineType.sensevoice,
    EngineType.qwen3Asr => ASREngineType.qwen3Asr,
    EngineType.deepseek => ASREngineType.deepseek,
  };
}

/// 处理命令行参数
///
/// 支持的命令：
/// help: 显示帮助信息
/// audio [...]: 音频设备配置命令 (Story 3-9)
/// --toggle: 切换窗口/录音状态
/// --toggle-polish: 切换录音，结束时润色
/// --toggle-translate: 切换录音，结束时翻译
/// --show: 显示窗口并开始录音
/// --hide: 隐藏窗口并停止录音
/// --cancel: 取消当前录音，丢弃识别结果
///
/// 返回 true 表示应用应该继续运行，false 表示应该退出
Future<bool> _handleCommandLineArgs(List<String> args) async {
  if (args.isEmpty) {
    return true; // 无参数，正常启动
  }

  final command = args[0];
  if (command == 'doctor') {
    exit(await inputDoctor(
        json: args.contains('--json'),
        selfTest: args.contains('--self-test'),
        export: args.contains('--export')));
  }

  // help / --help / -h: 显示帮助
  if (command == 'help' || command == '--help' || command == '-h') {
    _printHelp();
    exit(0);
  }

  // version / --version / -v: 显示版本
  if (command == 'version' || command == '--version' || command == '-v') {
    _printVersion();
    exit(0);
  }

  // Story 3-9: audio 子命令
  if (command == 'audio') {
    final subArgs = args.length > 1 ? args.sublist(1) : <String>[];
    final exitCode = await AudioCommand.execute(subArgs);
    exit(exitCode);
  }

  // 检查是否是命令参数
  if (command == '--toggle' ||
      command == '--toggle-polish' ||
      command == '--toggle-translate' ||
      command == '--show' ||
      command == '--hide' ||
      command == '--cancel') {
    final cmdName = command.substring(2); // 移除 '--' 前缀

    // 尝试发送命令给运行中的实例
    final sent =
        await SingleInstance.instance.sendCommandToRunningInstance(cmdName);

    final decision = decideCommandAction(command, commandSent: sent);
    _pendingStartupCommand = decision.pendingCommand;

    if (sent) {
      // ignore: avoid_print
      print('[main] 命令已发送到运行中的实例: $cmdName');
    } else if (decision.pendingCommand != null) {
      // ignore: avoid_print
      print('[main] 无运行实例，启动应用并在就绪后执行: $cmdName');
    } else {
      // ignore: avoid_print
      print('[main] 无运行实例，忽略 hide 命令');
    }
    return decision.shouldContinue;
  }

  // 未知命令，显示帮助
  // ignore: avoid_print
  print('未知命令: $command\n');
  _printHelp();
  exit(1);
}

/// [decideCommandAction] 的结果
@visibleForTesting
class StartupDecision {
  const StartupDecision({
    required this.shouldContinue,
    required this.pendingCommand,
  });

  /// 是否继续把应用启动起来
  final bool shouldContinue;

  /// 应用就绪后需要补执行的命令 (null 表示无)
  final String? pendingCommand;
}

/// 决定 --toggle/--show/--hide 在"命令是否已送达运行中实例"下各自该怎么做。
///
/// 抽成无 IO 的纯函数只为可测: 冷启动漏掉 pendingCommand 会让用户的第一次
/// 按键静默丢失(应用被拉起但窗口不显示、录音不开始), 这是必须有回归护栏的分支。
@visibleForTesting
StartupDecision decideCommandAction(String command,
    {required bool commandSent}) {
  if (commandSent) {
    // 已有实例接手, 本进程只是个信使, 直接退出
    return const StartupDecision(shouldContinue: false, pendingCommand: null);
  }
  if (command == '--toggle' ||
      command == '--toggle-polish' ||
      command == '--toggle-translate' ||
      command == '--show') {
    // 冷启动: 记住原始意图, 待引擎预热完再补执行
    return StartupDecision(
        shouldContinue: true, pendingCommand: command.substring(2));
  }
  // --hide / --cancel 且无实例: 无事可做
  return const StartupDecision(shouldContinue: false, pendingCommand: null);
}

/// 收到退出信号时的清理，总时限由 watchExitSignals 控制
@visibleForTesting
Future<void> cleanUpOnSignal() async {
  ModelManager.stopExtracting();
  HotkeyController.instance.dropPendingStart();
  await Future.wait([
    CancelKeyService.instance.dispose(),
    if (_llamaServer != null) _llamaServer!.stop(),
  ]);
}

/// 冷启动时用户的原始意图 (--toggle / --show)，待应用就绪后补执行。
///
/// 只在"没有运行实例"的冷启动路径被赋值; 常驻实例走 socket, 与此无关。
String? _pendingStartupCommand;

/// 补执行冷启动意图。
///
/// 走与 socket 命令完全相同的入口 (HotkeyController)，避免两条路径行为分叉。
/// 失败只记日志: 应用已经起来了, 用户再按一次快捷键即可, 不该因此让启动失败。
void _runPendingStartupCommand() {
  final command = _pendingStartupCommand;
  if (command == null) return;
  _pendingStartupCommand = null;

  DiagnosticLogger.instance.info('main', '冷启动补执行命令: $command');
  try {
    // toggle 与 show 在 idle 状态下等价(都是开始录音), 但仍分别派发以保持
    // 与 socket 路径一致的语义
    if (command == 'show') {
      HotkeyController.instance.show();
    } else if (command == 'toggle-polish') {
      HotkeyController.instance.toggle(mode: SubmitMode.polish);
    } else if (command == 'toggle-translate') {
      HotkeyController.instance.toggle(mode: SubmitMode.translate);
    } else {
      HotkeyController.instance.toggle();
    }
  } catch (e) {
    DiagnosticLogger.instance.warn('main', '冷启动补执行 $command 失败(不影响应用运行): ${e.runtimeType}');
  }
}

/// 打印帮助信息
void _printHelp() {
  // ignore: avoid_print
  print('''
Nextalk - Linux 离线语音输入

用法:
  nextalk                    启动应用；已经在运行时打开设置
  nextalk help               显示此帮助
  nextalk doctor [--json] [--self-test] [--export]  检查输入能力、隔离自检或导出诊断报告
  nextalk version            显示版本信息
  nextalk audio [子命令]      音频设备配置

  nextalk --toggle           切换窗口/录音状态
  nextalk --toggle-polish    切换录音，结束时润色后上屏
  nextalk --toggle-translate 切换录音，结束时翻译后上屏
  nextalk --show             显示窗口并开始录音
  nextalk --hide             隐藏窗口并停止录音
  nextalk --cancel           取消当前录音，不上屏 (录音时也可直接按 Esc)

音频子命令:
  nextalk audio              交互模式选择设备
  nextalk audio <序号>       设置指定设备
  nextalk audio default      恢复默认设备
  nextalk audio list         列出所有设备
  nextalk audio help         显示音频命令帮助

更多信息: $appRepoUrl
''');
}

/// 打印版本信息
void _printVersion() {
  // ignore: avoid_print
  print('Nextalk v$appVersion');
}

/// 预初始化 ASR 引擎
///
/// 在应用启动时预先初始化引擎，触发 onnxruntime JIT 编译，
/// 避免第一次录音时因编译延迟导致丢失语音。
Future<void> _preInitializeEngine(ModelManager modelManager) async {
  final engine = _asrEngine;
  if (engine == null || engine.isInitialized) {
    return;
  }

  final error = await _loadEngine(engine, modelManager);
  if (error == ASRError.none) {
    DiagnosticLogger.instance.info('main', '✅ ASR 引擎预初始化完成');
  } else {
    DiagnosticLogger.instance.warn('main', '⚠️ ASR 引擎预初始化失败: ${error.name}');
  }
}

/// 加载并预热引擎
Future<ASRError> _loadEngine(ASREngine engine, ModelManager modelManager) async {
  // 与 AudioInferencePipeline.start() 共用同一配置构造 (杜绝配置漂移：
  // 引擎对已初始化实例直接返回，预热用错配置＝运行期用错配置)
  final error = await engine.initialize(AudioInferencePipeline.buildEngineConfig(
    engineType: engine.engineType,
    modelManager: modelManager,
    silenceThresholdSec: _pipeline?.vadConfig.silenceThresholdSec,
  ));
  if (error == ASRError.none && engine.engineType != ASREngineType.deepseek) {
    await _warmupEngineWithSilence(engine);
  }
  return error;
}

/// 先加载好新引擎再换掉旧的：加载失败时抛异常，旧引擎不受影响。
/// 加载期间仍可用旧引擎录音，等 [waitUntilIdle] 完成后才换
@visibleForTesting
Future<void> replaceEngine(
    AudioInferencePipeline pipeline, ASREngine newEngine,
    {required Future<ASRError> Function(ASREngine engine) load,
    required Future<void> Function() waitUntilIdle}) async {
  try {
    final error = await load(newEngine);
    if (error != ASRError.none) {
      DiagnosticLogger.instance.warn('main', '识别引擎加载失败: ${error.name}');
      throw StateError('识别引擎加载失败: ${error.name}');
    }
    await waitUntilIdle();
    while (pipeline.state == PipelineState.stopping) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  } catch (_) {
    newEngine.dispose();
    rethrow;
  }
  await pipeline.switchEngine(newEngine);
}

/// 创建启动时使用的引擎，首选的引擎没有装好时改用已装的
@visibleForTesting
Future<EngineInitResult> createStartupEngine(ModelManager modelManager,
        {Future<void> Function(String message)? notify}) =>
    EngineInitializer(modelManager,
            // 没有选过引擎时用已装的模型不算切换失败，不通知
            notify: SettingsService.instance.savedEngineType == null
                ? (_) async {}
                : notify)
        .initialize(
      preferredType: SettingsService.instance.engineType,
      enableDebugLog: false,
    );

/// Zipformer 模型装好后在后台确保标点模型并创建标点器，不阻塞启动和上屏。
/// 失败时只是不补标点；[afterRecording] 表示由录音结束触发，只按间隔重试网络错误
@visibleForTesting
Future<void> setUpPunctuatorIfZipformer(ModelManager modelManager,
    {bool afterRecording = false}) async {
  if (PunctuationService.current != null ||
      SettingsService.instance.actualEngineType != EngineType.zipformer ||
      !SettingsService.instance.autoPunctuation ||
      !modelManager.isEngineReady(EngineType.zipformer)) {
    return;
  }
  await PunctuationService.setUp(
    ensureModel: modelManager.ensurePunctuationModelReady,
    discardDamaged: modelManager.discardDamagedPunctuationModel,
    modelFile: modelManager.punctuationModelFilePath,
    afterRecording: afterRecording,
    waitUntilIdle: HotkeyController.instance.whenIdle,
  );
}

/// 启动时装配标点器，并在打开开关、录音结束和模型装好时补做；[loadEngine] 加载当前引擎
@visibleForTesting
void wireModelSetup(ModelManager modelManager, Stream<CapsuleStateData> states,
    Future<void> Function() loadEngine) {
  unawaited(setUpPunctuatorIfZipformer(modelManager));
  // 运行时在设置里打开自动补标点：后台装配标点器，下次录音即生效
  SettingsService.instance.onAutoPunctuationEnabled =
      () => unawaited(setUpPunctuatorIfZipformer(modelManager));
  // 上次网络出错，或模型是自己放进目录的：录音结束后再试
  states.where((data) => data.state == CapsuleState.idle).listen((_) =>
      unawaited(
          setUpPunctuatorIfZipformer(modelManager, afterRecording: true)));
  // 当前引擎的模型刚装好：补做启动时的加载，不用重启或重新选择
  SettingsService.instance.onModelInstalled = () async {
    if (!modelManager
        .isEngineReady(SettingsService.instance.actualEngineType)) {
      return;
    }
    await loadEngine();
    unawaited(setUpPunctuatorIfZipformer(modelManager));
  };
}

/// 用静音数据跑一轮真实推理，触发 onnxruntime 的懒初始化
/// (内存 arena 分配、图优化、量化 kernel 选择均发生在首次 Run)，
/// 避免用户第一次按快捷键时首块推理明显偏慢。
Future<void> _warmupEngineWithSilence(ASREngine engine) async {
  if (!engine.isInitialized) return;

  const warmupSamples = 12800; // 0.8s @ 16kHz，足以凑满流式模型首个 chunk
  final silence = calloc<Float>(warmupSamples); // calloc 归零即静音
  try {
    final sw = Stopwatch()..start();
    engine.acceptWaveform(16000, silence, warmupSamples);
    while (engine.isReady()) {
      engine.decode();
    }
    await engine.finalizeUtterance(); // 等推理完成并清空流状态，不影响首次真实识别
    sw.stop();
    DiagnosticLogger.instance
        .info('main', '✅ 引擎推理预热完成 (${sw.elapsedMilliseconds}ms)');
  } catch (e) {
    DiagnosticLogger.instance.warn('main', '⚠️ 引擎推理预热失败(不影响使用): ${e.runtimeType}');
  } finally {
    calloc.free(silence);
  }
}

/// 全局状态控制器 (用于 UI 更新)
final _stateController = StreamController<CapsuleStateData>.broadcast();

/// 全局服务实例
AudioCapture? _audioCapture;
ASREngine? _asrEngine;
AudioInferencePipeline? _pipeline;
FcitxClient? _fcitxClient;

/// 本地润色用的 llama-server 子进程 (按需启动，退出时结束)
LlamaServerProcess? _llamaServer;

/// 润色模型后台下载进行中标志 (防止重复下载)
bool _polishModelDownloading = false;

/// 装配润色服务。设置项通过闭包每次读取，运行期修改即时生效。
PolishService _createPolishService(ModelManager modelManager) {
  final settings = SettingsService.instance;
  String? modelPath() => modelManager.resolvePolishModelPath(
      settings.polishModel,
      customPath: settings.polishCustomModelPath);
  final server = LlamaServerProcess(
    binaryPath: LlamaServerProcess.defaultBinaryPath(),
    modelPath: modelPath,
    threads: settings.polishThreads,
    idleExit: settings.polishIdleExit,
  );
  _llamaServer = server;
  // 清理上次崩溃或被 kill 后残留的 llama-server，不阻塞启动
  unawaited(server.cleanupStale());
  return PolishService(
    server: server,
    modelPath: modelPath,
    timeout: () => settings.polishTimeout,
    maxChars: () => settings.polishMaxChars,
    translateTarget: () => settings.translateTarget,
    postProcessor: () => settings.textPostProcessor,
  );
}

/// 润色回退为原文后的处理：模型缺失时后台下载并通知，其余只写诊断日志。
void _onPolishFallback(PolishOutcome outcome, ModelManager modelManager) {
  final reason = outcome.reason ?? 'unknown';
  DiagnosticLogger.instance.warn('main', '润色回退为原文: $reason');
  if (reason != 'model_missing' || _polishModelDownloading) return;
  _polishModelDownloading = true;
  unawaited(_downloadPolishModelWithNotice(modelManager));
}

Future<void> _notifyDesktop(String zh, String en) async {
  try {
    await Process.run('notify-send', [
      '-a',
      'Nextalk',
      '-i',
      'dialog-information',
      'Nextalk',
      LanguageService.instance.isZh ? zh : en,
    ]);
  } catch (e) {
    DiagnosticLogger.instance.warn('main', '发送通知失败: ${e.runtimeType}');
  }
}

Future<void> _downloadPolishModelWithNotice(ModelManager modelManager) async {
  try {
    await _notifyDesktop('润色模型尚未下载，已在后台开始下载，本次已上屏原文',
        'Polish model is not downloaded yet. Downloading in background; original text was committed');
    final error = await modelManager
        .ensurePolishModelReady(SettingsService.instance.polishModel);
    if (error == ModelError.none) {
      await _notifyDesktop('润色模型下载完成，可以使用润色/翻译了',
          'Polish model downloaded. Polish and translate are ready');
    } else {
      DiagnosticLogger.instance.warn('main', '润色模型下载失败: ${error.name}');
      await _notifyDesktop('润色模型下载失败，请检查网络后重试',
          'Polish model download failed. Check the network and retry');
    }
  } catch (e) {
    DiagnosticLogger.instance.warn('main', '润色模型下载异常: ${e.runtimeType}');
  } finally {
    _polishModelDownloading = false;
  }
}

/// Story 3-10: Portal 全局快捷键服务 (可选，backend 不支持时保持 null)
PortalHotkeyService? _portalHotkeyService;

/// Story 3-10: 在后台非阻塞地探测并注册 Portal 全局快捷键。
///
/// 关键约束：**不能拖慢启动主路径**——portal backend 可能挂起，因此整个流程
/// 放在后台 Future 中，失败静默降级到系统快捷键 + nextalk-toggle 回退方案
/// (AC4)。注册结果只影响 HotkeyService.hotkeyMode 的展示，不影响业务可用性。
Future<void> _setupPortalHotkey() async {
  final service = PortalHotkeyService();
  _portalHotkeyService = service;
  try {
    final result = await service.register();

    if (result == PortalRegistrationResult.registered) {
      HotkeyService.instance.hotkeyMode = service.mode;
      DiagnosticLogger.instance.info(
          'main', 'Portal 全局快捷键已启用 (${HotkeyConstants.portalDefaultTrigger})');
    } else {
      // 降级（不支持 / 失败 / 用户取消）：保持系统快捷键模式，记录原因 (AC4)
      HotkeyService.instance.hotkeyMode = HotkeyMode.system;
      DiagnosticLogger.instance.info(
        'main',
        'Portal 不可用，使用系统快捷键回退 (${result.name})',
      );
      // 已降级则无需保活连接，释放
      await service.dispose();
      _portalHotkeyService = null;
    }
  } catch (e) {
    // 探测/注册意外异常也不能影响启动
    HotkeyService.instance.hotkeyMode = HotkeyMode.system;
    DiagnosticLogger.instance.warn('main', 'Portal 快捷键装配异常，回退到系统快捷键: ${e.runtimeType}');
    // 立即释放半开的连接，避免运行期泄漏（与正常降级路径行为一致）
    await service.dispose();
    _portalHotkeyService = null;
  }

  // 无论成功/降级/异常，都刷新托盘菜单展示最终快捷键模式
  // (AC4；rebuildMenu 自带初始化守卫)。放在 try 外，避免其抛错把
  // 已确定的 hotkeyMode=portal 覆写回 system。
  try {
    await TrayService.instance.rebuildMenu();
  } catch (e) {
    DiagnosticLogger.instance.warn('main', '刷新托盘菜单失败（不影响快捷键功能）: ${e.runtimeType}');
  }
}

final _sinceStart = Stopwatch();

/// 每个启动阶段开始前写一行诊断日志，启动停住时最后一行就是停住的地方。
/// 只写阶段名、进程号和耗时，不写设置内容
void _logStage(String stage) {
  if (!_logsStartup) return;
  DiagnosticLogger.instance.info('startup',
      '进程 $pid：$stage (Dart 启动后 ${_sinceStart.elapsedMilliseconds} ms)');
}

/// 只有主实例写启动阶段；由 my_application.cc 在启动引擎之前判断
bool _logsStartup = Platform.environment['NEXTALK_NO_STARTUP_LOG'] == null;

/// 已经显示界面，之后的错误不再中断程序
bool _appShown = false;

/// 执行启动步骤。显示界面之前出错时提示并退出：留下的进程没有窗口，
/// 却占着 socket，快捷键会一直没有反应
@visibleForTesting
Future<void> guardStartup(
  Future<void> Function() body, {
  Future<void> Function()? notify,
  Future<void> Function()? release,
  void Function(int code) quit = exit,
  Duration limit = const Duration(seconds: 3),
}) async {
  try {
    await body();
  } catch (e, stack) {
    if (_appShown) rethrow;
    DiagnosticLogger.instance.exception('Startup', e, stack);
    stderr.writeln('Nextalk 启动失败，请查看诊断日志。');
    for (final step in [
      // 先让出 socket，用户可以马上再启动
      release ??
          () async {
            if (SingleInstance.instance.isRunning) {
              await SingleInstance.instance.dispose();
            }
          },
      notify ??
          () => _notifyDesktop('启动失败，请运行 nextalk doctor 查看原因',
              'Nextalk failed to start. Run nextalk doctor for details'),
    ]) {
      try {
        await step().timeout(limit);
      } catch (_) {/* 退出更重要 */}
    }
    quit(1);
  }
}

Future<void> main(List<String> args) async {
  _sinceStart.start();
  _logStage('Dart 入口');
  // SCP-002: 处理命令行参数 (--toggle, --show, --hide)
  final shouldContinue = await _handleCommandLineArgs(args);
  if (!shouldContinue) {
    exit(0);
  }

  // Story 3-7: 使用 runZonedGuarded 捕获未处理异常 (AC17)
  runZonedGuarded(() => guardStartup(() async {
    WidgetsFlutterBinding.ensureInitialized();

    _logStage('单实例检测');
    // SCP-002: 单实例检测
    final isMainInstance =
        await SingleInstance.instance.tryBecomeMainInstance();
    if (!isMainInstance) {
      // 又点了一次图标：没有托盘的桌面只能这样打开设置
      if (args.isEmpty) {
        await SingleInstance.instance.sendCommandToRunningInstance('settings');
      }
      // ignore: avoid_print
      print('[main] 已有实例运行，退出');
      exit(0);
    }
    // 启动时还有别的实例，刚刚退出，由这个进程接替
    _logsStartup = true;

    // Story 3-7: 初始化诊断日志系统
    await DiagnosticLogger.instance.initialize();
    DiagnosticLogger.instance.info('main', '应用启动 (SCP-002 极简架构)');

    // 预加载圆点着色器，不等待；加载完成前或失败时显示平面圆点
    unawaited(VoiceOrb.preload());

    // Story 3-7: 设置 Flutter 错误处理
    FlutterError.onError = (FlutterErrorDetails details) {
      DiagnosticLogger.instance.exception(
        'FlutterError',
        details.exception,
        details.stack,
      );
      FlutterError.presentError(details);
    };

    await SettingsService.instance.loadPreferences();

    _logStage('窗口');
    // 1. 初始化窗口管理服务 (配置透明、无边框等，但不显示)
    await WindowService.instance.initialize(showOnStartup: false);

    _logStage('设置');
    // 2. 初始化设置服务 (必须在托盘服务之前)
    final modelManager = ModelManager();
    // 先恢复上次替换到一半的模型，再判断装了哪些；删除在后台进行
    unawaited(modelManager.cleanUpInterruptedInstalls());
    await SettingsService.instance
        .initialize(isInstalled: modelManager.isEngineReady);
    DiagnosticLogger.instance.info('main', '设置服务初始化完成');

    // Story 3-8: 初始化语言服务 (必须在托盘服务之前)
    await LanguageService.instance.initialize();
    DiagnosticLogger.instance.info('main', '语言服务初始化完成');

    // settings.yaml 写错时整份配置都不生效，程序在托盘里看不出来，主动提醒
    final configError = SettingsService.instance.configParseError.value;
    if (configError != null) {
      DiagnosticLogger.instance.warn(
          'main',
          configError.line == null
              ? '配置文件无法读取'
              : '配置文件格式有误，第 ${configError.line} 行附近');
      unawaited(_notifyDesktop(configError.describe(isZh: true),
          configError.describe(isZh: false)));
    }

    // 3. 初始化托盘服务 (必须在 WindowService 和 SettingsService 之后)
    // 如果设置了 NEXTALK_NO_TRAY=1 环境变量，跳过托盘初始化 (解决某些环境下的段错误)
    _logStage('托盘');
    final noTray = Platform.environment['NEXTALK_NO_TRAY'] == '1';
    if (noTray) {
      DiagnosticLogger.instance.warn('main', '⚠️ NEXTALK_NO_TRAY=1，跳过托盘初始化');
    } else {
      await TrayService.instance.initialize();
    }

    _logStage('快捷键和模型检查');
    // 4. 初始化全局快捷键服务 (SCP-002: 简化版，不再同步配置到 Fcitx5)
    await HotkeyService.instance.initialize();

    // 5. 检查/下载模型
    if (!modelManager.hasAnyEngineReady) {
      // TODO: 显示下载进度 UI (Post-MVP)
      // ignore: avoid_print
      print('[main] 模型未就绪，请先运行模型下载');
      DiagnosticLogger.instance.warn('main', '模型未就绪');
      // 暂时跳过，允许应用启动
    }

    // 6. 创建服务实例 (即使模型未就绪也创建，便于后续初始化)
    _audioCapture = AudioCapture(
        configuredDevice: () => SettingsService.instance.audioInputDevice,
        onDeviceFallback: (device) {
          DiagnosticLogger.instance.warn('main', '⚠️ 配置的设备不存在，已回退到默认设备');
          unawaited(_notifyDesktop('没有找到录音设备“$device”，已使用默认设备',
              'Audio device "$device" not found, using the default device'));
        });

    // 6.1 Story 3-9: 预热音频设备，使用配置的设备名称 (AC2, AC3)
    _logStage('音频设备');
    final configuredDevice = SettingsService.instance.audioInputDevice;
    final warmupError =
        await _audioCapture!.warmup(deviceName: configuredDevice);
    String? audioErrorDetail;
    if (warmupError == AudioCaptureError.none) {
      DiagnosticLogger.instance.info('main', '✅ 音频设备预热完成');
    } else {
      DiagnosticLogger.instance.warn('main', '⚠️ 音频设备预热失败: $warmupError');
      audioErrorDetail = _audioCapture!.lastErrorDetail;
      if (audioErrorDetail != null) {
        DiagnosticLogger.instance.warn(
            'main', '💡 可能原因: 1) PulseAudio/PipeWire 未运行 2) 设备被占用 3) 权限不足');
      }
    }

    // Story 2-7: 使用 EngineInitializer 初始化引擎 (带回退逻辑)
    _logStage('创建识别引擎');
    final configuredEngineType = SettingsService.instance.engineType;

    try {
      final initResult = await createStartupEngine(modelManager);

      _asrEngine = initResult.engine;
      // Story 2-7: 更新实际引擎类型 (单一来源: SettingsService)
      SettingsService.instance.setActualEngineType(initResult.actualEngineType);

      if (initResult.fallbackOccurred) {
        DiagnosticLogger.instance.warn(
          'main',
          '引擎回退: $configuredEngineType → ${initResult.actualEngineType}, '
              '已使用备用引擎',
        );
        // 重建托盘菜单以显示实际引擎标记
        await TrayService.instance.rebuildMenu();
      } else {
        DiagnosticLogger.instance
            .info('main', '创建 ASR 引擎: $configuredEngineType');
      }
    } on EngineNotAvailableException catch (e) {
      // 所有引擎都不可用，创建一个空壳引擎 (实际使用配置的类型)
      DiagnosticLogger.instance
          .warn('main', '无法使用引擎，尝试的引擎: ${e.triedEngines}');
      _asrEngine = ASREngineFactory.create(
          _toASREngineType(configuredEngineType),
          enableDebugLog: false);
      SettingsService.instance.setActualEngineType(configuredEngineType);
      // 注意：此时应用会在后续尝试使用引擎时显示下载引导
    }

    // 7. 创建音频推理流水线
    // PTT 模式：VAD 检测停顿但不停止录音，文本跨停顿累积
    _pipeline = AudioInferencePipeline(
      audioCapture: _audioCapture!,
      asrEngine: _asrEngine!,
      modelManager: modelManager,
      enableDebugLog: false,
      vadConfig: const VadConfig(
        autoStopOnEndpoint: false, // 不自动停止，等待用户松开按钮
        autoReset: false, // 不重置，跨停顿累积文本
      ),
    );

    // 7.1 预初始化 ASR 引擎 (触发 onnxruntime JIT 编译，避免第一次录音延迟)
    _logStage('加载识别模型');
    await _preInitializeEngine(modelManager);
    wireModelSetup(modelManager, _stateController.stream,
        () => _preInitializeEngine(modelManager));

    // 8. 创建 FcitxClient (延迟连接)
    _fcitxClient = FcitxClient();
    // 上次安装停掉 fcitx5 后没能拉起时，在此补救。
    unawaited(FcitxLauncher.instance.recover());

    _logStage('控制器');
    // 9. 初始化快捷键控制器 (核心集成点)
    await HotkeyController.instance.initialize(
      pipeline: _pipeline!,
      fcitxClient: _fcitxClient!,
      stateController: _stateController,
      polisher: _createPolishService(modelManager),
    );
    TrayService.instance.lastOriginalProvider =
        () => HotkeyController.instance.lastOriginalText;
    HotkeyController.instance.onPolishFallback =
        (outcome) => _onPolishFallback(outcome, modelManager);
    // SIGTERM/SIGINT：先结束 llama-server 子进程、归还 Esc (最多 3 秒) 再退出
    watchExitSignals(cleanup: cleanUpOnSignal);

    // 9.1 设置单实例命令回调 (SCP-002: 系统快捷键 + --toggle 参数支持)
    SingleInstance.instance.onCommand = (command) {
      DiagnosticLogger.instance.info('main', '收到控制命令');
      if (command == 'toggle') {
        // 触发与快捷键相同的动作
        HotkeyController.instance.toggle();
      } else if (command == 'toggle-polish') {
        HotkeyController.instance.toggle(mode: SubmitMode.polish);
      } else if (command == 'toggle-translate') {
        HotkeyController.instance.toggle(mode: SubmitMode.translate);
      } else if (command == 'show') {
        HotkeyController.instance.show();
      } else if (command == 'hide') {
        HotkeyController.instance.hide();
      } else if (command == 'cancel') {
        // 来自 Fcitx5 插件捕获的 Esc，或 nextalk --cancel
        HotkeyController.instance.cancel();
      } else if (command == 'settings') {
        TrayService.instance.onShowSettings?.call();
      }
    };

    // 9.1.1 Esc 取消：清理上次异常退出残留的录音标记，接收 GNOME 扩展转发的 Esc
    CancelKeyService.instance.cleanupStale();
    CancelKeyService.instance.onCancelRequested = () {
      HotkeyController.instance.cancel();
    };

    // 9.2 Story 3-10: 后台非阻塞装配 Portal 全局快捷键 (AC1/AC4)
    // 放在 HotkeyController.initialize 之后发起，但不 await——portal backend
    // 可能挂起，绝不能拖慢启动主路径 (延迟优化不倒退)。失败静默降级。
    unawaited(_setupPortalHotkey());

    // 10. 设置托盘回调 (AC12: 释放所有资源, AC16: 重连 Fcitx5)
    TrayService.instance.onBeforeExit = () async {
      DiagnosticLogger.instance.info('main', '开始清理资源...');
      ModelManager.stopExtracting();
      // 下面要等别的服务，期间提交结束也不能再开始录音
      HotkeyController.instance.dropPendingStart();

      // 停止单实例服务
      await SingleInstance.instance.dispose();

      // Story 3-10: 关闭 Portal session 与 D-Bus 连接 (AC7)
      await _portalHotkeyService?.dispose();
      _portalHotkeyService = null;

      // 释放控制器
      await HotkeyController.instance.dispose();

      // 结束 llama-server 子进程 (限时，避免拖慢退出)
      try {
        await _llamaServer?.stop().timeout(const Duration(seconds: 3));
      } catch (e) {
        DiagnosticLogger.instance.warn('main', '停止 llama-server 失败: ${e.runtimeType}');
      }

      // 释放 Esc 取消键 (删除录音标记、归还 GNOME 扩展的 Esc 抢占)
      await CancelKeyService.instance.dispose();

      // 释放快捷键服务
      await HotkeyService.instance.dispose();

      // 释放流水线 (包含 AudioCapture + ASREngine)
      await _pipeline?.dispose();

      // 释放 FcitxClient
      await _fcitxClient?.dispose();

      // 关闭状态控制器
      await _stateController.close();

      DiagnosticLogger.instance.info('main', '资源清理完成');
    };

    // Story 3-7: 设置重连 Fcitx5 回调 (AC16)
    TrayService.instance.onReconnectFcitx = () async {
      if (_fcitxClient != null) {
        await _fcitxClient!.reconnect();
        DiagnosticLogger.instance.info('main', 'Fcitx5 重连成功');
      }
    };

    // 设置 TrayService 的 ModelManager 引用 (用于切换引擎时检查模型状态)

    // 11. 设置模型切换回调 (热切换模型版本)
    SettingsService.instance.onModelSwitch = (newType) async {
      if (_pipeline != null) {
        DiagnosticLogger.instance.info('main', '切换模型类型: $newType');
        await _pipeline!.switchModelType(newType);
        // 防御性调用：switchModelType 运行期不换模型 (需重启生效)，
        // 引擎已初始化时此处守卫直通、无副作用；仅当启动预热曾因
        // 模型缺失失败时，借本次切换补上初始化+预热
        await _preInitializeEngine(modelManager);
        DiagnosticLogger.instance.info('main', '模型切换完成');
      }
    };

    // Story 2-7: 设置引擎切换回调 (AC5: 销毁旧 Pipeline → 创建新 Pipeline)
    SettingsService.instance.onEngineSwitch = (newEngineType) async {
      if (_pipeline != null) {
        DiagnosticLogger.instance.info('main', '切换 ASR 引擎: $newEngineType');

        if (HotkeyController.instance.state != HotkeyState.idle ||
            _pipeline!.state == PipelineState.stopping) {
          throw StateError('引擎忙碌');
        }
        // 创建新引擎实例
        final newEngine = ASREngineFactory.create(
            _toASREngineType(newEngineType),
            enableDebugLog: false);

        await replaceEngine(_pipeline!, newEngine,
            load: (engine) => _loadEngine(engine, modelManager),
            waitUntilIdle: HotkeyController.instance.whenIdle);

        // 更新全局引擎引用
        _asrEngine = newEngine;

        // 更新实际引擎类型 (单一来源: SettingsService)
        SettingsService.instance.setActualEngineType(newEngineType);

        // 重建托盘菜单以更新选中状态
        await TrayService.instance.rebuildMenu();

        // 切换成功，恢复托盘状态为正常
        await TrayService.instance.updateStatus(TrayStatus.normal);

        if (newEngineType == EngineType.zipformer) {
          unawaited(setUpPunctuatorIfZipformer(modelManager));
        } else {
          PunctuationService.release();
        }

        DiagnosticLogger.instance.info('main', 'ASR 引擎切换完成: $newEngineType');
      }
    };

    _logStage('界面');
    unawaited(WidgetsBinding.instance.waitUntilFirstFrameRasterized
        .then((_) => _logStage('第一帧已画完')));
    // 12. 启动应用
    // Story 3-7: 传递 modelManager 以便 NextalkApp 根据模型状态路由 UI
    // Story 3-9 AC16: 传递音频设备错误以便显示错误对话框
    runApp(NextalkApp(
      stateController: _stateController,
      modelManager: modelManager,
      audioDeviceError:
          warmupError != AudioCaptureError.none ? warmupError : null,
      audioDeviceName: configuredDevice,
      audioErrorDetail: audioErrorDetail,
    ));
    _appShown = true;

    DiagnosticLogger.instance.info('main', '应用初始化完成');

    // 13. 冷启动补执行用户的原始意图 (--toggle / --show)
    //
    // 位置刻意放在最后: 必须等 _preInitializeEngine 的预热与 HotkeyController
    // 初始化都完成, 否则录音会赶在引擎就绪前开始, 首句必然丢字 (这正是
    // 03bf162 / 38e9e9c 两次修复过的老问题, 不能在这里重新引入)。
    _runPendingStartupCommand();
    unawaited(UpdateService.instance.start());
  }), (error, stackTrace) {
    // Story 3-7: 捕获未处理异常 (AC17, AC18)
    DiagnosticLogger.instance.exception('Unhandled', error, stackTrace);

    stderr.writeln('Nextalk 发生未处理异常，请查看诊断日志。');

    // 注意: 这里无法显示错误对话框，因为可能在 runApp 之前崩溃
    // 真正的致命错误对话框需要在 MaterialApp 的 builder 中处理
  }, zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) {
    // 旧组件的调试输出只在显式调试时显示，命令行帮助和 doctor 不经过此处。
    if (DiagnosticLogger.enabled(DiagnosticLogger.levelDebug)) {
      parent.print(zone, DiagnosticLogger.sanitize(line));
    }
  }));
}
