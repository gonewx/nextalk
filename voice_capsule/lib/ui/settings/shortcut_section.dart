import 'dart:async';
import 'package:flutter/material.dart';
import '../../services/hotkey_service.dart';
import '../../utils/clipboard_helper.dart';
import 'settings_group.dart';

/// 三个快捷键放在一起：要手动绑定时给出命令，桌面自动注册时给出默认按键。
class ShortcutSection extends StatefulWidget {
  const ShortcutSection({super.key, required this.isZh, required this.mode});
  final bool isZh;
  final HotkeyMode mode;

  @override
  State<ShortcutSection> createState() => _ShortcutSectionState();
}

class _ShortcutSectionState extends State<ShortcutSection> {
  String? _copied;
  Timer? _reset;

  String tr(String zh, String en) => widget.isZh ? zh : en;

  @override
  void dispose() {
    _reset?.cancel();
    super.dispose();
  }

  Future<void> _copy(String command) async {
    if (!await ClipboardHelper.copyText(command) || !mounted) return;
    _reset?.cancel();
    setState(() => _copied = command);
    _reset = Timer(
        const Duration(seconds: 2), () => setState(() => _copied = null));
  }

  @override
  Widget build(BuildContext context) {
    final portal = widget.mode == HotkeyMode.portal;
    final rows = [
      (tr('普通录音', 'Record'), 'nextalk-toggle', 'Super+Z'),
      (tr('润色', 'Polish'), 'nextalk-toggle polish', 'Super+Shift+Z'),
      (
        tr('翻译', 'Translate'),
        'nextalk-toggle translate',
        tr('未绑定', 'Not bound')
      ),
    ];
    return SettingsGroup(
        title: tr('快捷键', 'Shortcuts'),
        description: portal
            ? tr('桌面已自动注册，下面是默认按键，可以在系统的快捷键设置里修改。',
                'Registered by your desktop. These are the default keys; change them in the system shortcut settings.')
            : tr('在系统的键盘快捷键设置里，为每条命令绑定一个按键。',
                'In the system keyboard shortcut settings, bind one key to each command.'),
        children: [
          for (final (name, command, keys) in rows)
            portal
                ? SettingsRow(
                    title: name, compactControl: true, control: Text(keys))
                : SettingsRow(
                    title: name,
                    note: Text(command,
                        style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 13,
                            color: Colors.white)),
                    compactControl: true,
                    control: TextButton.icon(
                        key: ValueKey('copy-$command'),
                        onPressed: () => _copy(command),
                        icon: Icon(
                            _copied == command ? Icons.check : Icons.copy,
                            size: 16),
                        label: Text(_copied == command
                            ? tr('已复制', 'Copied')
                            : tr('复制', 'Copy')))),
        ]);
  }
}
