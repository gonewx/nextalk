import 'dart:convert';
import 'dart:io';

import '../utils/diagnostic_logger.dart';
import 'fcitx_client.dart';
import 'fcitx_launcher.dart';
import 'gnome_inject_client.dart';
import 'paste_portal.dart';
import 'portal_hotkey_service.dart';
import 'text_injection_service.dart';

/// 只探测，不获取键盘授权，不读取剪贴板、窗口标题或输入内容。
Future<Map<String, Object>> inputCapabilities() async {
  final fcitx = FcitxClient();
  final gnome = GnomeInjectClient();
  final shortcuts = DBusGlobalShortcutsBackend();
  try {
    final status = await fcitx.availability();
    final socket = status == FcitxAvailability.listening;
    final recoverable = !socket && await FcitxLauncher.instance.recoverable();
    final extension = await gnome.isAvailable();
    final xtest = await DesktopInput.probe('probe') != null;
    final keyboard = await PastePortal.instance.available();
    var version = 0;
    try {
      version = await shortcuts.getVersion();
    } catch (_) {}
    return {
      'desktop': _desktopName(),
      'session': DesktopInput.wayland ? 'Wayland' : 'X11',
      'fcitxSocket': status != FcitxAvailability.missing,
      'fcitxStatus': status.name,
      'fcitxRecoverable': recoverable,
      'gnomeExtension': extension,
      'inputHelper': DesktopInput.installed,
      'xtest': xtest,
      'globalShortcutsVersion': version,
      'remoteDesktopKeyboard': keyboard,
      'wtypeCandidate': DesktopInput.virtualKeyboard,
      'recommendation': socket
          ? 'Fcitx5'
          : extension
              ? 'GNOME'
              : !DesktopInput.wayland && xtest
                  ? 'XTest'
                  : DesktopInput.wayland && keyboard
                      ? 'Portal'
                      : DesktopInput.virtualKeyboard
                          ? 'wtype'
                          : 'clipboard'
    };
  } finally {
    await shortcuts.dispose();
    await gnome.dispose();
    await fcitx.dispose();
  }
}

/// 普通设置和命令行使用同一份白名单报告，不接触识别结果。
Future<String> exportDiagnostics(
    {Map<String, Object>? capabilities, Map<String, dynamic>? selfTest}) async {
  final report = await DiagnosticLogger.instance.report();
  return DiagnosticLogger.saveReport({
    ...report,
    'capabilities': capabilities ?? await inputCapabilities(),
    if (selfTest != null) 'isolatedX11': selfTest,
  });
}

Future<int> inputDoctor(
    {required bool json, bool selfTest = false, bool export = false}) async {
  final data = await inputCapabilities();
  final result = selfTest ? await _selfTest() : null;
  if (export) {
    try {
      final path =
          await exportDiagnostics(capabilities: data, selfTest: result);
      if (!json) stdout.writeln('诊断报告已保存到 $path');
    } catch (_) {
      if (json) {
        stdout.writeln(jsonEncode({'exported': false}));
      } else {
        stderr.writeln('无法写入诊断报告，请检查本机日志目录权限。');
      }
      return 1;
    }
  }
  if (json) {
    stdout.writeln(jsonEncode({
      ...data,
      if (export) "exported": true,
      if (result != null) 'isolatedX11': result
    }));
  } else {
    stdout.writeln('Nextalk 输入环境诊断');
    const labels = [
      '桌面',
      '显示协议',
      'Fcitx5 套接字路径存在',
      'Fcitx5 监听状态',
      '可启动 Fcitx5',
      'GNOME 扩展',
      '输入辅助程序',
      'XTest（仅 X11）',
      '全局快捷键接口版本',
      'Portal 提供键盘能力',
      '可尝试 wtype',
      '建议后端'
    ];
    var i = 0;
    for (final value in data.values) {
      stdout.writeln(
          '${labels[i++]}  ${value is bool ? (value ? "是" : "否") : value}');
    }
    stdout.writeln('此探测不验证当前窗口的输入焦点或授权。Portal 键盘需在设置中单独授权。');
    if (result != null) {
      stdout.writeln(switch (result['status']) {
        'passed' => '隔离 X11 自检通过，中文、表情、自动粘贴和键盘映射恢复均符合预期。',
        'skipped' => '隔离 X11 自检跳过，缺少 ${result["missing"]}',
        _ => '隔离 X11 自检失败，请检查 Xvfb 和 GTK 运行环境。'
      });
    }
  }
  return switch (result?['status']) { 'failed' => 1, 'skipped' => 2, _ => 0 };
}

String _desktopName() {
  final value = Platform.environment['XDG_CURRENT_DESKTOP'] ?? '';
  return RegExp(
              r'^(?:[a-z0-9_-]+:)*(?:gnome|kde|sway|hyprland|xfce|cinnamon|mate|lxqt|river|wayfire)$',
              caseSensitive: false)
          .hasMatch(value)
      ? value.split(':').last
      : 'unknown';
}

/// 自检只发送内置样本，不收集应用名、识别结果、剪贴板或截图。
Future<Map<String, dynamic>> _selfTest() async {
  const python = '/usr/bin/python3';
  final script =
      '${File(DesktopInput.helper).parent.path}/nextalk-self-test.py';
  final missing = [
    for (final f in [python, script])
      if (!File(f).existsSync()) f.split('/').last
  ];
  if (missing.isNotEmpty) return {'status': 'skipped', 'missing': missing};
  try {
    final result =
        await Process.run(python, ['-I', script, DesktopInput.helper]);
    if (result.exitCode == 0) {
      return jsonDecode(result.stdout as String) as Map<String, dynamic>;
    }
  } catch (_) {
    // 不向可分享的诊断报告写入本机路径或堆栈。
  }
  return {'status': 'failed'};
}
