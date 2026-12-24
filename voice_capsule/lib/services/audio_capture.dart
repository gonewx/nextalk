import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'package:ffi/ffi.dart';
import '../ffi/portaudio_ffi.dart';
import 'pulse_audio_capture.dart';
import 'audio_device_service.dart';

/// 音频采集配置
class AudioConfig {
  static const int sampleRate = 16000;
  static const int channels = 1;
  static const int framesPerBuffer = 1600; // 100ms @ 16kHz
  static const int firstFrameBuffer = 320; // 20ms @ 16kHz (首帧快速响应)
}

/// 音频采集错误类型
enum AudioCaptureError {
  none,
  initializationFailed,
  noInputDevice,
  deviceUnavailable,
  streamOpenFailed,
  streamStartFailed,
  readFailed,
}

/// 音频设备状态枚举 (Story 3-7: AC11-12)
/// 用于在录音前预检测设备可用性
enum AudioDeviceStatus {
  available, // 设备可用
  noDevice, // 无设备
  deviceBusy, // 设备被占用
  permissionDenied, // 权限不足
  unknown, // 未知状态
}

typedef PortAudioOpened = ({
  AudioCaptureError error,
  int stream,
  String? detail,
  bool fallback,
});

/// 打开 PortAudio 设备。每一步都可能阻塞，只在后台 isolate 里使用
class _PortAudioOpener {
  final PortAudioBindings _bindings = PortAudioBindings();

  /// 智能选择默认设备
  ///
  /// 在 PipeWire 环境下，Pa_GetDefaultInputDevice() 可能返回底层 ALSA 硬件设备
  /// (如 hw:0,0)，这些设备不支持采样率转换，会导致 paInvalidSampleRate 错误。
  ///
  /// 此方法通过枚举所有设备并过滤掉 hw:/plughw: 设备，选择一个 PipeWire 兼容的
  /// 虚拟设备作为默认设备。
  int _selectSmartDefaultDevice() {
    // ignore: avoid_print
    print('[AudioCapture] 📋 开始智能设备选择...');

    final deviceCount = _bindings.getDeviceCount();
    if (deviceCount <= 0) {
      // ignore: avoid_print
      print('[AudioCapture] ⚠️ PortAudio 设备数量: $deviceCount，回退到默认');
      return _bindings.getDefaultInputDevice();
    }

    // ignore: avoid_print
    print('[AudioCapture] 📋 PortAudio 检测到 $deviceCount 个设备:');

    final filteredDevices = <(int, String, int, double)>[]; // (index, name, channels, sampleRate)
    final skippedDevices = <String>[];

    // 遍历所有设备
    for (int i = 0; i < deviceCount; i++) {
      final infoPtr = _bindings.getDeviceInfo(i);
      if (infoPtr.address == 0) continue;

      final info = infoPtr.ref;
      final name = info.name.toDartString();
      final inputChannels = info.maxInputChannels;
      final sampleRate = info.defaultSampleRate;

      // 跳过无输入通道的设备
      if (inputChannels <= 0) {
        // ignore: avoid_print
        print('[AudioCapture]   [$i] "$name" (输出设备，跳过)');
        continue;
      }

      // 跳过底层 ALSA 硬件设备
      if (name.contains('hw:') || name.contains('plughw:')) {
        // ignore: avoid_print
        print('[AudioCapture]   [$i] "$name" ❌ 底层硬件设备，过滤');
        skippedDevices.add(name);
        continue;
      }

      // ignore: avoid_print
      print('[AudioCapture]   [$i] "$name" ✓ 可用 (ch=$inputChannels, rate=$sampleRate)');
      filteredDevices.add((i, name, inputChannels, sampleRate));
    }

    // ignore: avoid_print
    print('[AudioCapture] 📊 统计: 可用=${filteredDevices.length}, 过滤=${skippedDevices.length}');

    if (filteredDevices.isNotEmpty) {
      final (index, name, _, _) = filteredDevices.first;
      // ignore: avoid_print
      print('[AudioCapture] 🎯 智能选择: "$name" (index=$index)');
      return index;
    }

    // 回退到 PortAudio 默认设备
    final defaultIndex = _bindings.getDefaultInputDevice();
    final defaultInfo = _bindings.getDeviceInfo(defaultIndex);
    final defaultName = defaultInfo.address != 0
        ? defaultInfo.ref.name.toDartString()
        : 'unknown';
    // ignore: avoid_print
    print('[AudioCapture] ⚠️ 无可用设备，回退到 PortAudio 默认: "$defaultName" (index=$defaultIndex)');
    return defaultIndex;
  }

  /// Story 3-9: 根据设备名称解析设备索引 (AC2, AC3)
  ///
  /// 逻辑:
  /// 1. "default" 或空 → 使用智能默认设备选择（过滤底层硬件）
  /// 2. PortAudio 设备名 → 精确匹配 → 子串匹配 → 回退智能默认
  ///
  /// 返回: (设备索引, 是否回退到默认)
  (int, bool) _resolveDeviceIndex(String? deviceName) {
    // 如果是 "default" 或空，使用智能默认设备选择
    if (deviceName == null || deviceName.isEmpty || deviceName == 'default') {
      // ignore: avoid_print
      print('[AudioCapture] 📋 使用默认设备配置');
      final defaultIndex = _selectSmartDefaultDevice();
      return (defaultIndex, false);
    }

    // 尝试在 PortAudio 设备中按名称查找
    // ignore: avoid_print
    print('[AudioCapture] 📋 查找配置的设备: "$deviceName"');
    final deviceIndex = _findPortAudioDeviceByName(deviceName);
    if (deviceIndex >= 0) {
      final infoPtr = _bindings.getDeviceInfo(deviceIndex);
      final actualName = infoPtr.address != 0 ? infoPtr.ref.name.toDartString() : deviceName;
      // ignore: avoid_print
      print('[AudioCapture] ✓ 找到设备: "$actualName" (index=$deviceIndex)');
      return (deviceIndex, false);
    }

    // 回退到智能默认设备
    final defaultIndex = _selectSmartDefaultDevice();
    // ignore: avoid_print
    print('[AudioCapture] ⚠️ 未找到设备 "$deviceName"，回退到智能默认设备');
    return (defaultIndex, true);
  }

  /// 在 PortAudio 设备列表中按名称查找设备
  int _findPortAudioDeviceByName(String deviceName) {
    final deviceCount = _bindings.getDeviceCount();
    if (deviceCount <= 0) return -1;

    for (int i = 0; i < deviceCount; i++) {
      final infoPtr = _bindings.getDeviceInfo(i);
      if (infoPtr.address == 0) continue;

      final info = infoPtr.ref;
      if (info.maxInputChannels <= 0) continue;

      final name = info.name.toDartString();

      // 精确匹配或子串匹配
      if (name == deviceName || name.contains(deviceName) || deviceName.contains(name)) {
        return i;
      }
    }

    return -1;
  }

  /// [warmup] 打开后读一帧再停下，让硬件准备好
  PortAudioOpened open(String? deviceName, {required bool warmup}) {
    var fallback = false;
    PortAudioOpened failed(AudioCaptureError error, [String? detail]) =>
        (error: error, stream: 0, detail: detail, fallback: fallback);

    if (_bindings.initialize() != paNoError) {
      return failed(AudioCaptureError.initializationFailed);
    }
    // 必须和 initialize 成对，之后重试才会重新枚举设备
    PortAudioOpened close(PortAudioOpened result) {
      _bindings.terminate();
      return result;
    }

    // Story 3-9: 解析设备索引 (AC2, AC3)
    final int deviceIndex;
    (deviceIndex, fallback) = _resolveDeviceIndex(deviceName);
    if (deviceIndex == paNoDevice) {
      return close(failed(AudioCaptureError.noInputDevice));
    }
    if (fallback) {
      // ignore: avoid_print
      print('[AudioCapture] ⚠️ 配置的设备不可用，已回退到默认设备');
    }

    // 获取设备信息以获取默认延迟
    final deviceInfo = _bindings.getDeviceInfo(deviceIndex);
    if (deviceInfo == nullptr) {
      return close(failed(AudioCaptureError.deviceUnavailable));
    }

    return using((arena) {
      final inputParams = arena<PaStreamParameters>();
      inputParams.ref.device = deviceIndex;
      inputParams.ref.channelCount = AudioConfig.channels;
      inputParams.ref.sampleFormat = paFloat32;
      inputParams.ref.suggestedLatency = deviceInfo.ref.defaultLowInputLatency;
      inputParams.ref.hostApiSpecificStreamInfo = nullptr;

      final streamPtr = arena<Pointer<Void>>();
      final openResult = _bindings.openStream(
        streamPtr,
        inputParams,
        nullptr, // 无输出
        AudioConfig.sampleRate.toDouble(),
        AudioConfig.framesPerBuffer,
        paClipOff,
        nullptr, // 无回调，使用阻塞模式
        nullptr, // 无用户数据
      );
      if (openResult != paNoError) {
        final errorText = _bindings.errorText(openResult);
        final devName = deviceInfo.ref.name.toDartString();
        // ignore: avoid_print
        print('[AudioCapture] ⚠️ 打开音频流失败: $openResult ($errorText)');
        // ignore: avoid_print
        print('[AudioCapture] 📋 设备信息: "$devName", maxInputChannels=${deviceInfo.ref.maxInputChannels}, defaultSampleRate=${deviceInfo.ref.defaultSampleRate}');
        // ignore: avoid_print
        print('[AudioCapture] 💡 可能原因: 1) PulseAudio/PipeWire 未运行 2) 设备被占用 3) 权限不足');
        return close(failed(AudioCaptureError.streamOpenFailed,
            'PortAudio 错误: $openResult ($errorText), 设备: "$devName", maxInputChannels=${deviceInfo.ref.maxInputChannels}, defaultSampleRate=${deviceInfo.ref.defaultSampleRate}'));
      }

      final stream = streamPtr.value;
      if (warmup && _bindings.startStream(stream) == paNoError) {
        _bindings.readStream(
            stream,
            arena<Float>(AudioConfig.framesPerBuffer),
            AudioConfig.framesPerBuffer);
        _bindings.stopStream(stream);
      }
      return (
        error: AudioCaptureError.none,
        stream: stream.address,
        detail: null,
        fallback: fallback
      );
    });
  }
}

/// PortAudio 的阻塞模式在调用它的线程里等声音，停止和关闭也可能等服务端，
/// 所以全部在后台 isolate 里执行；测试可以替换
///
/// PortAudio 不允许多个线程同时调用，调用方必须一个一个来；打开和关闭还要在
/// [portAudioCalls] 里排队。
class PortAudioNative {
  const PortAudioNative();

  Future<PortAudioOpened> open(String? deviceName, {required bool warmup}) =>
      Isolate.run(() => _PortAudioOpener().open(deviceName, warmup: warmup));

  Future<int> start(int stream) => Isolate.run(
      () => PortAudioBindings().startStream(Pointer.fromAddress(stream)));

  Future<int> read(int stream, int buffer, int frames) =>
      Isolate.run(() => PortAudioBindings().readStream(
          Pointer.fromAddress(stream), Pointer.fromAddress(buffer), frames));

  Future<int> readAvailable(int stream) => Isolate.run(() =>
      PortAudioBindings().getStreamReadAvailable(Pointer.fromAddress(stream)));

  Future<int> stop(int stream) => Isolate.run(
      () => PortAudioBindings().stopStream(Pointer.fromAddress(stream)));

  Future<void> close(int stream) => Isolate.run(() {
        final bindings = PortAudioBindings();
        bindings.closeStream(Pointer.fromAddress(stream));
        bindings.terminate();
      });
}

/// 音频采集服务
///
/// 优先使用 libpulse-simple 进行音频采集（与系统设置一致），
/// 回退到 PortAudio。
/// 采样参数: 16kHz, 单声道, Float32
///
/// 原生调用可能一直不返回，也不能中断。这里保证：同一时刻只有一个调用，
/// 它返回之前不释放也不再使用它的流和缓冲区。等多久由调用方决定，
/// 不想等了就调用 [stop] 或 [dispose]，迟到的设备会自己关掉。
class AudioCapture {
  AudioCapture({
    PulseAudioCapture? Function()? createPulse,
    PortAudioNative portAudio = const PortAudioNative(),
    this.warmupLimit = const Duration(seconds: 10),
    this.pulseRetryLimit = const Duration(milliseconds: 300),
    this.configuredDevice,
    this.onDeviceFallback,
  })  : _createPulse = createPulse ?? _defaultPulse,
        _portAudio = portAudio;

  static PulseAudioCapture? _defaultPulse() =>
      PulseAudioCapture.isAvailable() ? PulseAudioCapture() : null;

  final PulseAudioCapture? Function() _createPulse;
  final PortAudioNative _portAudio;

  /// 应用启动时最多等预热多久；到时预热继续在后台进行
  final Duration warmupLimit;

  /// 开始录音时最多为重试 libpulse 等多久；到时先用 PortAudio
  final Duration pulseRetryLimit;

  /// 设置里选的设备，每次开始录音时读取
  final String Function()? configuredDevice;

  /// 找不到选定的设备、改用默认的；接上之前只通知一次
  final void Function(String device)? onDeviceFallback;

  final _calls = NativeCallQueue();

  /// PortAudio 流的地址，0 表示没有打开
  int _stream = 0;
  Pointer<Float>? _buffer;

  /// 启动时已经读到 [_buffer] 开头的样本数，属于第一次读取
  int _prefilled = 0;
  bool _isCapturing = false;
  bool _isWarmedUp = false; // 是否已预热
  Future<AudioCaptureError>? _warming;
  String? _deviceName;

  /// 选定的设备不在，正在用默认的；每次开始录音时再找一次
  bool _usingFallback = false;
  AudioCaptureError _lastReadError = AudioCaptureError.none; // M2 修复: 记录最近的读取错误
  String? _lastErrorDetail; // 详细错误信息 (用于诊断)

  /// 每次开始、停止和释放都加一，用来发现启动期间已经不需要了
  int _generation = 0;

  /// 每次释放加一，用来发现打开期间已经释放
  int _disposals = 0;

  // PulseAudio 支持，为 null 时使用 PortAudio
  PulseAudioCapture? _pulseCapture;

  /// 预热时 libpulse 在，但没有连上：之后每次开始录音前再试，见 [_retryPulse]
  bool _pulseFailed = false;
  Future<void>? _retryingPulse;

  /// 重试成功、还没有换上的；不占着录音流
  PulseAudioCapture? _recoveredPulse;

  /// 预热音频设备
  ///
  /// 在应用启动时调用，提前初始化音频采集。
  /// 优先使用 libpulse-simple（与系统设置一致），失败则回退到 PortAudio。
  ///
  /// Story 3-9: [deviceName] 设备名称（可能是 description 或内部名称），"default" 或空使用系统默认
  ///
  /// 返回值:
  /// - [AudioCaptureError.none] 预热成功
  /// - 其他错误码表示预热失败（但不影响后续使用）
  Future<AudioCaptureError> warmup({String? deviceName}) {
    if (_isWarmedUp) return Future.value(AudioCaptureError.none);
    final warming = _warming ??=
        _warmUp(deviceName).whenComplete(() => _warming = null);
    return warming.timeout(warmupLimit, onTimeout: () {
      _lastErrorDetail = '音频服务 ${warmupLimit.inSeconds} 秒没有反应';
      return AudioCaptureError.streamOpenFailed;
    });
  }

  Future<AudioCaptureError> _warmUp(String? deviceName) async {
    final disposals = _disposals;
    _deviceName = deviceName;
    // ignore: avoid_print
    print('[AudioCapture] 开始预热音频设备...');
    // ignore: avoid_print
    print('[AudioCapture] 📋 配置的设备: ${deviceName ?? "default"}');

    // 1. 优先尝试 PulseAudioCapture（与系统设置一致）
    final pulse = _createPulse();
    if (pulse != null) {
      // 将配置名称（可能是 description）转换为 libpulse name
      final devices = AudioDeviceService.instance;
      final named = _isNamed(deviceName);
      final pulseName = named
          ? devices.getDevicePulseName(deviceName!,
              cachedDevices: await devices.loadInputDevices())
          : null;
      final missing = named && pulseName == null;
      if (pulseName != null) {
        // ignore: avoid_print
        print('[AudioCapture] 📋 解析为 libpulse name: $pulseName');
      }
      // ignore: avoid_print
      print('[AudioCapture] 🔍 尝试使用 libpulse-simple...');
      final pulseResult = await pulse.initialize(deviceName: pulseName);
      if (disposals != _disposals) {
        pulse.dispose();
        return AudioCaptureError.initializationFailed;
      }
      _pulseFailed = pulseResult != PulseAudioError.none;
      if (pulseResult == PulseAudioError.none) {
        _pulseCapture = pulse;
        _isWarmedUp = true;
        if (missing) _useFallback(notify: devices.isListingComplete);
        // ignore: avoid_print
        print('[AudioCapture] ✅ 使用 libpulse-simple 预热成功');
        return AudioCaptureError.none;
      }
      // ignore: avoid_print
      print('[AudioCapture] ⚠️ libpulse-simple 初始化失败: ${pulse.lastError}');
      pulse.dispose();
    } else {
      // ignore: avoid_print
      print('[AudioCapture] ⚠️ libpulse-simple 不可用');
    }

    // 2. 回退到 PortAudio
    // ignore: avoid_print
    print('[AudioCapture] 📋 回退到 PortAudio...');
    final error = await _openPortAudio(deviceName, warmup: true);
    if (error == AudioCaptureError.none) {
      _isWarmedUp = true;
      // ignore: avoid_print
      print('[AudioCapture] ✅ 使用 PortAudio 预热成功');
    }
    return error;
  }

  static bool _isNamed(String? name) =>
      name != null && name.isNotEmpty && name != 'default';

  void _useFallback({required bool notify}) {
    if (_usingFallback) return;
    // 列表没有读到时说不准设备在不在，之后再找
    _usingFallback = true;
    if (notify) onDeviceFallback?.call(_deviceName!);
  }

  /// 重新查找选定的设备，返回要用的设备是否变了；没有录音时才能用
  Future<bool> _resolvePulseDevice(PulseAudioCapture pulse,
      {bool switched = false}) async {
    String? found;
    if (_isNamed(_deviceName)) {
      final listed = await AudioDeviceService.instance.loadPulseDevices();
      found = AudioDeviceService.instance
          .getDevicePulseName(_deviceName!, cachedDevices: listed ?? const []);
      if (found == null) {
        // 读不到列表时继续用原来的，除非用户已经换了设备
        if (listed == null && !_usingFallback && !switched) return false;
        _useFallback(notify: listed != null);
      } else {
        _usingFallback = false;
      }
    } else {
      _usingFallback = false;
    }
    final changed = pulse.deviceName != found;
    pulse.deviceName = found;
    return changed;
  }

  /// 再试一次 libpulse，最多等 [pulseRetryLimit]。上一次还没返回时不等也不再试，
  /// 它迟到的结果留给下一次录音
  Future<void> _retryPulse() async {
    if (_retryingPulse != null) return;
    final retrying = _retryingPulse =
        _reconnectPulse().whenComplete(() => _retryingPulse = null);
    await retrying.timeout(pulseRetryLimit, onTimeout: () {});
  }

  Future<void> _reconnectPulse() async {
    final disposals = _disposals;
    final pulse = _createPulse();
    if (pulse == null) return;
    final name = _deviceName ?? '';
    String? pulseName;
    if (name.isNotEmpty && name != 'default') {
      pulseName = AudioDeviceService.instance.getDevicePulseName(name,
          cachedDevices:
              await AudioDeviceService.instance.loadPulseDevices() ?? const []);
      // 音频服务刚恢复时设备可能还没出现，换过去就会一直用默认设备
      if (pulseName == null || disposals != _disposals) return;
    }
    final result = await pulse.initialize(deviceName: pulseName);
    if (disposals != _disposals || result != PulseAudioError.none) {
      pulse.dispose();
      return;
    }
    _recoveredPulse = pulse;
  }

  /// 换回 libpulse，关掉 PortAudio 的流。没有录音、也没有进行中的调用时才能用
  Future<void> _switchToPulse(PulseAudioCapture pulse) async {
    // ignore: avoid_print
    print('[AudioCapture] ✅ libpulse-simple 已恢复，不再使用 PortAudio');
    _recoveredPulse = null;
    _pulseFailed = false;
    _pulseCapture = pulse;
    final stream = _stream;
    final buffer = _buffer;
    _stream = 0;
    _buffer = null;
    if (stream != 0) await _closePortAudio(stream, buffer);
  }

  Future<AudioCaptureError> _openPortAudio(String? deviceName,
      {required bool warmup}) async {
    final disposals = _disposals;
    await _calls.idle();
    try {
      return await _calls.run(() async {
        final opened = await portAudioCalls
            .enqueue(() => _portAudio.open(deviceName, warmup: warmup));
        if (opened.fallback) _useFallback(notify: true);
        if (opened.detail != null) _lastErrorDetail = opened.detail;
        if (opened.stream == 0) return opened.error;
        if (disposals != _disposals) {
          await portAudioCalls.enqueue(() => _portAudio.close(opened.stream));
          return AudioCaptureError.initializationFailed;
        }
        _stream = opened.stream;
        _buffer = calloc<Float>(AudioConfig.framesPerBuffer);
        return AudioCaptureError.none;
      });
    } catch (e) {
      _lastErrorDetail = '$e';
      return AudioCaptureError.initializationFailed;
    }
  }

  /// 正在进行的调用返回之后，关闭流并释放它用到的内存
  Future<void> _closePortAudio(int stream, Pointer<Float>? buffer) async {
    await _calls.idle();
    try {
      await _calls.run(
          () => portAudioCalls.enqueue(() => _portAudio.close(stream)));
    } catch (e) {
      // ignore: avoid_print
      print('[AudioCapture] ⚠️ 关闭 PortAudio 失败: ${e.runtimeType}');
    }
    if (buffer != null) calloc.free(buffer);
  }

  /// Story 3-7: 检查音频设备状态 (不初始化流，仅检测)
  /// 用于在录音前预检测设备可用性
  ///
  /// 返回值:
  /// - [AudioDeviceStatus.available] 设备可用
  /// - [AudioDeviceStatus.noDevice] 未检测到麦克风
  /// - [AudioDeviceStatus.deviceBusy] 设备被其他应用占用
  /// - [AudioDeviceStatus.permissionDenied] 权限不足
  /// - [AudioDeviceStatus.unknown] 未知状态
  static Future<AudioDeviceStatus> checkDeviceStatus() =>
      portAudioCalls.enqueue(() => Isolate.run(_checkDeviceStatus));

  static AudioDeviceStatus _checkDeviceStatus() {
    final bindings = PortAudioBindings();

    // 1. 初始化 PortAudio
    final initResult = bindings.initialize();
    if (initResult != paNoError) {
      return AudioDeviceStatus.unknown;
    }

    try {
      // 2. 获取默认输入设备
      final deviceIndex = bindings.getDefaultInputDevice();
      if (deviceIndex == paNoDevice) {
        return AudioDeviceStatus.noDevice;
      }

      // 3. 获取设备信息
      final deviceInfo = bindings.getDeviceInfo(deviceIndex);
      if (deviceInfo == nullptr) {
        return AudioDeviceStatus.noDevice;
      }

      // 4. 尝试打开流以检测设备是否被占用
      final inputParams = calloc<PaStreamParameters>();
      final streamPtr = calloc<Pointer<Void>>();

      try {
        inputParams.ref.device = deviceIndex;
        inputParams.ref.channelCount = AudioConfig.channels;
        inputParams.ref.sampleFormat = paFloat32;
        inputParams.ref.suggestedLatency =
            deviceInfo.ref.defaultLowInputLatency;
        inputParams.ref.hostApiSpecificStreamInfo = nullptr;

        final openResult = bindings.openStream(
          streamPtr,
          inputParams,
          nullptr,
          AudioConfig.sampleRate.toDouble(),
          AudioConfig.framesPerBuffer,
          paClipOff,
          nullptr,
          nullptr,
        );

        if (openResult == paNoError) {
          // 成功打开，立即关闭
          bindings.closeStream(streamPtr.value);
          return AudioDeviceStatus.available;
        } else if (openResult == paDeviceUnavailable) {
          return AudioDeviceStatus.deviceBusy;
        } else if (openResult == paInvalidChannelCount) {
          return AudioDeviceStatus.permissionDenied;
        } else {
          return _mapPaError(openResult);
        }
      } finally {
        calloc.free(inputParams);
        calloc.free(streamPtr);
      }
    } finally {
      // 5. 释放 PortAudio
      bindings.terminate();
    }
  }

  /// 将 PortAudio 错误码映射到 AudioDeviceStatus
  static AudioDeviceStatus _mapPaError(int paErrorCode) {
    switch (paErrorCode) {
      case paNoDevice:
        return AudioDeviceStatus.noDevice;
      case paDeviceUnavailable:
        return AudioDeviceStatus.deviceBusy;
      case paInternalError:
        return AudioDeviceStatus.unknown;
      default:
        return AudioDeviceStatus.unknown;
    }
  }

  /// 启动音频采集
  ///
  /// Story 3-9: [deviceName] 可选设备名称，默认使用预热时的设备
  ///
  /// 预热时 libpulse 没有连上的，先用很短的时间再试一次，成功就换回。
  /// 预热或上一次的读取还没返回时一直等，上限由调用方决定。期间调用 [stop] 或
  /// [dispose] 会让它失败，并关掉迟到的设备。
  ///
  /// 返回值:
  /// - [AudioCaptureError.none] 成功
  /// - [AudioCaptureError.initializationFailed] PortAudio 初始化失败
  /// - [AudioCaptureError.noInputDevice] 无可用输入设备
  /// - [AudioCaptureError.streamOpenFailed] 无法打开音频流
  /// - [AudioCaptureError.streamStartFailed] 无法启动音频流
  Future<AudioCaptureError> start({String? deviceName}) async {
    if (_isCapturing) {
      return AudioCaptureError.none;
    }
    final generation = ++_generation;
    bool abandoned() => generation != _generation;

    await _warming;
    if (abandoned()) return AudioCaptureError.streamStartFailed;

    if (_pulseFailed) {
      await _calls.idle();
      if (abandoned()) return AudioCaptureError.streamStartFailed;
      if (_recoveredPulse == null) await _retryPulse();
      if (abandoned()) return AudioCaptureError.streamStartFailed;
      final recovered = _recoveredPulse;
      if (recovered != null) await _switchToPulse(recovered);
      if (abandoned()) return AudioCaptureError.streamStartFailed;
    }

    final pulse = _pulseCapture;
    final chosen = configuredDevice?.call();
    final switched = chosen != null && chosen != (_deviceName ?? 'default');
    if (switched) {
      _deviceName = chosen;
      _usingFallback = false;
    }
    if (pulse != null) {
      if (switched || _usingFallback) {
        await _resolvePulseDevice(pulse, switched: switched);
        if (abandoned()) return AudioCaptureError.streamStartFailed;
      }
      var result = await pulse.start();
      // 选定的麦克风可能刚被拔掉，改用默认的再试一次
      if (result != PulseAudioError.none &&
          !abandoned() &&
          pulse.deviceName != null &&
          await _resolvePulseDevice(pulse) &&
          !abandoned()) {
        result = await pulse.start();
      }
      if (result != PulseAudioError.none || abandoned()) {
        return AudioCaptureError.streamStartFailed;
      }
      _isCapturing = true;
      return AudioCaptureError.none;
    }

    await _calls.idle();
    if (abandoned()) return AudioCaptureError.streamStartFailed;
    if (switched && _stream != 0) {
      final stream = _stream;
      final buffer = _buffer;
      _stream = 0;
      _buffer = null;
      await _closePortAudio(stream, buffer);
      if (abandoned()) return AudioCaptureError.streamStartFailed;
    }
    // 之前打开的流在音频服务重启后已经失效，重新打开再试一次
    final reused = _stream != 0;
    final error = await _startPortAudio(deviceName, abandoned);
    if (reused && error == AudioCaptureError.streamStartFailed && !abandoned()) {
      return _startPortAudio(deviceName, abandoned);
    }
    return error;
  }

  /// 需要时先打开流；启动失败则关掉它
  Future<AudioCaptureError> _startPortAudio(
      String? deviceName, bool Function() abandoned) async {
    if (_stream == 0) {
      final error =
          await _openPortAudio(deviceName ?? _deviceName, warmup: false);
      if (error != AudioCaptureError.none) return error;
      if (abandoned()) return AudioCaptureError.streamStartFailed;
    }

    final stream = _stream;
    final buffer = _buffer!;
    final startResult = await _calls.run(() async {
      final result = await _portAudio.start(stream);
      // 先读 20ms：声音一批一批到，这样之后每次读取都在一批到达之后，
      // 停止时不用先等正在进行的读取
      if (result == paNoError && !abandoned()) {
        final prefill = await _portAudio.read(
            stream, buffer.address, AudioConfig.firstFrameBuffer);
        _prefilled = prefill == paNoError || prefill == paInputOverflowed
            ? AudioConfig.firstFrameBuffer
            : 0;
      }
      if (result == paNoError && abandoned()) await _portAudio.stop(stream);
      return result;
    });
    if (abandoned()) return AudioCaptureError.streamStartFailed;
    if (startResult != paNoError) {
      // 关掉，下一次重新打开
      _stream = 0;
      _buffer = null;
      await _closePortAudio(stream, buffer);
      return AudioCaptureError.streamStartFailed;
    }
    _isCapturing = true;
    return AudioCaptureError.none;
  }

  /// 异步读取音频数据，阻塞发生在后台 isolate
  ///
  /// [buffer] 目标缓冲区，返回之前不能释放或另作他用
  /// [samples] 要读取的样本数
  ///
  /// 返回值:
  /// - > 0: 实际读取的样本数
  /// - -1: 读取失败 (检查 [lastReadError] 获取详细错误类型)
  Future<int> readAsync(Pointer<Float> buffer, int samples) async {
    final pulse = _pulseCapture;
    if (!_isCapturing || (pulse == null && _calls.isBusy)) {
      _lastReadError = AudioCaptureError.readFailed;
      return -1;
    }
    if (pulse != null) {
      final result = await pulse.readAsync(buffer, samples);
      _lastReadError =
          result < 0 ? AudioCaptureError.readFailed : AudioCaptureError.none;
      return result;
    }

    final stream = _stream;
    final head = _prefilled < samples ? _prefilled : samples;
    _prefilled = 0;
    if (head > 0 && buffer != _buffer) {
      buffer.asTypedList(head).setAll(0, _buffer!.asTypedList(head));
    }
    final result = head == samples
        ? paNoError
        : await _calls.run(() =>
            _portAudio.read(stream, (buffer + head).address, samples - head));
    _lastReadError = switch (result) {
      // paInputOverflowed 时数据仍然有效 (不视为错误)
      paNoError || paInputOverflowed => AudioCaptureError.none,
      // M2 修复: 检测设备不可用错误
      paDeviceUnavailable => AudioCaptureError.deviceUnavailable,
      _ => AudioCaptureError.readFailed,
    };
    return _lastReadError == AudioCaptureError.none ? samples : -1;
  }

  /// 停止前获取一次待读音频快照。须在采集循环退出后调用。
  /// PulseAudio 包含设备/服务端链路延迟，PortAudio 返回可读帧数。
  Future<int?> pendingFrames() async {
    if (!_isCapturing) return null;
    final pulse = _pulseCapture;
    if (pulse != null) return pulse.pendingFrames();
    if (_calls.isBusy) return null;
    final stream = _stream;
    final frames = await _calls.run(() => _portAudio.readAvailable(stream));
    return frames < 0 ? null : frames;
  }

  /// 停止音频采集；正在进行的调用返回之后才真正停下设备
  Future<void> stop() async {
    _generation++;
    final capturing = _isCapturing;
    _isCapturing = false;
    final pulse = _pulseCapture;
    if (pulse != null) {
      // 启动途中也要告诉它：迟到的流没有人要了
      pulse.stop();
      return;
    }
    if (capturing) await _stopPortAudio(_stream);
  }

  Future<void> _stopPortAudio(int stream) async {
    await _calls.idle();
    // 等待期间已经释放
    if (stream != _stream) return;
    await _calls.run(() => _portAudio.stop(stream));
  }

  /// 释放所有资源；正在进行的调用返回之后才释放它用到的流和内存
  FutureOr<void> dispose() {
    _generation++;
    _disposals++;
    _isCapturing = false;
    _isWarmedUp = false;
    _pulseCapture?.dispose();
    _pulseCapture = null;
    _recoveredPulse?.dispose();
    _recoveredPulse = null;
    _pulseFailed = false;
    final stream = _stream;
    final buffer = _buffer;
    _stream = 0;
    _buffer = null;
    if (stream != 0) return _closePortAudio(stream, buffer);
  }

  /// Story 2.3 使用此 getter 获取缓冲区指针 (零拷贝接口)
  /// 要求：缓冲区大小 >= 1600 samples (100ms @ 16kHz)
  Pointer<Float> get buffer {
    final buffer = _pulseCapture?.buffer ?? _buffer;
    if (buffer == null) {
      throw StateError('AudioCapture 未初始化，请先调用 start()');
    }
    return buffer;
  }

  /// 是否正在采集
  bool get isCapturing => _isCapturing;

  /// PortAudio 流是否已打开
  bool get isInitialized => _stream != 0;

  /// 最近一次 readAsync() 调用的错误类型 (M2 修复)
  /// 当 readAsync() 返回 -1 时，检查此属性获取详细错误信息
  AudioCaptureError get lastReadError => _lastReadError;

  /// 详细错误信息 (用于诊断)
  /// 当 warmup() 或 start() 返回错误时，检查此属性获取详细信息
  String? get lastErrorDetail => _lastErrorDetail;
}
