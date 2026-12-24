import 'dart:convert';
import 'dart:io';
import 'package:yaml/yaml.dart';
import 'polish_settings_store.dart';

/// 在 YAML 节点范围内修改配置，保留其余配置与注释。
class DeepSeekSettingsStore {
  static String update(String source, String apiKey) {
    final key = apiKey.trim();
    if (key.isEmpty || key.contains('\n') || key.contains('\r')) {
      throw const FormatException('Invalid API key');
    }
    final root = loadYamlNode(source);
    final model = root is YamlMap ? root.nodes['model'] : null;
    final deepseek = model is YamlMap ? model.nodes['deepseek'] : null;
    if (deepseek != null && deepseek.value != null && deepseek is! YamlMap) {
      throw const FormatException('deepseek must be a mapping');
    }
    final updated = deepseek is YamlMap
        ? PolishSettingsStore.setIn(source, deepseek, 'api_key', key)
        : PolishSettingsStore.setKey(
            source, 'model', 'deepseek', {'api_key': key});
    // 先验证再覆盖文件：拒绝重复键、无效结构或丢失密钥的更新。
    final checked = loadYaml(updated);
    if (checked is! YamlMap || checked['model']['deepseek']['api_key'] != key) {
      throw const FormatException('Invalid updated settings');
    }
    return updated;
  }

  static Future<void> saveEngine(File file, String engine) async {
    final source = await file.readAsString();
    final root = loadYamlNode(source);
    // 空文件或只有注释时 value 为 null
    if (root is! YamlMap && root.value != null) {
      throw const FormatException('Settings must be a mapping');
    }
    final model = root is YamlMap ? root.nodes['model'] : null;
    final engineNode = model is YamlMap ? model.nodes['engine'] : null;
    String updated;
    if (engineNode != null && engineNode.value != null) {
      updated = source.replaceRange(engineNode.span.start.offset,
          engineNode.span.end.offset, jsonEncode(engine));
    } else if (model == null || model.value == null || model is YamlMap) {
      updated = PolishSettingsStore.setKey(source, 'model', 'engine', engine);
    } else {
      final values = Map<String, dynamic>.from(root as YamlMap);
      values['model'] = {'engine': engine};
      updated = jsonEncode(values);
    }
    if (loadYaml(updated)['model']['engine'] != engine) {
      throw const FormatException('Invalid updated settings');
    }
    await PolishSettingsStore.replaceFile(file, updated);
  }

  static Future<void> save(File file, String apiKey) async {
    final source = await file.exists() ? await file.readAsString() : '{}';
    final updated = update(source, apiKey);
    await PolishSettingsStore.replaceFile(file, updated);
  }
}
