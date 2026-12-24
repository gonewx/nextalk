import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yaml/yaml.dart';

import '../constants/polish_constants.dart';
import '../constants/settings_constants.dart';
import 'asr/engine_initializer.dart';
import 'text_post_processor.dart';
import 'deepseek_settings_store.dart';
import 'polish_settings_store.dart';

/// 模型切换回调类型 (Zipformer 版本切换)
typedef ModelSwitchCallback = Future<void> Function(ModelType newType);

/// 引擎切换回调类型 (Story 2-7: Zipformer ↔ SenseVoice)
typedef EngineSwitchCallback = Future<void> Function(EngineType newType);

/// settings.yaml 读取失败的原因
///
/// 只保存行号和解析器的简短说明，不保存文件内容：文件里可能有 API Key
class ConfigParseError {
  const ConfigParseError({this.line, this.message});

  /// 出错的行号 (从 1 开始)；不是格式问题 (如编码错误) 时为 null
  final int? line;

  /// 解析器给出的简短说明，不含文件内容
  final String? message;

  /// 给用户看的说明：哪里错了、现在用的是什么、怎么恢复
  String describe({required bool isZh}) {
    final path = SettingsConstants.settingsFilePath;
    if (isZh) {
      final where = line == null ? '无法读取' : '第 $line 行附近格式有误';
      return '配置文件 $path $where，其中的设置都没有生效，'
          '现在用的是默认设置。常见原因是引号没有成对，或用了中文引号“”。'
          '改好后重启 Nextalk。';
    }
    final where = line == null
        ? 'could not be read'
        : 'has a format error near line $line';
    return 'The config file $path $where. None of its settings are in effect; '
        'defaults are used. A common cause is an unpaired quote or a '
        'Chinese quote mark “”. Restart Nextalk after fixing it.';
  }
}

enum InjectionMode { auto, paste, native, unicode }

/// 设置服务
///
/// 管理应用配置，支持:
/// - SharedPreferences 存储运行时配置 (模型类型)
/// - YAML 文件存储高级配置 (自定义下载 URL)
/// - 运行时引擎状态 (actualEngineType)
class SettingsService {
  SettingsService._();

  static final SettingsService instance = SettingsService._();

  SharedPreferences? _prefs;
  InjectionMode get injectionMode => InjectionMode.values.firstWhere(
      (m) => m.name == _prefs?.getString("injection_mode"),
      orElse: () => InjectionMode.auto);
  Future<void> setInjectionMode(InjectionMode mode) async {
    await _prefs?.setString("injection_mode", mode.name);
  }

  bool _isInitialized = false;

  // 缓存的 YAML 配置
  Map<String, dynamic>? _yamlConfig;

  // 由 YAML `text:` 节构建的文本后处理器 (配置重载时失效)
  TextPostProcessor? _textPostProcessor;

  /// settings.yaml 读取失败时不为 null：文件里的设置都没有生效，用的是默认值。
  /// 每次成功读取后清除
  final ValueNotifier<ConfigParseError?> configParseError = ValueNotifier(null);

  /// 实际运行的引擎类型 (运行时状态，可能因回退与配置不同)
  /// 这是引擎状态的**单一来源**，所有组件都应从这里读取
  EngineType? _actualEngineType;

  /// 模型切换回调 (由 main.dart 注入)
  ModelSwitchCallback? onModelSwitch;

  /// Story 2-7: 引擎切换回调 (由 main.dart 注入)
  EngineSwitchCallback? onEngineSwitch;

  /// 在设置里打开自动补标点后调用 (由 main.dart 注入，后台装配标点器，无需重启)
  void Function()? onAutoPunctuationEnabled;

  /// 下载或检测确认模型装好后调用 (由 main.dart 注入，当前引擎无需重启即可用)
  Future<void> Function()? onModelInstalled;

  /// 是否已初始化
  bool get isInitialized => _isInitialized;

  /// 获取实际运行的引擎类型
  /// 如果尚未设置，返回配置的引擎类型
  EngineType get actualEngineType => _actualEngineType ?? engineType;

  /// 设置实际运行的引擎类型
  void setActualEngineType(EngineType type) {
    _actualEngineType = type;
    debugPrint('SettingsService: 实际引擎类型已设置为 $type');
  }

  /// 检查是否发生了引擎回退 (实际引擎与配置不同)
  bool get hasEngineFallback {
    if (_actualEngineType == null) return false;
    return _actualEngineType != engineType;
  }

  /// 仅测试使用：回到未初始化，模拟重启
  @visibleForTesting
  void resetForTest() {
    _isInitialized = false;
    _prefs = null;
    _yamlConfig = null;
    _actualEngineType = null;
    configParseError.value = null;
  }

  /// 初始化设置服务
  ///
  /// [isInstalled] 判断本地引擎的模型是否装好。没有保存引擎的人升级后继续用原来的
  /// 引擎；一个模型都没有才是新安装，默认 Zipformer
  Future<void> initialize(
      {required bool Function(EngineType type) isInstalled}) async {
    if (_isInitialized) return;

    _prefs = await loadPreferences();

    // 加载 YAML 配置
    await _loadYamlConfig();
    await _adoptEditedEngine();
    final installed = _unsavedOrder.where(isInstalled);
    if (savedEngineType != null) {
      // 在文件里写了引擎，不再是没有选过
      await _prefs!.remove(SettingsConstants.keyUnsavedEngine);
    } else {
      final current = _newInstallEngine;
      if (current == null && installed.isEmpty) {
        await _setNewInstallEngine(SettingsConstants.defaultEngineType);
      } else if (current != null &&
          installed.isNotEmpty &&
          !installed.contains(current)) {
        // 只下载了别的模型：记下这次用的，以后再装别的也不切换
        await _saveUsedEngine(
            EngineInitializer.fallbackOrder.firstWhere(installed.contains));
      }
    }

    // 确保配置目录和文件存在
    final engine = savedEngineType ?? _newInstallEngine ?? installed.first;
    try {
      if (_ensureConfigFile(engine)) await _loadYamlConfig();
      _protectApiKey();
    } on FileSystemException catch (e) {
      // 没有配置文件也能用默认值运行
      debugPrint('SettingsService: 创建默认配置文件失败: ${e.osError?.message}');
    }

    _isInitialized = true;
  }

  /// 偏好文件可能的位置，与 shared_preferences 在 Linux 上的规则相同
  @visibleForTesting
  List<String> preferencesFiles = [
    for (final name in const ['nextalk', 'com.gonewx.nextalk'])
      '${_dataHome()}/$name/shared_preferences.json'
  ];

  static String _dataHome() {
    final home = Platform.environment['XDG_DATA_HOME'] ?? '';
    return home.isNotEmpty
        ? home
        : '${Platform.environment['HOME']}/.local/share';
  }

  /// 读取偏好；文件损坏时改名为 .corrupt 再重新开始，不能让它挡住启动。
  /// 窗口服务也会读取偏好，启动时要先调用这里
  Future<SharedPreferences> loadPreferences() async {
    try {
      return await SharedPreferences.getInstance();
    } catch (e) {
      debugPrint('SettingsService: 读取偏好失败: ${e.runtimeType}');
      var renamed = false;
      for (final path in preferencesFiles) {
        final file = File(path);
        if (!file.existsSync()) continue;
        try {
          if (jsonDecode(file.readAsStringSync()) is Map) continue;
        } on FileSystemException {
          continue;
        } on FormatException {/* 损坏 */}
        file.renameSync('$path.corrupt');
        renamed = true;
      }
      if (!renamed) rethrow;
      return SharedPreferences.getInstance();
    }
  }

  /// 在界面选过引擎之后，用户又手改了文件里的 `engine`：以改过的为准。
  ///
  /// 旧版本不看文件，两边可能早就不同；第一次只记下文件里的值，不切换
  Future<void> _adoptEditedEngine() async {
    final prefs = _prefs!;
    if (configParseError.value != null ||
        prefs.getString(SettingsConstants.keyEngineType) == null) {
      return;
    }
    final name = _yamlValue(['model', 'engine']);
    final engine = _parseEngine(name);
    final seen = prefs.getString(SettingsConstants.keyYamlEngine);
    // 写错的名字不生效，也不记下
    if (seen != null && name != null && engine == null) return;
    final current = engine == null ? '' : _engineName(engine);
    if (current == seen) return;
    if (seen != null && engine != null) {
      await prefs.setString(SettingsConstants.keyEngineType, current);
    }
    await prefs.setString(SettingsConstants.keyYamlEngine, current);
  }

  /// 只有本人能读写配置文件
  static void _restrict(File file) =>
      Process.runSync('chmod', ['600', file.path]);

  /// 手写了密钥的配置文件可能别人也能读
  void _protectApiKey() {
    if (deepseekKeyFromEnvironment || !hasDeepSeekConfig) return;
    final file = File(SettingsConstants.settingsFilePath);
    if (file.statSync().mode & 0x3f != 0) _restrict(file);
  }

  /// 没有保存引擎时的顺序，与默认改为 Zipformer 之前相同
  static const _unsavedOrder = [
    EngineType.qwen3Asr,
    EngineType.sensevoice,
    EngineType.zipformer,
  ];

  /// 新安装的人还没有选过引擎时使用的引擎；不是新安装时为 null
  EngineType? get _newInstallEngine =>
      _parseEngine(_prefs?.getString(SettingsConstants.keyUnsavedEngine));

  Future<void> _setNewInstallEngine(EngineType type) =>
      _prefs!.setString(SettingsConstants.keyUnsavedEngine, _engineName(type));

  /// 文件里是模板写的引擎时改成 [type]，以后按保存过的处理；文件没有写引擎时只记下
  Future<void> _saveUsedEngine(EngineType type) async {
    if (!_isTemplateEngine) return _setNewInstallEngine(type);
    try {
      await _updateYamlEngineType(_engineName(type));
      await _prefs!.remove(SettingsConstants.keyUnsavedEngine);
    } catch (e) {
      // 这次仍会用装着的模型，下次启动再写
      debugPrint('SettingsService: 保存正在用的引擎失败: ${e.runtimeType}');
    }
  }

  /// 文件里的引擎是新安装时模板写的，不是用户选的
  bool get _isTemplateEngine {
    final model = _yamlConfig?['model'];
    return _prefs!.getString(SettingsConstants.keyEngineType) == null &&
        _newInstallEngine == SettingsConstants.defaultEngineType &&
        model is Map &&
        model['engine'] == _engineName(SettingsConstants.defaultEngineType);
  }

  /// 配置文件不存在时按模板生成，写入 [engine]；返回是否生成了
  bool _ensureConfigFile(EngineType engine) {
    final configDir = Directory(SettingsConstants.configDir);
    if (!configDir.existsSync()) {
      configDir.createSync(recursive: true);
    }

    final settingsFile = File(SettingsConstants.settingsFilePath);
    if (settingsFile.existsSync()) return false;
    settingsFile.writeAsStringSync(SettingsConstants.defaultSettingsYaml
        .replaceFirst(
            '  engine: ${_engineName(SettingsConstants.defaultEngineType)}\n',
            '  engine: ${_engineName(engine)}\n'));
    _restrict(settingsFile);
    debugPrint('SettingsService: 创建默认配置文件');
    return true;
  }

  /// 加载 YAML 配置
  Future<void> _loadYamlConfig() async {
    _textPostProcessor = null;
    try {
      final settingsFile = File(SettingsConstants.settingsFilePath);
      if (settingsFile.existsSync()) {
        final content = settingsFile.readAsStringSync();
        final yaml = loadYaml(content);
        if (yaml is YamlMap) {
          _yamlConfig = _yamlToMap(yaml);
        } else if (yaml != null) {
          // 顶层不是 `键: 值` (如写成了列表)，整份配置都用不上
          _yamlConfig = null;
          configParseError.value = const ConfigParseError(
              line: 1, message: 'Top level is not a mapping.');
          return;
        }
      }
      configParseError.value = null;
    } on YamlException catch (e) {
      // 不用 e.toString()：它会带出文件里出错的那一行
      final parsed = e.span == null ? null : e.span!.start.line + 1;
      // 引号没闭合时解析器报在文件末尾，指向引号不成对的那一行更有用
      final unpaired = _firstUnpairedQuoteLine();
      final line = unpaired != null && (parsed == null || unpaired <= parsed)
          ? unpaired
          : parsed;
      debugPrint('SettingsService: 加载 YAML 配置失败，第 $line 行附近: ${e.message}');
      _yamlConfig = null;
      configParseError.value = ConfigParseError(line: line, message: e.message);
    } catch (e) {
      debugPrint('SettingsService: 加载 YAML 配置失败: ${e.runtimeType}');
      _yamlConfig = null;
      configParseError.value = const ConfigParseError();
    }
  }

  /// 第一个双引号个数为奇数的行 (从 1 开始)，跳过注释行；没有时为 null
  int? _firstUnpairedQuoteLine() {
    try {
      final lines = File(SettingsConstants.settingsFilePath).readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final text = lines[i];
        if (text.trimLeft().startsWith('#')) continue;
        final quotes = RegExp(r'(?<!\\)"').allMatches(text).length;
        if (quotes.isOdd) return i + 1;
      }
    } catch (_) {}
    return null;
  }

  /// 将 YamlMap 转换为普通 Map
  Map<String, dynamic> _yamlToMap(YamlMap yaml) {
    final result = <String, dynamic>{};
    for (final key in yaml.keys) {
      final value = yaml[key];
      if (value is YamlMap) {
        result[key.toString()] = _yamlToMap(value);
      } else if (value is YamlList) {
        result[key.toString()] = value.toList();
      } else {
        result[key.toString()] = value;
      }
    }
    return result;
  }

  /// 重新加载配置 (用于检测配置文件变更)
  Future<void> reload() async {
    await _loadYamlConfig();
  }

  /// 配置里 [path] 处的值；中间某一层写成了别的类型时为 null
  Object? _yamlValue(List<String> path) {
    Object? node = _yamlConfig;
    for (final key in path) {
      if (node is! Map) return null;
      node = node[key];
    }
    return node;
  }

  /// 不是字符串时按没有写处理，不能让写错的值中断启动
  String? _yamlString(String section, String key, [String? subKey]) {
    final value = _yamlValue([section, key, if (subKey != null) subKey]);
    return value is String ? value : null;
  }

  // ===== 模型类型 =====

  /// 获取当前模型类型
  ModelType get modelType {
    if (_prefs == null) return SettingsConstants.defaultModelType;

    final typeStr = _prefs!.getString(SettingsConstants.keyModelType);
    if (typeStr == null) {
      // 尝试从 YAML 读取
      final yamlType = _yamlString('model', 'type');
      if (yamlType == 'standard') return ModelType.standard;
      return SettingsConstants.defaultModelType;
    }

    return typeStr == 'standard' ? ModelType.standard : ModelType.int8;
  }

  /// 设置模型类型
  Future<void> setModelType(ModelType type) async {
    if (_prefs == null) return;

    final typeStr = type == ModelType.standard ? 'standard' : 'int8';
    await _prefs!.setString(SettingsConstants.keyModelType, typeStr);

    // 同步更新 YAML 配置文件
    await _updateYamlModelType(typeStr);

    debugPrint('SettingsService: 模型类型已设置为 $typeStr');
  }

  /// 更新 YAML 文件中已有的 `model.type` 和 `model.zipformer.type`，不添加也不改别的键
  Future<void> _updateYamlModelType(String typeStr) async {
    try {
      final settingsFile = File(SettingsConstants.settingsFilePath);
      if (!settingsFile.existsSync()) return;

      final content = settingsFile.readAsStringSync();
      final root = loadYamlNode(content);
      final model = root is YamlMap ? root.nodes['model'] : null;
      final zipformer = model is YamlMap ? model.nodes['zipformer'] : null;
      final nodes = [
        if (model is YamlMap) model.nodes['type'],
        if (zipformer is YamlMap) zipformer.nodes['type'],
      ].whereType<YamlScalar>().where((node) => node.value != null).toList()
        // 从后往前改，前面的位置不变
        ..sort((a, b) => b.span.start.offset - a.span.start.offset);
      if (nodes.isEmpty) return;
      var updated = content;
      for (final node in nodes) {
        updated = updated.replaceRange(
            node.span.start.offset, node.span.end.offset, typeStr);
      }
      settingsFile.writeAsStringSync(updated);
      await _loadYamlConfig();
      debugPrint('SettingsService: YAML 配置文件已更新');
    } catch (e) {
      debugPrint('SettingsService: 更新 YAML 配置文件失败: ${e.runtimeType}');
    }
  }

  /// 切换模型类型并触发回调
  Future<bool> switchModelType(ModelType newType) async {
    if (modelType == newType) return true;

    try {
      // 1. 先保存配置 (确保回调读取到新值)
      await setModelType(newType);

      // 2. 调用切换回调
      if (onModelSwitch != null) {
        await onModelSwitch!(newType);
      }

      debugPrint('SettingsService: 模型切换成功: $newType');
      return true;
    } catch (e) {
      debugPrint('SettingsService: 模型切换失败: $e');
      return false;
    }
  }

  // ===== Story 2-7: 引擎类型 =====

  /// 获取当前引擎类型
  EngineType get engineType =>
      savedEngineType ??
      _newInstallEngine ??
      (_prefs == null
          ? SettingsConstants.defaultEngineType
          : _unsavedOrder.first);

  static String _engineName(EngineType type) =>
      type == EngineType.qwen3Asr ? 'qwen3_asr' : type.name;

  /// 保存过的引擎，SharedPreferences 优先于 YAML；没有保存或写法无效时为 null。
  /// 新安装时模板写入的默认引擎不是用户选的，也为 null
  EngineType? get savedEngineType {
    if (_prefs == null) return null;
    final model = _yamlConfig?['model'];
    final yaml = model is Map ? model['engine'] : null;
    if (_isTemplateEngine) return null;
    return _parseEngine(
        _prefs!.getString(SettingsConstants.keyEngineType) ?? yaml);
  }

  static EngineType? _parseEngine(Object? name) {
    final parsed = EngineType.values
        .where((e) => e.name == name || _engineName(e) == name);
    return parsed.isEmpty ? null : parsed.first;
  }

  /// 设置引擎类型
  Future<void> setEngineType(EngineType type) async {
    if (_prefs == null) return;

    final typeStr = _engineName(type);
    // 先持久化文件，失败时不改变运行期选择。
    await _updateYamlEngineType(typeStr);
    if (!await _prefs!.setString(SettingsConstants.keyEngineType, typeStr)) {
      throw StateError("无法保存引擎选择");
    }
    await _prefs!.setString(SettingsConstants.keyYamlEngine, typeStr);
    await _prefs!.remove(SettingsConstants.keyUnsavedEngine);

    debugPrint('SettingsService: 引擎类型已设置为 $typeStr');
  }

  /// 更新 YAML 文件中的引擎类型
  Future<void> _updateYamlEngineType(String typeStr) async {
    final file = File(SettingsConstants.settingsFilePath);
    if (!file.existsSync()) return;
    try {
      await DeepSeekSettingsStore.saveEngine(file, typeStr);
    } on FormatException {
      _configInvalid = true;
      rethrow;
    }
    await _loadYamlConfig();
  }

  /// 最近一次切换引擎失败是因为配置文件格式有误，文件没有改动
  bool get configInvalid => _configInvalid;
  bool _configInvalid = false;

  /// 切换引擎类型并触发回调 (AC5: 需销毁并重建 Pipeline)
  Future<bool> switchEngineType(EngineType newType) async {
    _configInvalid = false;
    if (actualEngineType == newType && newType != EngineType.deepseek) {
      if (savedEngineType == newType) return true;
      // 正在用的是回退或默认得到的引擎：只保存这次选择，不重建
      try {
        await setEngineType(newType);
        return true;
      } catch (e) {
        debugPrint('SettingsService: 保存引擎选择失败: ${e.runtimeType}');
        return false;
      }
    }
    final previous = savedEngineType ?? actualEngineType;

    try {
      // 1. 先保存配置 (确保回调读取到新值)
      await setEngineType(newType);

      // 2. 调用切换回调 (由 main.dart 注入，负责销毁旧 Pipeline 并创建新 Pipeline)
      if (onEngineSwitch != null) {
        await onEngineSwitch!(newType);
      }

      debugPrint('SettingsService: 引擎切换成功: $newType');
      return true;
    } catch (e) {
      try {
        await setEngineType(previous);
      } catch (_) {}
      debugPrint('SettingsService: 引擎切换失败');
      return false;
    }
  }

  String get deepseekApiKey {
    final model = _yamlConfig?['model'];
    final config = model is Map ? model['deepseek'] : null;
    final key = config is Map ? config['api_key'] : null;
    if (key is String && key.trim().isNotEmpty) return key.trim();
    return Platform.environment['DEEPSEEK_API_KEY']?.trim() ?? '';
  }

  bool get hasDeepSeekConfig => deepseekApiKey.isNotEmpty;
  bool get deepseekKeyFromEnvironment {
    final model = _yamlConfig?['model'];
    final config = model is Map ? model['deepseek'] : null;
    final key = config is Map ? config['api_key'] : null;
    return !(key is String && key.trim().isNotEmpty) && hasDeepSeekConfig;
  }

  Future<void> saveDeepSeekApiKey(String key) async {
    await DeepSeekSettingsStore.save(
        File(SettingsConstants.settingsFilePath), key);
    await _loadYamlConfig();
  }

  /// 保存润色设置并立即生效：重新加载配置会清掉缓存的 TextPostProcessor，
  /// 润色服务的取值函数每次都读取 SettingsService，因此下一次调用即读到新值。
  Future<void> savePolishSettings(
      {String? model, String? translateTo, bool? autoPunctuation}) async {
    await PolishSettingsStore.save(File(SettingsConstants.settingsFilePath),
        model: model,
        translateTo: translateTo,
        autoPunctuation: autoPunctuation);
    await _loadYamlConfig();
    if (autoPunctuation == true) onAutoPunctuationEnabled?.call();
  }

  Map get _qwen3AsrSettings {
    final model = _yamlConfig?['model'];
    final settings = model is Map ? model['qwen3_asr'] : null;
    return settings is Map ? settings : const {};
  }

  /// Qwen3-ASR 参数无效时使用安全默认值。
  int get qwen3AsrNumThreads {
    final value = _qwen3AsrSettings['num_threads'];
    return value is int && value > 0 && value <= 256 ? value : 2;
  }

  int get qwen3AsrMaxNewTokens {
    final value = _qwen3AsrSettings['max_new_tokens'];
    return value is int && value > 0 && value <= 512 ? value : 128;
  }

  String get qwen3AsrHotwords {
    final value = _qwen3AsrSettings['hotwords'];
    return value is String ? value : '';
  }

  String? get qwen3AsrCustomUrl {
    final value = _qwen3AsrSettings['custom_url'];
    return value is String && value.isNotEmpty ? value : null;
  }

  // ===== SenseVoice 配置 =====

  /// 获取 SenseVoice use_itn 配置
  bool get senseVoiceUseItn {
    final value = _yamlValue(['model', 'sensevoice', 'use_itn']);
    if (value is bool) return value;
    return SettingsConstants.defaultSenseVoiceUseItn;
  }

  // ===== 文本后处理 (自动纠错) =====

  /// 识别文本后处理器，读取 settings.yaml 的 `text:` 节
  ///
  /// 未初始化或未配置时使用默认规则 (默认开启自动纠错)。
  TextPostProcessor get textPostProcessor {
    final text = _yamlConfig?['text'];
    return _textPostProcessor ??= TextPostProcessor.fromConfig(
        text is Map<String, dynamic> ? text : null);
  }

  /// Zipformer 自动补标点开关，读取 `text.auto_punctuation`，默认开启
  bool get autoPunctuation {
    final text = _yamlConfig?['text'];
    final value = text is Map ? text['auto_punctuation'] : null;
    return value is bool ? value : true;
  }

  Map get _polishSettings {
    final value = _yamlConfig?['polish'];
    return value is Map ? value : const {};
  }

  PolishModel get polishModel {
    final value = _polishSettings['model'];
    return PolishModel.fromConfig(value is String ? value : null);
  }

  String? get polishCustomModelPath {
    final value = _polishSettings['model_path'];
    return value is String && value.trim().isNotEmpty ? value.trim() : null;
  }

  String get translateTarget {
    final value = _polishSettings['translate_to'];
    return value is String && value.trim().isNotEmpty
        ? value.trim()
        : 'English';
  }

  int get polishThreads {
    final value = _polishSettings['threads'];
    if (value is int && value >= 1 && value <= 64) return value;
    return (Platform.numberOfProcessors ~/ 2).clamp(2, 8);
  }

  Duration get polishIdleExit {
    final value = _polishSettings['idle_exit_minutes'];
    return Duration(
        minutes: value is int && value >= 1 && value <= 1440 ? value : 10);
  }

  Duration get polishTimeout {
    final value = _polishSettings['timeout_seconds'];
    return Duration(
        seconds: value is int && value >= 3 && value <= 120 ? value : 20);
  }

  int get polishMaxChars {
    final value = _polishSettings['max_chars'];
    return value is int && value > 0 ? value : 500;
  }

  /// 获取 SenseVoice language 配置
  String get senseVoiceLanguage {
    final value = _yamlString('model', 'sensevoice', 'language');
    if (value != null && value.isNotEmpty) return value;
    return SettingsConstants.defaultSenseVoiceLanguage;
  }

  // ===== 自定义下载 URL =====

  /// 获取 Zipformer 自定义模型下载 URL (从 YAML 读取)
  String? get zipformerCustomUrl {
    final url = _yamlString('model', 'zipformer', 'custom_url');
    if (url == null || url.isEmpty) return null;
    return url;
  }

  /// 获取 SenseVoice 自定义模型下载 URL (从 YAML 读取)
  String? get senseVoiceCustomUrl {
    final url = _yamlString('model', 'sensevoice', 'custom_url');
    if (url == null || url.isEmpty) return null;
    return url;
  }

  /// 获取当前引擎的自定义模型下载 URL
  String? get customModelUrl {
    if (engineType == EngineType.qwen3Asr) return qwen3AsrCustomUrl;
    if (engineType == EngineType.sensevoice) {
      return senseVoiceCustomUrl;
    }
    return zipformerCustomUrl;
  }

  /// [已废弃] 旧版自定义下载 URL，为了兼容保留
  /// 使用 [zipformerCustomUrl] 或 [senseVoiceCustomUrl] 替代
  @Deprecated('Use zipformerCustomUrl or senseVoiceCustomUrl instead')
  String? get legacyCustomModelUrl {
    final url = _yamlString('model', 'custom_url');
    if (url == null || url.isEmpty) return null;
    return url;
  }

  // ===== 配置目录操作 =====

  // ===== Story 3-9: 音频输入设备 =====

  /// 获取配置的音频输入设备名称
  /// 返回 "default" 或设备名称
  String get audioInputDevice {
    // 优先从 YAML 读取
    final yamlDevice = _yamlString('audio', 'input_device');
    if (yamlDevice != null && yamlDevice.isNotEmpty) {
      return yamlDevice;
    }
    return SettingsConstants.defaultAudioInputDevice;
  }

  /// 设置音频输入设备 (Story 3-9: AC6, AC7, AC12)
  /// [deviceName] 设备名称或 "default"
  Future<void> setAudioInputDevice(String deviceName) async {
    await _updateYamlAudioInputDevice(deviceName);
    debugPrint('SettingsService: 音频输入设备已设置为 $deviceName');
  }

  /// 更新 YAML 文件中的音频输入设备
  Future<void> _updateYamlAudioInputDevice(String deviceName) async {
    try {
      final settingsFile = File(SettingsConstants.settingsFilePath);
      if (!settingsFile.existsSync()) return;

      final content = settingsFile.readAsStringSync();
      final updated = PolishSettingsStore.setKey(
          content, 'audio', 'input_device', deviceName);
      // 设备名可能含有冒号、引号等，写入之前确认读得回来
      if (loadYaml(updated)['audio']['input_device'] != deviceName) {
        throw const FormatException('Invalid updated settings');
      }
      if (content != updated) {
        await PolishSettingsStore.replaceFile(settingsFile, updated);
        debugPrint('SettingsService: YAML 音频设备配置已更新');
      }
      await _loadYamlConfig();
    } catch (e) {
      debugPrint('SettingsService: 更新 YAML 音频设备配置失败: ${e.runtimeType}');
    }
  }
}
