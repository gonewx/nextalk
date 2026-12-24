import 'dart:convert';
import 'dart:io';
import 'package:yaml/yaml.dart';

/// 在 YAML 中原地修改润色相关键（`polish.model`、`polish.translate_to`、
/// `text.auto_punctuation`），保留其余配置与注释。
class PolishSettingsStore {
  static String update(String source,
      {String? model, String? translateTo, bool? autoPunctuation}) {
    if (model != null && model != '2b' && model != '0.8b') {
      throw const FormatException('Invalid polish model');
    }
    final target = translateTo?.trim();
    if (target != null &&
        (target.isEmpty || target.contains('\n') || target.contains('\r'))) {
      throw const FormatException('Invalid translate target');
    }
    final edits = <(String, String, Object)>[
      if (model != null) ('polish', 'model', model),
      if (target != null) ('polish', 'translate_to', target),
      if (autoPunctuation != null)
        ('text', 'auto_punctuation', autoPunctuation),
    ];
    var updated = source;
    for (final (section, key, value) in edits) {
      updated = setKey(updated, section, key, value);
    }
    // 先验证再覆盖文件：拒绝重复键、无效结构或丢失更新的结果。
    final checked = loadYaml(updated);
    if (checked is! YamlMap) {
      throw const FormatException('Invalid updated settings');
    }
    for (final (section, key, value) in edits) {
      final node = checked[section];
      if (node is! YamlMap || node[key] != value) {
        throw const FormatException('Invalid updated settings');
      }
    }
    return updated;
  }

  /// 设置 [section] 下的 [key]，没有就加上；其余内容和注释不变
  static String setKey(
      String source, String section, String key, Object value) {
    final root = loadYamlNode(source);
    final encoded = jsonEncode(value);
    if (root is YamlScalar && root.value == null) {
      // 空文件或只有注释。
      final prefix = source.isEmpty || source.endsWith('\n') ? '' : '\n';
      return '$source$prefix$section:\n  $key: $encoded\n';
    }
    if (root is! YamlMap) {
      throw const FormatException('Settings must be a mapping');
    }
    final sectionNode = root.nodes[section];
    if (sectionNode == null) {
      if (root.style != CollectionStyle.BLOCK) {
        return _replaceNode(source, root,
            Map<String, dynamic>.from(root)..[section] = {key: value});
      }
      final prefix = source.isEmpty || source.endsWith('\n') ? '' : '\n';
      return '$source$prefix$section:\n  $key: $encoded\n';
    }
    if (sectionNode.value == null) {
      if (sectionNode.span.length > 0) {
        return _replaceNode(source, sectionNode, {key: value});
      }
      return _insertAfterColon(source, root, section, {key: value});
    }
    if (sectionNode is! YamlMap) {
      throw FormatException('$section must be a mapping');
    }
    return setIn(source, sectionNode, key, value);
  }

  static String _replaceNode(String source, YamlNode node, Object replacement) {
    final suffix = source.substring(node.span.end.offset);
    // block map 的 span 包含换行；替换后恢复与后继节点的行界
    final separator =
        node.span.text.endsWith('\n') && !suffix.startsWith('\n') ? '\n' : '';
    return source.replaceRange(node.span.start.offset, node.span.end.offset,
        '${jsonEncode(replacement)}$separator');
  }

  /// 隐式 null（`polish:` 后无值）的 span 不在冒号后，改为在冒号后插入
  static String _insertAfterColon(
      String source, YamlMap map, String name, Object added) {
    final keyNode =
        map.nodes.keys.cast<YamlNode>().firstWhere((k) => k.value == name);
    final colon = source.indexOf(':', keyNode.span.end.offset);
    return source.replaceRange(colon + 1, colon + 1, ' ${jsonEncode(added)}');
  }

  /// 设置 [sectionNode]（[source] 里的一段）中的 [key]
  static String setIn(
      String source, YamlMap sectionNode, String key, Object value) {
    final encoded = jsonEncode(value);
    final valueNode = sectionNode.nodes[key];
    if (valueNode is YamlScalar && valueNode.value != null) {
      return source.replaceRange(
          valueNode.span.start.offset, valueNode.span.end.offset, encoded);
    }
    if (valueNode != null &&
        valueNode.value == null &&
        sectionNode.style == CollectionStyle.BLOCK) {
      return valueNode.span.length > 0
          ? _replaceNode(source, valueNode, value)
          : _insertAfterColon(source, sectionNode, key, value);
    }
    if (sectionNode.style == CollectionStyle.BLOCK &&
        valueNode == null &&
        sectionNode.isNotEmpty) {
      final firstKey = sectionNode.nodes.keys.first as YamlNode;
      final indent = ' ' * firstKey.span.start.column;
      final text = source.substring(0, sectionNode.span.end.offset);
      final end = text.trimRight().length;
      return source.replaceRange(end, end, '\n$indent$key: $encoded');
    }
    return _replaceNode(source, sectionNode,
        Map<String, dynamic>.from(sectionNode)..[key] = value);
  }

  static Future<void> save(File file,
      {String? model, String? translateTo, bool? autoPunctuation}) async {
    final source = await file.exists() ? await file.readAsString() : '{}';
    final updated = update(source,
        model: model,
        translateTo: translateTo,
        autoPunctuation: autoPunctuation);
    await replaceFile(file, updated);
  }

  /// 换掉整个文件；中途失败时原来的内容不变
  static Future<void> replaceFile(File file, String updated) async {
    // 配置文件可能是指向别处的链接，换掉它指向的文件
    if (await file.exists()) file = File(await file.resolveSymbolicLinks());
    // 先在私有临时目录创建文件，再原子替换。
    final dir = await file.parent.createTemp('.polish-');
    try {
      final temp = File('${dir.path}/settings.yaml');
      await temp.writeAsString(updated, flush: true);
      final result = await Process.run('chmod', ['600', temp.path]);
      if (result.exitCode != 0) {
        throw const FileSystemException('Cannot protect settings file');
      }
      await temp.rename(file.path);
    } finally {
      await dir.delete(recursive: true);
    }
  }
}
