import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/wayland_clipboard.dart';

const _plain = '<p style=" margin-top:0px; margin-bottom:0px; margin-left:0px; '
    'margin-right:0px; -qt-block-indent:0; text-indent:0px;">';

String _qt(String body) =>
    '<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.0//EN" "http://www.w3.org/TR/REC-html40/strict.dtd">\n'
    '<html><head><meta name="qrichtext" content="1" /><meta charset="utf-8" /><style type="text/css">\n'
    'p, li { white-space: pre-wrap; }\n</style></head><body>\n$body</body></html>';

/// 用假的 wl-paste 和输入工具检查哪些剪贴板可以借用
void main() {
  late Directory dir;
  late WaylandClipboard clipboard;

  File script(String name, String body) {
    final file = File('${dir.path}/$name')
      ..writeAsStringSync('#!/bin/sh\n$body\n');
    Process.runSync('chmod', ['755', file.path]);
    return file;
  }

  Future<bool> borrow(Map<String, List<int>> offers) async {
    final data = Directory('${dir.path}/offers')..createSync();
    final names = offers.keys.toList();
    File('${data.path}/types').writeAsStringSync('${names.join('\n')}\n');
    final cases = StringBuffer();
    for (final (i, name) in names.indexed) {
      File('${data.path}/$i').writeAsBytesSync(offers[name]!);
      cases.writeln("'$name') exec cat '${data.path}/$i';;");
    }
    final paste = script('wl-paste', '''
[ "\$1" = --list-types ] && exec cat '${data.path}/types'
case "\$3" in
$cases
esac
exit 1''');
    final helper = script('helper', 'cat >/dev/null; echo ready; exec sleep 5');
    clipboard = WaylandClipboard(paste: paste.path, copy: '/bin/true');
    final ok = await clipboard.begin(helper.path, '临时');
    await clipboard.end();
    return ok;
  }

  final text = {'text/plain;charset=utf-8': utf8.encode('纯文本')};

  setUp(() => dir = Directory.systemTemp.createTempSync('nt-wl-clip'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('Klipper 填回的纯文本可以借用', () async {
    expect(
        await borrow({...text, 'application/x-kde-onlyReplaceEmpty': []}),
        isTrue);
  });

  test('GTK 3 文本框：没有样式时可以借用，有样式时保护', () async {
    List<int> rich(String tags, String body) => [
          ...'GTKTEXTBUFFERCONTENTS-0001'.codeUnits,
          0, 0, 0, 0xf7, // 二进制长度，不是合法的 UTF-8
          ...'<text_view_markup>\n <tags>\n$tags </tags>\n<text>$body</text>\n</text_view_markup>\n'
              .codeUnits
        ];
    const type = 'application/x-gtk-text-buffer-rich-text';
    expect(await borrow({...text, type: rich('', 'a &lt;tag &gt;')}), isTrue);
    expect(
        await borrow({
          ...text,
          type: rich('  <tag name="b" priority="0">\n  </tag>\n',
              '<apply_tag name="b">a</apply_tag>')
        }),
        isFalse);
  });

  test('Qt 纯文本框可以借用，真正的富文本仍然保护', () async {
    Future<bool> qt(String html) => borrow({
          'text/html': html.codeUnits,
          'text/markdown': 'a'.codeUnits,
          'application/vnd.oasis.opendocument.text': [0x50, 0x4b, 0xff],
          ...text,
        });
    expect(
        await qt(_qt('$_plain<!--StartFragment-->a &lt;b&gt;</p>\n'
            '${_plain.replaceFirst('" margin', '"-qt-paragraph-type:empty; margin')}<br /></p>\n'
            '${_plain}b<!--EndFragment--></p>')),
        isTrue);
    expect(await qt(_qt('${_plain}a<span style=" font-weight:600;">b</span></p>')),
        isFalse);
    expect(
        await qt(_qt('${_plain.replaceFirst('margin-top:0px', 'margin-top:12px')}a</p>')),
        isFalse);
    expect(await qt('<html><body>a</body></html>'), isFalse,
        reason: '其他程序的 HTML 一律当作富文本');
  });

  test('只有 HTML、图片或未知格式时不借用', () async {
    expect(await borrow({'text/html': _qt('${_plain}a</p>').codeUnits}),
        isFalse);
    expect(await borrow({...text, 'image/png': [1]}), isFalse);
    expect(await borrow({...text, 'text/markdown': [97]}), isFalse);
  });
}
