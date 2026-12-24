import 'dart:ffi';
import 'dart:isolate';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import '../ffi/portaudio_ffi.dart';
import '../ffi/libpulse_ffi.dart';
import 'pulse_audio_capture.dart' show NativeCallQueue;

/// PortAudio 的初始化计数和打开的流是全进程共用的，不加锁。初始化、打开、关闭、枚举
/// 和结束都在后台线程，必须在这里排队；读取等只碰自己的流，不用排队
final portAudioCalls = NativeCallQueue();

/// 音频输入设备状态 (Story 3-9: AC5)
enum DeviceAvailability {
  /// 设备可用
  available,

  /// 设备不可用 (被占用或其他原因)
  busy,
}

/// 音频输入设备信息 (Story 3-9: AC4, AC5)
class AudioInputDevice {
  /// 设备索引 (用于显示，从 0 开始)
  final int index;

  /// PortAudio 设备索引 (用于打开设备，-1 表示使用默认设备)
  final int paDeviceIndex;

  /// 设备名称 (内部名称，用于配置存储)
  final String name;

  /// 设备描述 (用户友好的显示名称)
  final String description;

  /// 设备状态
  final DeviceAvailability status;

  AudioInputDevice({
    required this.index,
    required this.paDeviceIndex,
    required this.name,
    required this.description,
    required this.status,
  });

  @override
  String toString() =>
      'AudioInputDevice(index=$index, paIndex=$paDeviceIndex, name="$name", status=$status)';
}

/// 音频设备服务 (Story 3-9: AC2, AC3, AC4, AC5, AC11, AC14)
///
/// 优先使用 libpulse 枚举设备（与系统设置一致），
/// 如果 libpulse 不可用则回退到 PortAudio
class AudioDeviceService {
  AudioDeviceService._();

  static final AudioDeviceService instance = AudioDeviceService._();

  /// PortAudio 绑定 (延迟初始化)
  PortAudioBindings? _paBindings;

  /// 缓存的设备列表
  List<AudioInputDevice>? _cachedDevices;

  /// 缓存时间戳
  DateTime? _cacheTime;

  /// 缓存有效期 (5 秒)
  static const Duration _cacheTtl = Duration(seconds: 5);

  /// 是否使用 libpulse 枚举
  bool? _usePulse;

  /// 获取 PortAudio 绑定
  PortAudioBindings get _pa {
    _paBindings ??= PortAudioBindings();
    return _paBindings!;
  }

  /// 列出所有可用的音频输入设备
  ///
  /// 优先使用 libpulse 枚举（与系统设置显示一致），失败则回退到 PortAudio
  ///
  /// 会阻塞，也不排队：只给没有录音的命令行用，界面用 [loadInputDevices]
  List<AudioInputDevice> listInputDevices({bool forceRefresh = false}) {
    // 检查缓存是否有效
    if (!forceRefresh &&
        _cachedDevices != null &&
        _cacheTime != null &&
        DateTime.now().difference(_cacheTime!) < _cacheTtl) {
      debugPrint('[AudioDeviceService] 📋 使用缓存设备列表 (${_cachedDevices!.length} 个设备)');
      return _cachedDevices!;
    }

    debugPrint('[AudioDeviceService] 📋 开始枚举音频设备...');

    // 优先使用 libpulse 枚举（设备名与系统设置一致）
    final pulseDevices = _listInputDevicesViaPulse();
    if (pulseDevices != null && pulseDevices.isNotEmpty) {
      _usePulse = true;
      _cachedDevices = pulseDevices;
      _cacheTime = DateTime.now();
      debugPrint('[AudioDeviceService] ✓ 使用 libpulse 枚举 (${pulseDevices.length} 个设备)');
      return pulseDevices;
    }

    // 回退到 PortAudio
    debugPrint('[AudioDeviceService] ⚠️ libpulse 不可用，回退到 PortAudio');
    _usePulse = false;
    final paDevices = _listInputDevicesViaPortAudio();
    _cachedDevices = paDevices;
    _cacheTime = DateTime.now();
    debugPrint('[AudioDeviceService] ✓ 使用 PortAudio 枚举 (${paDevices.length} 个设备)');
    return paDevices;
  }

  /// 后台枚举，测试可以替换
  @visibleForTesting
  Future<List<AudioInputDevice>?> Function() enumeratePulse = _pulseInBackground;
  @visibleForTesting
  Future<List<AudioInputDevice>> Function() enumeratePortAudio =
      _portAudioInBackground;

  static Future<List<AudioInputDevice>?> _pulseInBackground() =>
      Isolate.run(_pulseDevices);
  static Future<List<AudioInputDevice>> _portAudioInBackground() =>
      Isolate.run(_portAudioDevices);

  // 在后台 isolate 里执行，那里有自己的 instance
  static List<AudioInputDevice>? _pulseDevices() =>
      instance._listInputDevicesViaPulse();
  static List<AudioInputDevice> _portAudioDevices() =>
      instance._listInputDevicesViaPortAudio();

  /// 正在进行的枚举，每种最多一个
  Future<List<AudioInputDevice>?>? _askingPulse;
  Future<List<AudioInputDevice>>? _askingPortAudio;

  /// libpulse 成功过，之后失败只是暂时的
  bool _pulseWorked = false;

  bool _listingComplete = false;

  /// 最近一次 [loadInputDevices] 的列表能不能说明某个设备不存在。
  ///
  /// libpulse 暂时失败时，PortAudio 列出的是另一套名称，对不上不等于没有。
  bool get isListingComplete => _listingComplete;

  /// 同 [listInputDevices]，不阻塞界面线程，也不和录音同时改 PortAudio 的全局状态。
  ///
  /// 从不抛异常，失败时返回空列表。音频服务没有反应时一直等，上限由调用方决定。
  /// 每次都重新问 libpulse：之前的调用卡在 PortAudio 上时，刷新仍然有效。
  Future<List<AudioInputDevice>> loadInputDevices(
      {bool forceRefresh = false}) async {
    final cached = _cachedDevices;
    if (!forceRefresh &&
        cached != null &&
        DateTime.now().difference(_cacheTime!) < _cacheTtl) {
      return cached;
    }
    final pulse = await loadPulseDevices();
    if (pulse != null) _pulseWorked = true;
    _usePulse = pulse != null && pulse.isNotEmpty;
    _listingComplete = pulse != null;
    if (_usePulse!) return _remember(pulse!);

    try {
      final devices = await (_askingPortAudio ??= portAudioCalls
          .enqueue(enumeratePortAudio)
          .whenComplete(() => _askingPortAudio = null));
      // 等待期间 libpulse 又成功了，迟到的结果不能盖掉它
      if (_usePulse!) return devices;
      _listingComplete |= !_pulseWorked && devices.isNotEmpty;
      return _remember(devices);
    } catch (e) {
      debugPrint('[AudioDeviceService] ❌ 枚举设备失败: ${e.runtimeType}');
      return [];
    }
  }

  /// 只问 libpulse，不碰 PortAudio，不用也不改缓存；失败时返回 null，从不抛异常
  Future<List<AudioInputDevice>?> loadPulseDevices() async {
    try {
      return await (_askingPulse ??=
          enumeratePulse().whenComplete(() => _askingPulse = null));
    } catch (e) {
      debugPrint('[AudioDeviceService] ❌ libpulse 枚举失败: ${e.runtimeType}');
      return null;
    }
  }

  List<AudioInputDevice> _remember(List<AudioInputDevice> devices) {
    _cachedDevices = devices;
    _cacheTime = DateTime.now();
    return devices;
  }

  /// 使用 libpulse 枚举设备；null 表示失败，空列表表示没有麦克风
  List<AudioInputDevice>? _listInputDevicesViaPulse() {
    try {
      debugPrint('[AudioDeviceService] 🔍 尝试 libpulse 枚举...');
      final enumerator = PulseDeviceEnumerator();
      final sources = enumerator.enumerate();

      if (sources == null) {
        debugPrint('[AudioDeviceService] ⚠️ libpulse 枚举返回 null');
        return null;
      }
      debugPrint('[AudioDeviceService] 📋 libpulse 发现 ${sources.length} 个 source:');
      final devices = <AudioInputDevice>[];
      int displayIndex = 0;

      for (final source in sources) {
        if (source.isMonitor) {
          debugPrint('[AudioDeviceService]   - "${source.name}" (monitor，跳过)');
          continue;
        }

        debugPrint('[AudioDeviceService]   ✓ "${source.name}" -> "${source.description}"');
        devices.add(AudioInputDevice(
          index: displayIndex++,
          paDeviceIndex: paNoDevice, // libpulse 设备不使用 PortAudio 索引
          name: source.name,
          description: source.description,
          status: DeviceAvailability.available,
        ));
      }

      return devices;
    } catch (e) {
      debugPrint('[AudioDeviceService] ❌ libpulse 枚举失败: $e');
      return null;
    }
  }

  /// 使用 PortAudio 枚举设备（回退方案）
  List<AudioInputDevice> _listInputDevicesViaPortAudio() {
    final devices = <AudioInputDevice>[];

    try {
      final initResult = _pa.initialize();
      if (initResult != paNoError) {
        debugPrint(
            'AudioDeviceService: PortAudio 初始化失败: ${_pa.errorText(initResult)}');
        return devices;
      }

      try {
        final deviceCount = _pa.getDeviceCount();
        if (deviceCount < 0) {
          debugPrint(
              'AudioDeviceService: 获取设备数量失败: ${_pa.errorText(deviceCount)}');
          return devices;
        }

        int displayIndex = 0;
        for (int i = 0; i < deviceCount; i++) {
          final infoPtr = _pa.getDeviceInfo(i);
          if (infoPtr.address == 0) continue;

          final info = infoPtr.ref;
          // 只枚举有输入通道的设备
          if (info.maxInputChannels <= 0) continue;

          final name = info.name.toDartString();

          // 过滤掉底层 ALSA 硬件设备，只保留 default/pipewire/pulse
          if (name.contains('hw:') || name.contains('plughw:')) continue;

          devices.add(AudioInputDevice(
            index: displayIndex++,
            paDeviceIndex: i,
            name: name,
            description: name,
            status: DeviceAvailability.available,
          ));
        }
      } finally {
        _pa.terminate();
      }
    } catch (e) {
      debugPrint('AudioDeviceService: PortAudio 枚举设备失败: $e');
    }

    return devices;
  }

  /// 清除设备列表缓存
  void invalidateCache() {
    _pulseWorked = false;
    _cachedDevices = null;
    _cacheTime = null;
  }

  /// 名称只对上一部分的设备；对上多个时不猜，免得录到别的麦克风
  AudioInputDevice? _similarDevice(
      String name, List<AudioInputDevice> devices) {
    final similar = devices
        .where((device) =>
            device.name.contains(name) ||
            name.contains(device.name) ||
            device.description.contains(name) ||
            name.contains(device.description))
        .toList();
    return similar.length == 1 ? similar.single : null;
  }

  /// 按名称查找设备 (AC3)
  /// 返回显示索引 (index)，不是 PortAudio 设备索引
  int findDeviceByName(String name, {List<AudioInputDevice>? cachedDevices}) {
    final devices = cachedDevices ?? listInputDevices();

    // 1. 精确匹配
    for (final device in devices) {
      if (device.name == name || device.description == name) {
        return device.index;
      }
    }

    // 2. 子串匹配
    final similar = _similarDevice(name, devices);
    if (similar != null) return similar.index;

    return -1;
  }

  /// 通过配置名称（可能是 description 或 name）获取设备的 libpulse name
  /// 用于传递给 pa_simple_new
  String? getDevicePulseName(String configName, {List<AudioInputDevice>? cachedDevices}) {
    if (configName == 'default' || configName.isEmpty) {
      return null; // 使用默认设备
    }

    final devices = cachedDevices ?? listInputDevices();

    // 1. 精确匹配 description 或 name
    for (final device in devices) {
      if (device.description == configName || device.name == configName) {
        return device.name;
      }
    }

    // 2. 子串匹配
    final similar = _similarDevice(configName, devices);
    if (similar != null) return similar.name;

    return null; // 未找到，将使用默认设备
  }

  /// 根据显示索引获取 PortAudio 设备索引
  int getPaDeviceIndex(int displayIndex) {
    final devices = listInputDevices();
    if (displayIndex < 0 || displayIndex >= devices.length) {
      return paNoDevice;
    }
    return devices[displayIndex].paDeviceIndex;
  }

  /// 检查指定设备是否可用
  DeviceAvailability getDeviceStatus(int index) {
    final devices = listInputDevices();
    if (index < 0 || index >= devices.length) {
      return DeviceAvailability.busy;
    }
    return devices[index].status;
  }

  /// 是否正在使用 libpulse 枚举
  bool get isUsingPulse => _usePulse ?? false;
}
