import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/polish/polish_output_guard.dart';
import 'package:voice_capsule/services/polish/polish_prompts.dart';

void main() {
  group('polishMessages', () {
    test('示例和原文都包在同样的格式里，示例里有问句和英文', () {
      final m = polishMessages('一加一等于几');
      expect(m.first['role'], 'system');
      final users = m.where((x) => x['role'] == 'user').toList();
      for (final u in users) {
        expect(u['content'], matches(RegExp(r'^[^<]+\n<原文>[^<]+</原文>$')));
      }
      expect(m.last['content'], endsWith('<原文>一加一等于几</原文>'));
      for (var i = 1; i < m.length; i++) {
        expect(m[i]['role'], i.isOdd ? 'user' : 'assistant');
      }
      final answers =
          m.where((x) => x['role'] == 'assistant').map((x) => x['content']!);
      expect(answers.any((a) => a.endsWith('？')), isTrue);
      expect(answers.any((a) => RegExp(r'^[ -~]+$').hasMatch(a)), isTrue);
    });
  });

  group('translateMessages', () {
    test('包含目标语言，原文包在固定格式里', () {
      final m = translateMessages('你是谁？', 'English');
      expect(m.length, 2);
      expect(m.first['content'], contains('翻译成English'));
      expect(m.last['content'], endsWith('<原文>你是谁？</原文>'));
      expect(m.last['content'], contains('English'));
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
    test('把包原文的标记也输出来 -> protocol', () {
      expect(checkPolishOutput('abc', '<原文>abc</原文>', isTranslation: true),
          PolishRejectReason.protocol);
      expect(checkPolishOutput('abc', 'abc</原文>', isTranslation: false),
          PolishRejectReason.protocol);
      // 原文自己带着的不算
      expect(checkPolishOutput('a<原文>', 'a<原文>', isTranslation: false), isNull);
    });
    test('只译了一小部分 -> tooShort', () {
      const long = '我们这次更新主要解决了三个问题，第一是录音时间长的时候文字会越来越慢，第二是在设置里更换麦克风以后需要重启才能生效，第三是自动粘贴有时候会把旧的剪贴板内容粘贴进去。如果你在使用过程中还遇到别的问题，请把日志发给我们，我们会尽快处理。';
      const english =
          'We should move the deadline to Friday because the vendor has not delivered the new hardware yet, and the team needs at least two days to test everything.';
      String? check(String input, String output) =>
          checkPolishOutput(input, output, isTranslation: true)?.name;
      for (final part in [
        'This update solves three problems.',
        'Это обновление решает три проблемы.',
        '今回の更新の内容です。',
        '세 가지 문제를 해결했습니다.',
      ]) {
        expect(check(long, part), 'tooShort', reason: part);
      }
      expect(check(english, '我們應該延期。'), 'tooShort');
      // 本机模型实际给出的译文长度：英 344、日 167、韩 178、俄 360，英译繁 44
      expect(check(long, 'a' * 344), isNull);
      expect(check(long, 'あ' * 167), isNull);
      expect(check(long, '이' * 178), isNull);
      expect(check(long, 'я' * 360), isNull);
      expect(check(english, '譯' * 44), isNull);
      // 短句的比例差别大，不判断
      expect(check('Thank you very much for your help.', '감사합니다.'), isNull);
      expect(check('好的，收到。', 'OK.'), isNull);
      // 润色本来就会删掉口头禅
      expect(checkPolishOutput(long, '好。', isTranslation: false), isNull);
    });
    test('润色过长 -> tooLong', () {
      expect(checkPolishOutput('abcdefghij', 'a' * 36, isTranslation: false),
          PolishRejectReason.tooLong);
      expect(checkPolishOutput('abcdefghij', 'a' * 35, isTranslation: false),
          isNull);
    });
    test('翻译允许 8 倍长度', () {
      expect(checkPolishOutput('abcdefghij', 'a' * 30, isTranslation: false),
          isNull);
      expect(checkPolishOutput('abcdefghij', 'a' * 120, isTranslation: true),
          isNull);
      expect(checkPolishOutput('abcdefghij', 'a' * 121, isTranslation: true),
          PolishRejectReason.tooLong);
    });
  });
}
