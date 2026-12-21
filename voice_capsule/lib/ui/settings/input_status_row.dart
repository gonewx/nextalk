import 'dart:io';

import 'package:flutter/material.dart';

import '../../services/settings_service.dart';
import '../../services/text_injection_service.dart';
import 'settings_group.dart';

/// 区分探测到的可用能力与上一次真正走过的后端。仅在打开和刷新时探测。
class InputStatusRow extends StatefulWidget {
  const InputStatusRow(
      {super.key,
      required this.isZh,
      required this.mode,
      required this.authorized,
      required this.probe});
  final bool isZh;
  final InjectionMode mode;
  final bool authorized;
  final Future<Map<String, Object>> Function() probe;

  @override
  State<InputStatusRow> createState() => _InputStatusRowState();
}

class _InputStatusRowState extends State<InputStatusRow> {
  late Future<Map<String, Object>> _status = widget.probe();
  String tr(String zh, String en) => widget.isZh ? zh : en;

  String describe(Map<String, Object> data) {
    final mode = widget.mode;
    final native = mode == InjectionMode.auto || mode == InjectionMode.native;
    final wayland = data['session'] == 'Wayland';
    if (native && data['fcitxStatus'] == 'listening') {
      return tr('Fcitx5 插件正在监听', 'Fcitx5 plugin is listening');
    }
    if (native && data['gnomeExtension'] == true) {
      return tr('GNOME 扩展可用', 'GNOME extension available');
    }
    final lines = <String>[];
    if (native) {
      lines.add(switch (data['fcitxStatus']) {
        'stale' =>
          tr('Fcitx5 套接字无监听，请重启输入法。', 'Stale Fcitx5 socket. Restart Fcitx5.'),
        'unknown' => tr('无法检查 Fcitx5 监听状态。', 'Cannot check Fcitx5 listener.'),
        _ => tr('未检测到 Fcitx5 插件。', 'Fcitx5 plugin not detected.'),
      });
      if (data['desktop'].toString().toLowerCase() == 'gnome') {
        lines.add(tr('GNOME 扩展未连接。', 'GNOME extension not connected.'));
      }
    }
    lines.add(switch (mode) {
      InjectionMode.native =>
        tr('当前模式不自动粘贴。', 'Native mode excludes automatic paste.'),
      InjectionMode.unicode when wayland =>
        tr('逐字输入仅适用于 X11。', 'Direct typing requires X11.'),
      _ when data['inputHelper'] != true =>
        tr('缺少输入辅助程序。', 'Input helper missing.'),
      InjectionMode.unicode =>
        tr('X11 逐字输入（限短文本）。', 'X11 typing for short text.'),
      _ when !wayland && data['xtest'] == true => 'X11 · XTest',
      _ when wayland && widget.authorized =>
        tr('Portal 键盘已授权。', 'Portal keyboard authorized.'),
      _ when data['wtypeCandidate'] == true =>
        tr('可尝试虚拟键盘。', 'Virtual keyboard available to try.'),
      _ when wayland && data['remoteDesktopKeyboard'] == true => tr(
          '如需自动粘贴，请在下方授权键盘。',
          'Allow keyboard control below for automatic paste.'),
      _ =>
        tr('无可用的自动粘贴通道，请手动粘贴。', 'Automatic paste unavailable. Paste manually.'),
    });
    return lines.join(' ');
  }

  String lastResult() {
    final last = TextInjectionService.lastSubmission;
    if (last == null) return '';
    final backend = switch (last.backend) {
      'none' => tr('无自动通道', 'No automatic route'),
      'fcitx5' => 'Fcitx5',
      'gnome' => 'GNOME',
      'portal' => 'Portal',
      'xtest' => 'XTest',
      _ => last.backend,
    };
    final outcome = switch (last.outcome) {
      Delivery.submitted => tr('已提交', 'Submitted'),
      Delivery.uncertain => tr('请核对是否送达', 'Check delivery'),
      Delivery.protectedClipboard => tr('已保护剪贴板', 'Clipboard preserved'),
      Delivery.cancelled => tr('已取消', 'Cancelled'),
      Delivery.manual => switch (last.reason) {
          'focus.changed' => tr('窗口已切换，未发送', 'Focus changed'),
          'focus.missing' => tr('无法确认输入焦点', 'No confirmed focus'),
          'authorize.unavailable' => tr('未获得键盘授权', 'Keyboard not authorized'),
          'route.blocked' => tr('当前文本或窗口不支持自动输入', 'Unsupported text or target'),
          _ => tr('需手动粘贴', 'Manual paste required'),
        },
    };
    return '\n${tr("上次输入", "Last input")} · $backend · $outcome';
  }

  Future<Map<String, Object>> _start() async {
    // 仅响应用户点击，不接管正在运行的输入法，不自动申请键盘权限。
    await Process.start('/usr/bin/fcitx5', ['-d'],
        mode: ProcessStartMode.detached);
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      if (!mounted ||
          await File(
                  '${Platform.environment["XDG_RUNTIME_DIR"]}/nextalk-fcitx5.sock')
              .exists()) {
        break;
      }
    }
    return widget.probe();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Map<String, Object>>(
      future: _status,
      builder: (context, snapshot) {
        final busy = snapshot.connectionState != ConnectionState.done;
        final data = snapshot.data;
        final canStart = !busy &&
            data?['fcitxStatus'] == 'missing' &&
            (widget.mode == InjectionMode.auto ||
                widget.mode == InjectionMode.native) &&
            (Platform.environment['GTK_IM_MODULE'] == 'fcitx' ||
                Platform.environment['XMODIFIERS'] == '@im=fcitx') &&
            File('/usr/bin/fcitx5').existsSync() &&
            File('/usr/share/fcitx5/addon/nextalk.conf').existsSync();
        final note = busy
            ? tr('正在检测…', 'Checking…')
            : data == null
                ? tr('探测失败，请重新检测。', 'Check failed. Try again.')
                : describe(data);
        return SettingsRow(
          title: tr('输入通道状态', 'Input status'),
          note: Text('$note${lastResult()}'),
          compactControl: true,
          control: Wrap(children: [
            if (canStart)
              TextButton(
                  onPressed: () => setState(() {
                        _status = _start();
                      }),
                  child: Text(tr('启动 Fcitx5', 'Start Fcitx5'))),
            IconButton(
                tooltip: tr('重新检测', 'Refresh'),
                icon: const Icon(Icons.refresh),
                onPressed: busy
                    ? null
                    : () => setState(() {
                          _status = widget.probe();
                        })),
          ]),
        );
      });
}
