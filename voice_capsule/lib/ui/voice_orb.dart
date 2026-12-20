import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../constants/capsule_colors.dart';
import '../services/polish/polish_service.dart';
import '../services/voice_level.dart';
import '../state/capsule_state.dart';
import '../utils/diagnostic_logger.dart';
import 'breathing_dot.dart';

/// 圆点阶段，决定颜色和光波
enum OrbPhase {
  /// 麦克风准备中：灰色、较小，弧线向内聚拢，不随声音变化
  preparing(Color.from(alpha: 1, red: .46, green: .50, blue: .55),
      Color.from(alpha: 1, red: .74, green: .78, blue: .83)),

  /// 录音中：红色，光波向外扩散，跟随音量
  recording(Color.from(alpha: 1, red: 1, green: .22, blue: .30),
      Color.from(alpha: 1, red: 1, green: .62, blue: .40)),

  /// 录音已停止，正在收尾识别：暗红、略小，没有光波，不随声音变化，只平缓呼吸
  processing(Color.from(alpha: 1, red: .56, green: .07, blue: .13),
      Color.from(alpha: 1, red: .74, green: .30, blue: .26)),

  /// 润色中：蓝紫
  polishing(Color.from(alpha: 1, red: .36, green: .36, blue: 1),
      Color.from(alpha: 1, red: .72, green: .62, blue: 1)),

  /// 翻译中：青色
  translating(Color.from(alpha: 1, red: 0, green: .62, blue: .72),
      Color.from(alpha: 1, red: .45, green: 1, blue: .80)),

  // 以下三种原型里没有，主色沿用现有状态色，亮色是主色与白色各半
  success(CapsuleColors.success, Color(0xFF97E6B8)),
  warning(CapsuleColors.warning, Color(0xFFFFD281)),
  disabled(CapsuleColors.disabled, Color(0xFFB1B7B9));

  const OrbPhase(this.base, this.light);

  /// 主色
  final Color base;

  /// 高光一侧的亮色
  final Color light;

  /// 卡片会停在屏幕上等用户，过渡完就静止，不再逐帧绘制
  bool get resting => this == success || this == warning || this == disabled;
}

/// 胶囊状态对应的圆点阶段，空闲时没有圆点
OrbPhase? orbPhaseFor(CapsuleStateData data) {
  return switch (data.state) {
    CapsuleState.idle => null,
    CapsuleState.warmingUp => OrbPhase.preparing,
    CapsuleState.listening => OrbPhase.recording,
    CapsuleState.processing => OrbPhase.processing,
    CapsuleState.polishing => data.polishStage == PolishStage.translating
        ? OrbPhase.translating
        : OrbPhase.polishing,
    CapsuleState.copiedToClipboard => OrbPhase.success,
    CapsuleState.error => data.errorType == CapsuleErrorType.audioNoDevice
        ? OrbPhase.disabled
        : OrbPhase.warning,
    // 初始化过程用警告色
    CapsuleState.initializing ||
    CapsuleState.downloading ||
    CapsuleState.extracting =>
      OrbPhase.warning,
  };
}

/// 液态金属圆点
///
/// [size] 是含光波的画布边长，圆点本体约占 0.4。改变 [phase] 和 [size] 不会重启动画。
/// 着色器没有加载好时显示平面圆点，加载完成后自动换过来。
class VoiceOrb extends StatefulWidget {
  const VoiceOrb({super.key, required this.phase, required this.size});

  final OrbPhase phase;
  final double size;

  static const String _defaultAsset = 'shaders/voice_orb.frag';
  static String _asset = _defaultAsset;
  static Future<void>? _loading;
  static final ValueNotifier<ui.FragmentProgram?> _program =
      ValueNotifier<ui.FragmentProgram?>(null);

  /// 加载着色器，启动时调用一次即可；失败只记日志，不抛异常
  static Future<void> preload() => _loading ??= _load();

  static Future<void> _load() async {
    try {
      final program = await ui.FragmentProgram.fromAsset(_asset);
      // 当前渲染后端不支持时在这里失败，而不是等到显示时
      program.fragmentShader().dispose();
      _program.value = program;
    } catch (e) {
      final logger = DiagnosticLogger.instance;
      if (logger.isInitialized) {
        logger.warn('VoiceOrb', '着色器加载失败，使用平面圆点: ${e.runtimeType}');
      }
    }
  }

  /// 回到未加载状态，[asset] 可指向不存在的文件来模拟加载失败
  @visibleForTesting
  static void debugReset({String asset = _defaultAsset}) {
    _asset = asset;
    _loading = null;
    _program.value = null;
  }

  @override
  State<VoiceOrb> createState() => _VoiceOrbState();
}

class _VoiceOrbState extends State<VoiceOrb>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_onTick);
  Duration _lastTick = Duration.zero;
  bool _reduced = false;
  ui.FragmentShader? _shader;
  OrbMotion? _motion;

  @override
  void initState() {
    super.initState();
    VoiceOrb._program.addListener(_onProgramLoaded);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (_motion == null) {
      _createMotion();
    } else {
      _motion!.reduced = _reduced;
    }
    _syncTicker();
  }

  @override
  void didUpdateWidget(VoiceOrb oldWidget) {
    super.didUpdateWidget(oldWidget);
    _motion?.phase = widget.phase;
    _syncTicker();
  }

  void _onProgramLoaded() {
    if (_motion != null) return;
    setState(_createMotion);
    _syncTicker();
  }

  void _createMotion() {
    final program = VoiceOrb._program.value;
    if (program == null) return;
    _shader = program.fragmentShader();
    _motion = OrbMotion(widget.phase, reduced: _reduced);
  }

  void _syncTicker() {
    final motion = _motion;
    final run = motion != null && !motion.settled;
    if (run == _ticker.isActive) return;
    if (run) {
      _lastTick = Duration.zero;
      _ticker.start();
    } else {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    final dt = (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;
    _motion!.step(dt, VoiceLevel.instance.value.value);
    _syncTicker();
  }

  @override
  void dispose() {
    VoiceOrb._program.removeListener(_onProgramLoaded);
    _ticker.dispose();
    _motion?.dispose();
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final motion = _motion;
    return SizedBox.square(
      dimension: widget.size,
      // 两种圆点都逐帧重绘，隔开后不牵连旁边的内容
      child: RepaintBoundary(
        child: motion == null
            ? Center(child: _buildFlatDot())
            : CustomPaint(
                painter: VoiceOrbPainter(
                  shader: _shader!,
                  motion: motion,
                  pixelRatio: MediaQuery.maybeDevicePixelRatioOf(context) ?? 1,
                ),
              ),
      ),
    );
  }

  Widget _buildFlatDot() {
    final target = switch (widget.phase) {
      OrbPhase.preparing => CapsuleColors.disabled,
      OrbPhase.recording => CapsuleColors.accentRed,
      // 没有高光，用 3D 圆点的暗红在深色卡片上几乎看不见
      OrbPhase.processing => const Color(0xFFFFA3AB),
      _ => widget.phase.base,
    };
    const duration = Duration(milliseconds: 250);
    const curve = Curves.easeOut;
    final targetScale = OrbMotion.scaleFor(widget.phase);
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: target),
      duration: duration,
      curve: curve,
      builder: (context, color, _) => TweenAnimationBuilder<double>(
        tween: Tween(end: targetScale),
        duration: duration,
        curve: curve,
        builder: (context, scale, _) => BreathingDot(
          color: color ?? target,
          size: widget.size * 0.4 * (_reduced ? targetScale : scale),
          animate: !_reduced && !widget.phase.resting,
        ),
      ),
    );
  }
}

/// 圆点动画的当前数值，每帧由 [step] 推进；参数取自原型的 frame()
class OrbMotion extends ChangeNotifier {
  OrbMotion(this._phase, {bool reduced = false}) : _reduced = reduced {
    _setTargetColors();
    colors.setAll(0, _targetColors);
    _ready = _readyTarget;
    _wave = _waveTarget;
    _processing = _processingTarget;
    _flow = _flowTarget;
    if (_phase == OrbPhase.recording && !reduced) _burstAge = 0;
  }

  static const double _preparingScale = 0.74;
  static const double _processingScale = 0.85;
  static const double _burstSeconds = 0.6;

  /// 各阶段圆点相对录音时的大小，不含弹跳和呼吸
  static double scaleFor(OrbPhase phase) => switch (phase) {
        OrbPhase.preparing => _preparingScale,
        OrbPhase.processing => _processingScale,
        _ => 1,
      };

  /// 单步上限，卡顿或从暂停恢复时动画不跳跃
  static const double _maxStep = 0.05;

  OrbPhase _phase;
  bool _reduced;
  double _burstAge = _burstSeconds;
  late double _ready;
  late double _wave;

  /// 进入处理中的程度：缩小并开始呼吸
  late double _processing;

  /// 动画时间的流速，停留的阶段减到 0
  late double _flow;

  /// 动画时间 (秒)
  double time = 0;

  /// 平滑后的音量
  double level = 0;

  /// 主色和亮色，各三个分量
  final Float64List colors = Float64List(6);
  final Float64List _targetColors = Float64List(6);

  double get _readyTarget => _phase == OrbPhase.preparing ? 0 : 1;
  double get _waveTarget => switch (_phase) {
        OrbPhase.recording => 1,
        // 向外的光波表示可以说话，处理中不能有；停留的阶段也不能留下静止的光圈
        OrbPhase.processing ||
        OrbPhase.success ||
        OrbPhase.warning ||
        OrbPhase.disabled =>
          0,
        _ => 0.45,
      };
  double get _processingTarget => _phase == OrbPhase.processing ? 1 : 0;
  double get _flowTarget => _phase.resting ? 0 : 1;

  /// 就绪光波进度 0-1，1 表示没有光波
  double get burst => _burstAge / _burstSeconds;

  /// 圆点缩放：准备中较小，就绪时弹大一下，处理中略小并以 2 秒为周期呼吸
  double get scale =>
      _preparingScale +
      (1 - _preparingScale) * _ready -
      (1 - _processingScale) * _processing +
      (_reduced ? 0 : 0.035 * _processing * math.sin(time * math.pi)) +
      0.16 * math.exp(-_burstAge * 7) * math.sin(math.min(_burstAge * 9, math.pi));

  /// 向外光波强度
  double get waves => _reduced ? 0 : _wave * _ready;

  /// 向内弧线强度
  double get arcs => _reduced ? 0 : 1 - _ready;

  /// 画面不会再变化，可以停止逐帧绘制；减少动画或停留的阶段才会出现
  bool get settled =>
      listEquals(colors, _targetColors) &&
      (_reduced ||
          _phase.resting &&
              _flow == 0 &&
              _processing == 0 &&
              _wave == 0 &&
              _ready == 1 &&
              level == 0);

  set phase(OrbPhase value) {
    if (value == _phase) return;
    _phase = value;
    _setTargetColors();
    if (_reduced) {
      _stopMotion();
    } else if (value == OrbPhase.recording) {
      _burstAge = 0;
    } else if (value == OrbPhase.preparing || value.resting) {
      // 就绪光波表示可以说话，准备、完成和出错时不能留着；处理中由 step 快速放完
      _burstAge = _burstSeconds;
    }
    notifyListeners();
  }

  /// 减少动画：只保留颜色淡入淡出，大小直接换
  set reduced(bool value) {
    if (value == _reduced) return;
    _reduced = value;
    if (value) _stopMotion();
    notifyListeners();
  }

  void _stopMotion() {
    _burstAge = _burstSeconds;
    _ready = _readyTarget;
    _wave = _waveTarget;
    _processing = _processingTarget;
    _flow = _flowTarget;
    level = 0;
  }

  void _setTargetColors() {
    final a = _phase.base, b = _phase.light;
    _targetColors
      ..[0] = a.r
      ..[1] = a.g
      ..[2] = a.b
      ..[3] = b.r
      ..[4] = b.g
      ..[5] = b.b;
  }

  /// 推进 [seconds] 秒，[voice] 是当前麦克风音量
  void step(double seconds, double voice) {
    final dt = math.min(_maxStep, seconds);
    final k = math.min(1.0, dt * 7);
    for (var i = 0; i < colors.length; i++) {
      colors[i] = _approach(colors[i], _targetColors[i], k);
    }
    if (!_reduced) {
      _flow = _approach(_flow, _flowTarget, k);
      time += dt * _flow;
      _burstAge = math.min(_burstSeconds,
          _burstAge + dt * (_phase == OrbPhase.processing ? 4 : 1));
      _wave = _approach(_wave, _waveTarget, k);
      _processing = _approach(_processing, _processingTarget, k);
      _ready = _approach(_ready, _readyTarget, math.min(1.0, dt * 14));
      final target = _levelTarget(voice);
      level = _approach(
          level, target, math.min(1.0, dt * (target > level ? 16 : 6)));
    }
    notifyListeners();
  }

  /// 按比例 [k] 靠近目标，足够近时直接到达，否则永远不会停止绘制
  static double _approach(double value, double target, double k) {
    final diff = target - value;
    return diff.abs() < 0.002 ? target : value + diff * k;
  }

  double _levelTarget(double voice) {
    if (_phase == OrbPhase.preparing ||
        _phase == OrbPhase.processing ||
        _phase.resting) {
      return 0;
    }
    // 安静时也有轻微起伏
    final idle = 0.08 + 0.05 * math.sin(time * 2);
    return _phase == OrbPhase.recording ? math.max(idle, voice) : idle;
  }
}

/// 把 [motion] 的数值交给着色器，动画帧只触发重绘
class VoiceOrbPainter extends CustomPainter {
  VoiceOrbPainter({
    required this.shader,
    required this.motion,
    required this.pixelRatio,
  }) : super(repaint: motion);

  final ui.FragmentShader shader;
  final OrbMotion motion;
  final double pixelRatio;
  late final Paint _paint = Paint()..shader = shader;

  /// 小尺寸提亮程度：80 以下为 1，120 以上为 0，中间平滑过渡
  static double boostFor(double size) {
    final t = ((120 - size) / 40).clamp(0.0, 1.0);
    return t * t * (3 - 2 * t);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    // 顺序与 voice_orb.frag 中的 uniform 声明一致
    shader
      ..setFloat(0, size.width)
      ..setFloat(1, 1 / pixelRatio)
      ..setFloat(2, motion.time)
      ..setFloat(3, motion.level)
      ..setFloat(4, motion.scale)
      ..setFloat(5, motion.waves)
      ..setFloat(6, motion.arcs)
      ..setFloat(7, motion.burst)
      ..setFloat(8, boostFor(size.width));
    for (var i = 0; i < 6; i++) {
      shader.setFloat(9 + i, motion.colors[i]);
    }
    canvas.drawRect(Offset.zero & size, _paint);
  }

  @override
  bool shouldRepaint(VoiceOrbPainter oldDelegate) =>
      oldDelegate.shader != shader ||
      oldDelegate.motion != motion ||
      oldDelegate.pixelRatio != pixelRatio;
}
