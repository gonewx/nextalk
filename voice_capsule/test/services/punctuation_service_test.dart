import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/services/punctuation_service.dart';
import 'package:voice_capsule/services/settings_service.dart';

class FakePunctuator implements Punctuator {
  @override
  String addPunct(String text) => '$text。';
}

class FixedPunctuator implements Punctuator {
  final String output;
  FixedPunctuator(this.output);
  @override
  String addPunct(String text) => output;
}

class ThrowingPunctuator implements Punctuator {
  @override
  String addPunct(String text) => throw StateError('boom');
}

void main() {
  group('applyPunctuation', () {
    test('非 Zipformer 引擎原样返回', () {
      expect(
          applyPunctuation('你好',
              punctuator: FakePunctuator(), enabled: true, isZipformer: false),
          '你好');
    });
    test('开关关闭时原样返回', () {
      expect(
          applyPunctuation('你好',
              punctuator: FakePunctuator(), enabled: false, isZipformer: true),
          '你好');
    });
    test('标点器为空时原样返回', () {
      expect(
          applyPunctuation('你好',
              punctuator: null, enabled: true, isZipformer: true),
          '你好');
    });
    test('三个条件都满足时补标点', () {
      expect(
          applyPunctuation('你好',
              punctuator: FakePunctuator(), enabled: true, isZipformer: true),
          '你好。');
    });
    test('纯英文结果的全角标点转半角并补空格', () {
      expect(
          applyPunctuation('hello how are you today i am fine',
              punctuator: FixedPunctuator('hello，how are you today？i am fine。'),
              enabled: true,
              isZipformer: true),
          'hello, how are you today? i am fine.');
    });
    test('含中文的结果保持模型输出', () {
      expect(
          applyPunctuation('我们用python写代码',
              punctuator: FixedPunctuator('我们用 python 写代码，hello，world。'),
              enabled: true,
              isZipformer: true),
          '我们用 python 写代码，hello，world。');
    });
    test('addPunct 抛异常时返回原文', () {
      expect(
          applyPunctuation('你好',
              punctuator: ThrowingPunctuator(),
              enabled: true,
              isZipformer: true),
          '你好');
    });
  });

  test('SettingsService.autoPunctuation 默认 true，可由 text.auto_punctuation 关闭',
      () async {
    final dir = Directory.systemTemp.createTempSync('nextalk_punct_settings_');
    final file = File('${dir.path}/settings.yaml');
    final settings = SettingsService.instance;
    try {
      await IOOverrides.runZoned(() async {
        file.writeAsStringSync('model:\n  engine: zipformer\n');
        await settings.reload();
        expect(settings.autoPunctuation, isTrue);
        file.writeAsStringSync('text:\n  auto_punctuation: false\n');
        await settings.reload();
        expect(settings.autoPunctuation, isFalse);
        file.writeAsStringSync('text:\n  auto_punctuation: wrong\n');
        await settings.reload();
        expect(settings.autoPunctuation, isTrue);
      },
          createFile: (path) => Zone.root.run(() => File(
              path == SettingsConstants.settingsFilePath ? file.path : path)));
    } finally {
      await settings.reload();
      dir.deleteSync(recursive: true);
    }
  });
}
