import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/polish/polish_output_guard.dart';
import 'package:voice_capsule/services/polish/polish_prompts.dart';

void main() {
  group('polishMessages', () {
    test('system + 4 个示例对 + 最后的 user', () {
      final m = polishMessages('x');
      expect(m.length, 10);
      expect(m.first['role'], 'system');
      expect(m.last, {'role': 'user', 'content': 'x'});
      for (var i = 1; i < 9; i++) {
        expect(m[i]['role'], i.isOdd ? 'user' : 'assistant');
      }
    });
  });

  group('translateMessages', () {
    test('system 包含目标语言且无示例', () {
      final m = translateMessages('x', 'English');
      expect(m.length, 2);
      expect(m.first['role'], 'system');
      expect(m.first['content'], contains('翻译成English'));
      expect(m.last, {'role': 'user', 'content': 'x'});
    });
  });

  group('checkPolishOutput', () {
    test('空白输出 -> empty', () {
      expect(checkPolishOutput('abc', '  \n', isTranslation: false),
          PolishRejectReason.empty);
    });
    test('含 think 标签 -> protocol', () {
      expect(checkPolishOutput('abc', '<think>x', isTranslation: false),
          PolishRejectReason.protocol);
      expect(checkPolishOutput('abc', 'a</think>', isTranslation: true),
          PolishRejectReason.protocol);
    });
    test('润色过长 -> tooLong', () {
      expect(checkPolishOutput('abcdefghij', 'a' * 36, isTranslation: false),
          PolishRejectReason.tooLong);
      expect(checkPolishOutput('abcdefghij', 'a' * 35, isTranslation: false),
          isNull);
    });
    test('翻译允许 3 倍长度', () {
      expect(checkPolishOutput('abcdefghij', 'a' * 30, isTranslation: false),
          isNull);
      expect(checkPolishOutput('abcdefghij', 'a' * 80, isTranslation: true),
          isNull);
      expect(checkPolishOutput('abcdefghij', 'a' * 81, isTranslation: true),
          PolishRejectReason.tooLong);
    });
  });
}
