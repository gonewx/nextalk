import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';
import 'package:voice_capsule/services/polish_settings_store.dart';

void main() {
  test('修改 translate_to 保留其他节和注释', () {
    const source = '# 顶部注释\nmodel:\n  engine: zipformer # 引擎\n'
        'polish:\n  # 目标语言\n  model: 0.8b\n  translate_to: English\n  threads: 4\n'
        'text:\n  auto_punctuation: true\n';
    final updated = PolishSettingsStore.update(source, translateTo: '日本語');
    final data = loadYaml(updated);
    expect(data['polish']['translate_to'], '日本語');
    expect(data['polish']['model'], '0.8b');
    expect(data['polish']['threads'], 4);
    expect(data['model']['engine'], 'zipformer');
    expect(updated, contains('# 顶部注释'));
    expect(updated, contains('# 引擎'));
    expect(updated, contains('# 目标语言'));
    expect(updated, source.replaceFirst('English', '"日本語"'));
  });

  test('polish 节不存在时新建，其他内容不变', () {
    const source =
        'model:\n  engine: zipformer\ntext:\n  auto_punctuation: true\n';
    final updated =
        PolishSettingsStore.update(source, model: '2b', translateTo: 'Français');
    final data = loadYaml(updated);
    expect(data['polish']['model'], '2b');
    expect(data['polish']['translate_to'], 'Français');
    expect(data['model']['engine'], 'zipformer');
    expect(updated, startsWith(source));
  });

  test('polish 节已有但缺键时在节内追加并保留注释', () {
    const source = 'polish:\n  threads: 4 # 线程\nmodel:\n  engine: x\n';
    final updated = PolishSettingsStore.update(source, translateTo: 'Deutsch');
    final data = loadYaml(updated);
    expect(data['polish']['threads'], 4);
    expect(data['polish']['translate_to'], 'Deutsch');
    expect(data['model']['engine'], 'x');
    expect(updated, contains('# 线程'));
  });

  test('修改 text.auto_punctuation', () {
    final updated = PolishSettingsStore.update(
        'text:\n  enabled: true # keep\n  auto_punctuation: true\n',
        autoPunctuation: false);
    final data = loadYaml(updated);
    expect(data['text']['auto_punctuation'], false);
    expect(data['text']['enabled'], true);
    expect(updated, contains('# keep'));
    final created =
        PolishSettingsStore.update('model: {}\n', autoPunctuation: false);
    expect(loadYaml(created)['text']['auto_punctuation'], false);
  });

  for (final source in [
    '{}',
    '',
    '# only comment\n',
    'polish:\nmodel: {a: 1}\n',
    'polish: {model: 2b}\n',
    '{model: {a: 1}}'
  ]) {
    test('各种形态可写入: ${source.replaceAll('\n', '\\n')}', () {
      final updated = PolishSettingsStore.update(source,
          model: '0.8b', translateTo: '한국어', autoPunctuation: false);
      final data = loadYaml(updated);
      expect(data['polish']['model'], '0.8b');
      expect(data['polish']['translate_to'], '한국어');
      expect(data['text']['auto_punctuation'], false);
    });
  }

  test('非法 YAML 抛 FormatException', () {
    expect(() => PolishSettingsStore.update('a: [1, 2\n', translateTo: 'x'),
        throwsFormatException);
    expect(() => PolishSettingsStore.update('- a\n- b\n', translateTo: 'x'),
        throwsFormatException);
    expect(() => PolishSettingsStore.update('polish: 3\n', translateTo: 'x'),
        throwsFormatException);
  });

  test('非法取值被拒绝', () {
    expect(() => PolishSettingsStore.update('{}', model: '7b'),
        throwsFormatException);
    expect(() => PolishSettingsStore.update('{}', translateTo: ' '),
        throwsFormatException);
    expect(() => PolishSettingsStore.update('{}', translateTo: 'a\nb'),
        throwsFormatException);
  });

  test('save 原子写入', () async {
    final dir = await Directory.systemTemp.createTemp('polish-store-test');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/settings.yaml');
    await file.writeAsString('text:\n  auto_punctuation: true\n');
    await PolishSettingsStore.save(file, translateTo: 'Español');
    final data = loadYaml(await file.readAsString());
    expect(data['polish']['translate_to'], 'Español');
    expect(data['text']['auto_punctuation'], true);
    expect(dir.listSync().length, 1);
  });
}
