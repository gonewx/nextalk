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
