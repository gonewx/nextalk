import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'package:ffi/ffi.dart';
import '../ffi/libpulse_simple_ffi.dart';

/// 音频采集配置
class PulseAudioConfig {
  static const int sampleRate = 16000;
  static const int channels = 1;
  static const int framesPerBuffer = 1600; // 100ms @ 16kHz

  /// 录音流 fragsize (字节)：与单次 read() 的量同源 (100ms Float32)，
  /// 保证服务端投递粒度与采集循环节拍对齐
  static final int fragsizeBytes = framesPerBuffer * sizeOf<Float>();
}

/// 在后台 isolate 中打开录音流
///
/// 服务端没有反应时 pa_simple_new 的每一步要等 30 秒才失败。它用到的内存都在这里
/// 分配和释放，主 isolate 不等它也不会留下悬空指针。
({int stream, String? error}) _blockingOpen(String? deviceName) {
  final bindings = LibPulseSimpleBindings();
  return using((arena) {
    final error = arena<Int32>();
    final sampleSpec = arena<PaSampleSpec>();
    sampleSpec.ref.format = PA_SAMPLE_FLOAT32NE;
    sampleSpec.ref.rate = PulseAudioConfig.sampleRate;
    sampleSpec.ref.channels = PulseAudioConfig.channels;

    // 配置缓冲属性: 显式设置 fragsize 降低单次投递延迟 (100ms)，
    // 否则服务端默认碎片可达秒级，pa_simple_read 会成批迟到
    final bufferAttr = arena<PaBufferAttr>();
    bufferAttr.ref.maxlength = 0xFFFFFFFF; // -1: 服务端默认
    bufferAttr.ref.tlength = 0xFFFFFFFF; // 以下三项为 playback 字段，录音流忽略
    bufferAttr.ref.prebuf = 0xFFFFFFFF;
    bufferAttr.ref.minreq = 0xFFFFFFFF;
    bufferAttr.ref.fragsize = PulseAudioConfig.fragsizeBytes; // 6400

    final stream = bindings.simpleNew(
      nullptr, // 默认服务器
      'Nextalk'.toNativeUtf8(allocator: arena),
      PA_STREAM_RECORD,
      deviceName != null && deviceName != 'default'
          ? deviceName.toNativeUtf8(allocator: arena)
          : nullptr,
      'Voice Input'.toNativeUtf8(allocator: arena),
      sampleSpec,
      nullptr, // 默认 channel map
      bufferAttr, // 缓冲属性 (fragsize=100ms)
      error,
    );
    if (stream != nullptr) return (stream: stream.address, error: null);
    final message = bindings.strerror(error.value).toDartString();
    return (
      stream: 0,
      error: 'pa_simple_new 失败: $message (code=${error.value})'
    );
  });
}

/// 在后台 isolate 中执行阻塞的 pa_simple_read
///
/// pa_simple_read 会阻塞到请求字节数凑齐 (~fragsize 周期)，放在主 isolate
/// 会饿死事件循环（部分识别结果无法渲染、动画冻结）。跨 isolate 只传地址
/// 与长度 (int)，在目标 isolate 内重建绑定；音频写入进程共享内存，
/// await 返回后主 isolate 直接可见。
///
/// 返回 0 表示成功，非 0 为 pa 错误码（-1 表示失败但未取到错误码）。
int _blockingRead((int streamAddr, int bufferAddr, int bytes) args) {
  final bindings = LibPulseSimpleBindings();
  final errPtr = calloc<Int32>();
  try {
    final result = bindings.simpleRead(
      Pointer<PaSimple>.fromAddress(args.$1),
      Pointer<Void>.fromAddress(args.$2),
      args.$3,
      errPtr,
    );
    if (result < 0) {
      return errPtr.value != 0 ? errPtr.value : -1;
    }
    return 0;
  } finally {
    calloc.free(errPtr);
  }
}

// 查询可能与服务端通信，放到后台，且与 read 共用在飞操作保护。
int _blockingLatency(int streamAddr) {
  final bindings = LibPulseSimpleBindings();
  final error = calloc<Int32>();
  try {
    final usec = bindings.simpleGetLatency(
        Pointer<PaSimple>.fromAddress(streamAddr), error);
    return error.value == 0 && usec >= 0 ? usec : -1;
  } finally {
    calloc.free(error);
  }
}

/// 打开、读取和查询延迟都会阻塞到服务端有反应，在后台 isolate 里执行；测试可以替换
class PulseNative {
  const PulseNative();

  Future<({int stream, String? error})> open(String? deviceName) =>
      Isolate.run(() => _blockingOpen(deviceName));

  Future<int> read(int stream, int buffer, int bytes) {
    final args = (stream, buffer, bytes);
    return Isolate.run(() => _blockingRead(args));
  }

  Future<int> latency(int stream) =>
      Isolate.run(() => _blockingLatency(stream));

  /// 只停掉客户端自己的线程并断开，不等服务端，可以在主 isolate 调用。
  /// 绝不能和同一个流上的其他调用同时进行
  void free(int stream) =>
      LibPulseSimpleBindings().simpleFree(Pointer<PaSimple>.fromAddress(stream));
}

/// 一次只进行一个原生调用；释放排在它后面，它一直不返回就一直不释放
class NativeCallQueue {
  Future<void>? _pending;

  bool get isBusy => _pending != null;

  Future<void> idle() async {
    while (_pending != null) {
      await _pending;
    }
  }

  /// 必须空闲才能调用。处理结果也放在 [call] 里，排在后面的人看到的才是处理完的状态
  Future<T> run<T>(Future<T> Function() call) async {
    assert(!isBusy);
    final done = Completer<void>();
    _pending = done.future;
    try {
      return await call();
    } finally {
      _pending = null;
      done.complete();
    }
  }

  /// 排队执行，按先后顺序一个一个来
  Future<T> enqueue<T>(Future<T> Function() call) async {
    while (_pending != null) {
      await _pending;
    }
    return run(call);
  }

  /// 空闲时马上执行
  void afterPending(void Function() release) {
    if (isBusy) {
      unawaited(idle().then((_) => release()));
    } else {
      release();
    }
  }
}

/// PulseAudio 录音错误类型
enum PulseAudioError {
  none,
  libraryNotFound,
  connectionFailed,
  readFailed,
  notInitialized,
}

/// 使用 libpulse-simple 的音频采集服务
///
/// 优点：
/// - 设备名与系统设置完全一致（如 alsa_input.xxx）
/// - 自动处理采样率转换
/// - 与 PipeWire/PulseAudio 完美集成
class PulseAudioCapture {
  PulseAudioCapture({PulseNative native = const PulseNative()})
      : _native = native;

  final PulseNative _native;
  final _calls = NativeCallQueue();

  /// 录音流的地址，0 表示没有
  int _stream = 0;
  Pointer<Float>? _buffer;

  bool _isInitialized = false;
  bool _isCapturing = false;
  String? _lastError;

  /// initialize 时解析的设备名，start() 重建流时复用
  String? _deviceName;

  /// 每次开始、停止和释放都加一；打开期间变了，说明打开的流已经没有人要
  int _generation = 0;

  /// 之后的录音使用的设备，null 表示系统默认
  String? get deviceName => _deviceName;
  set deviceName(String? name) => _deviceName = name;

  /// 检查 libpulse-simple 是否可用
  static bool isAvailable() {
    try {
      LibPulseSimpleBindings();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 初始化 PulseAudio 录音
  ///
  /// [deviceName] 设备名（如 "alsa_input.pci-0000_00_08.0.analog-stereo"），
  /// 传入 null 或 "default" 使用系统默认设备
  Future<PulseAudioError> initialize({String? deviceName}) async {
    if (_isInitialized) {
      return PulseAudioError.none;
    }

    _deviceName = deviceName;

    // ignore: avoid_print
    print('[PulseAudioCapture] 📋 连接设备: ${deviceName ?? "default"}');

    // 创建录音流验证设备与服务可达（正式录音时 start() 会重建全新流）
    final generation = ++_generation;
    final createError = await _createStream(generation);
    if (createError != PulseAudioError.none) return createError;
    if (generation != _generation) return PulseAudioError.connectionFailed;
    // 留着它，桌面会一直显示麦克风使用中
    _freeStream();

    _buffer = calloc<Float>(PulseAudioConfig.framesPerBuffer);
    _isInitialized = true;
    // ignore: avoid_print
    print('[PulseAudioCapture] ✓ 初始化成功');
    return PulseAudioError.none;
  }

  /// 创建录音流 (使用 initialize 时保存的设备)；期间已停止或释放时马上关掉它
  Future<PulseAudioError> _createStream(int generation) async {
    // 还在进行的调用占着旧的流和缓冲区
    await _calls.idle();
    if (generation != _generation) return PulseAudioError.connectionFailed;
    _freeStream();
    try {
      return await _calls.run(() async {
        final opened = await _native.open(_deviceName);
        if (generation != _generation) {
          if (opened.stream != 0) _native.free(opened.stream);
          return PulseAudioError.connectionFailed;
        }
        if (opened.stream == 0) {
          _lastError = opened.error;
          // ignore: avoid_print
          print('[PulseAudioCapture] ❌ $_lastError');
          return PulseAudioError.connectionFailed;
        }
        _stream = opened.stream;
        return PulseAudioError.none;
      });
    } catch (e) {
      _lastError = '无法加载 libpulse-simple: $e';
      return PulseAudioError.libraryNotFound;
    }
  }

  /// 释放录音流，等正在使用它的调用返回之后。
  /// 只释放此刻的流：等待期间可能已经打开了新的
  void _freeStream() {
    final stream = _stream;
    _stream = 0;
    if (stream != 0) _calls.afterPending(() => _native.free(stream));
  }

  /// 开始录音
  ///
  /// 关键：每次录音都重建全新的录音流。流若在停录期间保持打开，
  /// 服务端会持续积压陈旧音频，而 PipeWire 的 pa_simple_flush 对录音流
  /// 实测是 no-op（返回成功但队列原封不动），录音只能按 1x 速率读到
  /// "积压时长之前"的旧数据——这正是"语音迟滞/上一句下次才出现"的根源。
  /// 重建流实测仅 ~10ms，且从机制上杜绝积压。
  ///
  /// 上一次的读取还没返回时一直等它，上限由调用方决定；不再需要时调用 [stop]。
  Future<PulseAudioError> start() async {
    if (!_isInitialized) {
      return PulseAudioError.notInitialized;
    }
    final generation = ++_generation;
    final createError = await _createStream(generation);
    if (createError != PulseAudioError.none) {
      return createError;
    }
    if (generation != _generation) return PulseAudioError.connectionFailed;
    _isCapturing = true;
    // ignore: avoid_print
    print('[PulseAudioCapture] ▶️ 开始录音 (全新流，无积压)');
    return PulseAudioError.none;
  }

  /// 停止录音并释放录音流 (停录期间不保留连接，杜绝积压)
  void stop() {
    _generation++;
    _isCapturing = false;
    _freeStream();
    // ignore: avoid_print
    print('[PulseAudioCapture] ⏹️ 停止录音');
  }

  /// 异步读取音频数据（阻塞发生在后台 isolate，主事件循环保持自由）
  ///
  /// 返回实际读取的样本数，失败返回 -1
  Future<int> readAsync(Pointer<Float> buffer, int samples) async {
    if (!_isCapturing || _stream == 0 || _calls.isBusy) {
      return -1;
    }

    final errorCode = await _calls.run(() =>
        _native.read(_stream, buffer.address, samples * sizeOf<Float>()));
    if (errorCode != 0) {
      _lastError = 'pa_simple_read 失败 (code=$errorCode)';
      // ignore: avoid_print
      print('[PulseAudioCapture] ❌ $_lastError');
      return -1;
    }
    return samples;
  }

  /// 录音链路延迟换算为尚未读取的帧数；失败时返回 null。
  /// 调用方必须先结束采集循环，不能与 read 并发调用。
  Future<int?> pendingFrames() async {
    if (!_isCapturing || _stream == 0 || _calls.isBusy) return null;
    final usec = await _calls.run(() => _native.latency(_stream));
    if (usec < 0) return null;
    return (usec * PulseAudioConfig.sampleRate + 999999) ~/ 1000000;
  }

  /// 获取内部缓冲区（零拷贝接口）
  Pointer<Float>? get buffer => _buffer;

  /// 是否已初始化
  bool get isInitialized => _isInitialized;

  /// 是否正在录音
  bool get isCapturing => _isCapturing;

  /// 最后的错误信息
  String? get lastError => _lastError;

  /// 释放资源；正在进行的调用返回之后才真正释放它用到的内存
  void dispose() {
    // ignore: avoid_print
    print('[PulseAudioCapture] 🗑️ 释放资源');
    stop();
    final buffer = _buffer;
    _buffer = null;
    if (buffer != null) _calls.afterPending(() => calloc.free(buffer));
    _isInitialized = false;
  }
}
