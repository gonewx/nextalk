import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../../constants/settings_constants.dart';
import '../../services/input_doctor.dart';
import '../../services/model_manager.dart';
import '../../services/paste_portal.dart';
import '../../services/text_injection_service.dart';
import '../../services/audio_device_service.dart';
import '../../services/settings_service.dart';
import '../../services/language_service.dart';
import '../../services/hotkey_service.dart';
import '../../services/tray_service.dart';
import '../../services/window_service.dart';
import '../deepseek_settings_view.dart';
import '../init_wizard/init_wizard.dart';
import 'input_status_row.dart';
import 'model_selection_view.dart';
import 'polish_settings_section.dart';
import 'recording_blocked_notice.dart';
import 'settings_group.dart';
import 'shortcut_section.dart';
import 'update_section.dart';
import 'zipformer_section.dart';

/// 所有模型的配置、下载和选择共用一个普通窗口。
class SettingsWindow extends StatefulWidget {
  @visibleForTesting
  static Future<Map<String, Object>> Function() probeInput = inputCapabilities;

  const SettingsWindow(
      {super.key,
      required this.modelManager,
      required this.onClose,
      this.initialEngine,
      this.initialGeneral = false,
      this.openRequest = 0,
      this.notice,
      this.recordingRequested = false,
      this.recordingHintRevision = 0,
      this.onDismissRecordingHint,
      required this.onBusyChanged});
  final ModelManager modelManager;
  final VoidCallback onClose;
  final EngineType? initialEngine;
  final bool initialGeneral;

  /// 已经打开时又要求打开：改变它就换到 [initialEngine] 和 [initialGeneral] 指定的页
  final int openRequest;
  final String? notice;
  final bool recordingRequested;
  final int recordingHintRevision;
  final VoidCallback? onDismissRecordingHint;
  final ValueChanged<bool> onBusyChanged;
  @override
  State<SettingsWindow> createState() => _SettingsWindowState();
}

class _SettingsWindowState extends State<SettingsWindow> {
  late EngineType? _detail = widget.initialEngine;
  bool _busy = false;

  /// DeepSeek 页有还没保存的输入
  bool _draft = false;

  @override
  void didUpdateWidget(SettingsWindow oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 填到一半的密钥不能丢，留在这一页
    if (widget.openRequest == oldWidget.openRequest || _busy || _draft) return;
    _detail = widget.initialEngine;
    _general = widget.initialGeneral;
    _message = null;
    _devices = null;
  }

  bool _exporting = false;
  Future<void> _exportDiagnostics() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    String message;
    try {
      final path = await exportDiagnostics();
      message = tr('诊断报告已保存到 $path', 'Diagnostics saved to $path');
    } catch (_) {
      message = tr('诊断报告导出失败，请检查日志目录权限。', 'Cannot save diagnostics. Check log directory permissions.');
    }
    if (!mounted) return;
    setState(() => _exporting = false);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  bool _authorizing = false;
  bool _portalFailed = false;

  Future<void> _toggleKeyboard() async {
    if (_authorizing) return;
    final portal = PastePortal.instance;
    setState(() => _authorizing = true);
    if (portal.authorized) {
      await portal.close();
      _portalFailed = false;
    } else {
      _portalFailed = !await portal.authorize();
    }
    if (mounted) setState(() => _authorizing = false);
  }

  late bool _general = widget.initialGeneral;
  String? _message;
  EngineType? _loadingEngine;
  bool _messageError = false;

  /// 设置页第一次显示时开始读取
  List<AudioInputDevice>? _devices;
  Timer? _devicesLimit;
  bool _devicesOverdue = false, _devicesComplete = false;

  /// 音频服务没有反应时可能一直等：设置照常可用，到时说明原因，迟到的结果照样用
  Future<void> _loadDevices({bool refresh = false}) async {
    _devices ??= const [];
    _devicesLimit?.cancel();
    _devicesOverdue = false;
    final limit = _devicesLimit = Timer(const Duration(seconds: 5), () {
      setState(() => _devicesOverdue = true);
    });
    final devices = await AudioDeviceService.instance
        .loadInputDevices(forceRefresh: refresh);
    if (!mounted || limit != _devicesLimit) return;
    limit.cancel();
    setState(() {
      _devices = devices;
      _devicesComplete = AudioDeviceService.instance.isListingComplete;
      _devicesOverdue = false;
    });
  }

  @override
  void dispose() {
    _devicesLimit?.cancel();
    super.dispose();
  }

  void _setBusy(bool value) {
    widget.onBusyChanged(value);
    if (mounted) setState(() => _busy = value);
  }

  bool get isZh => LanguageService.instance.isZh;
  String tr(String zh, String en) => isZh ? zh : en;

  Future<void> _select(EngineType type) async {
    if (_busy || !widget.modelManager.isEngineReady(type)) return;
    _setBusy(true);
    setState(() {
      _message = null;
      _messageError = false;
      _loadingEngine = type;
    });
    // 先绘制加载状态，再进入可能阻塞 UI isolate 的本地模型初始化。
    await WidgetsBinding.instance.endOfFrame;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    try {
      final success = await SettingsService.instance.switchEngineType(type);
      await TrayService.instance.rebuildMenu();
      if (!mounted) return;
      _messageError = !success;
      setState(() => _message = success
          ? tr('已切换到 ', 'Switched to ') + modelName(type)
          : SettingsService.instance.configInvalid
              ? tr('切换失败：配置文件 settings.yaml 格式有误，没有改动它。请修改后重试。',
                  'Switch failed: settings.yaml has an invalid format and was left unchanged. Fix it and retry.')
              : tr('切换失败，请检查模型后重试。',
                  'Switch failed. Check the model and retry.'));
    } catch (_) {
      _messageError = true;
      if (mounted) {
        setState(
            () => _message = tr('切换失败，请重试。', 'Switch failed. Please retry.'));
      }
    } finally {
      if (mounted) {
        _loadingEngine = null;
        _setBusy(false);
      }
    }
  }

  // 为鼠标与键盘操作提供同样清晰的反馈，禁用控件不响应悬浮。
  static final _interactionStyle = ButtonStyle(
    animationDuration: const Duration(milliseconds: 120),
    overlayColor: WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.disabled)) return Colors.transparent;
      if (states.contains(WidgetState.pressed)) return const Color(0x40EF5350);
      if (states.contains(WidgetState.hovered) ||
          states.contains(WidgetState.focused)) {
        return const Color(0x28FFFFFF);
      }
      return Colors.transparent;
    }),
    mouseCursor: WidgetStateProperty.resolveWith((states) =>
        states.contains(WidgetState.disabled)
            ? SystemMouseCursors.basic
            : SystemMouseCursors.click),
  );

  @override
  Widget build(BuildContext context) => Theme(
      data: Theme.of(context).copyWith(
        textButtonTheme: TextButtonThemeData(style: _interactionStyle),
        outlinedButtonTheme: OutlinedButtonThemeData(
            style: _interactionStyle.copyWith(
          side: WidgetStateProperty.resolveWith((states) => BorderSide(
              color: states.contains(WidgetState.disabled)
                  ? Colors.white12
                  : states.contains(WidgetState.hovered) ||
                          states.contains(WidgetState.focused)
                      ? const Color(0xFFEF9A9A)
                      : Colors.white38)),
        )),
        filledButtonTheme: FilledButtonThemeData(style: _interactionStyle),
        elevatedButtonTheme: ElevatedButtonThemeData(style: _interactionStyle),
        iconButtonTheme: IconButtonThemeData(style: _interactionStyle),
        hoverColor: const Color(0x24FFFFFF),
        dividerTheme: const DividerThemeData(color: Colors.white12),
      ),
      child: Material(
          color: const Color(0xFF1A1A1A),
          child: LayoutBuilder(builder: (context, constraints) {
            final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
            // 短窗口/大字体下让整个外壳滚动，正文仍保有独立的有限高度。
            final minimumHeight = (widget.recordingRequested ? 640.0 : 380.0) *
                math.max(1.0, scale);
            return SingleChildScrollView(
                child: SizedBox(
                    height: math.max(constraints.maxHeight, minimumHeight),
                    child: Align(
                        alignment: Alignment.topCenter,
                        child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 768),
                            child: _buildFrame(context)))));
          })));

  Widget _tab(String label, bool selected, VoidCallback open) => Semantics(
      selected: selected,
      child: TextButton(
          style: selected
              ? TextButton.styleFrom(
                  backgroundColor: const Color(0xFF352326),
                  foregroundColor: const Color(0xFFEF9A9A))
              : TextButton.styleFrom(foregroundColor: Colors.white70),
          onPressed: _busy ? null : () => setState(open),
          child: Text(label)));

  Widget _buildFrame(BuildContext context) => Column(children: [
        Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 24,
                runSpacing: 8,
                children: [
                  Row(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.graphic_eq, color: Color(0xFFEF5350)),
                    const SizedBox(width: 10),
                    const Text('Nextalk',
                        style: TextStyle(
                            fontSize: 18, fontWeight: FontWeight.bold)),
                  ]),
                  Wrap(spacing: 8, children: [
                    _tab(tr('模型选择', 'Models'), !_general, () {
                      _detail = null;
                      _general = false;
                      _message = null;
                    }),
                    _tab(tr('设置', 'Settings'), _general, () {
                      _detail = null;
                      _general = true;
                    }),
                  ]),
                ])),
        const Divider(height: 1),
        ValueListenableBuilder<ConfigParseError?>(
            valueListenable: SettingsService.instance.configParseError,
            builder: (context, error, _) => error == null
                ? const SizedBox.shrink()
                : Semantics(
                    liveRegion: true,
                    child: Container(
                        key: const ValueKey('config-parse-error'),
                        color: const Color(0xFF4A2323),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 12),
                        child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Icon(Icons.error_outline,
                                  color: Color(0xFFEF5350), size: 22),
                              const SizedBox(width: 12),
                              Expanded(
                                  child: SelectableText(
                                      error.describe(isZh: isZh),
                                      style: const TextStyle(
                                          color: Colors.white))),
                            ])))),
        if (widget.recordingRequested)
          RecordingBlockedNotice(
              key: ValueKey(widget.recordingHintRevision),
              isZh: isZh,
              busy: _busy,
              editing: _detail != null,
              modelReady: widget.modelManager
                  .isEngineReady(SettingsService.instance.actualEngineType),
              onCloseSettings: widget.onClose,
              onDismiss: widget.onDismissRecordingHint),
        if (_busy) const LinearProgressIndicator(),
        if (_loadingEngine != null)
          Padding(
              padding: const EdgeInsets.all(16),
              child: Row(children: [
                const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 12),
                Expanded(
                    child: Text(
                        tr('正在加载 ${modelName(_loadingEngine!)}，请稍候…',
                            'Loading ${modelName(_loadingEngine!)}. Please wait…'),
                        key: const ValueKey('model-loading-status'))),
              ])),
        if (_detail != null)
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(children: [
                TextButton.icon(
                    onPressed:
                        _busy ? null : () => setState(() => _detail = null),
                    icon: const Icon(Icons.arrow_back, size: 18),
                    label: Text(tr('模型选择', 'Models'))),
                const SizedBox(width: 12),
                Expanded(child: Text(modelName(_detail!))),
              ])),
        if (widget.notice != null)
          Padding(
              padding: const EdgeInsets.all(12),
              child: Text(widget.notice!,
                  style: const TextStyle(color: Colors.orangeAccent))),
        if (_message != null)
          Padding(
              padding: const EdgeInsets.all(12),
              child: Semantics(
                  liveRegion: true,
                  child: Row(children: [
                    Icon(
                        _messageError
                            ? Icons.error_outline
                            : Icons.check_circle_outline,
                        color: _messageError
                            ? Colors.orangeAccent
                            : Colors.greenAccent,
                        size: 20),
                    const SizedBox(width: 8),
                    Expanded(child: Text(_message!)),
                  ]))),
        Expanded(
            child: _detail == EngineType.deepseek
                ? DeepSeekSettingsView(
                    initialKey: SettingsService.instance.deepseekApiKey,
                    fromEnvironment:
                        SettingsService.instance.deepseekKeyFromEnvironment,
                    isZh: isZh,
                    onSave: (key) async {
                      _setBusy(true);
                      try {
                        await SettingsService.instance.saveDeepSeekApiKey(key);
                        if (mounted) {
                          setState(() {
                            _detail = null;
                            _message = tr('配置已保存，可在列表中选择 DeepSeek。',
                                'Configuration saved. Select DeepSeek from the list.');
                          });
                        }
                      } finally {
                        if (mounted) _setBusy(false);
                      }
                    },
                    onCancel: () => setState(() => _detail = null),
                    onDraftChanged: (draft) => _draft = draft,
                  )
                : _detail != null
                    ? InitWizard(
                        key: ValueKey(_detail),
                        modelManager: widget.modelManager,
                        targetEngineType: _detail,
                        embedded: true,
                        onBusyChanged: _setBusy,
                        onCompleted: () => setState(() {
                          _message = modelInstalledMessage(_detail!, zh: isZh);
                          _detail = null;
                        }),
                      )
                    : _general
                        ? _settings()
                        : ModelSelectionView(
                            isZh: isZh,
                            selected: SettingsService.instance.actualEngineType,
                            readiness: {
                              for (final type in EngineType.values)
                                type: widget.modelManager.isEngineReady(type)
                            },
                            busy: _busy,
                            loading: _loadingEngine,
                            onSelect: _select,
                            onManage: (type) => setState(() {
                                  _detail = type;
                                  _message = null;
                                }))),
        const Divider(height: 1),
        Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
            child: Row(children: [
              Expanded(
                  child: Text(
                      _general && _detail == null
                          ? ''
                          : tr('配置或下载不会自动切换模型',
                              'Configuring or downloading does not switch models'),
                      style: const TextStyle(
                          color: Colors.white54, fontSize: 12))),
              TextButton(
                  onPressed: _busy ? null : widget.onClose,
                  child: Text(tr('完成', 'Done'))),
            ])),
      ]);

  Widget _audioSettings() {
    if (_devices == null) unawaited(_loadDevices());
    final current = SettingsService.instance.audioInputDevice;
    final names = <String, String>{
      'default': tr('系统默认', 'System default'),
      for (final d in _devices!) d.description: d.description
    };
    names.putIfAbsent(
        current,
        () => _devicesComplete
            ? '$current (${tr('不可用', 'unavailable')})'
            : current);
    return SettingsRow(
        title: tr('录音设备', 'Audio input'),
        note: Text(_devicesOverdue
            ? tr('音频服务没有反应，暂时读不到设备列表',
                'The audio service is not responding. Devices cannot be listed')
            : tr('下次录音生效', 'Applies to the next recording')),
        control: Row(children: [
          Expanded(
              child: SettingsDropdown<String>(
                  value: current,
                  items: names,
                  onChanged: (value) async {
                    await SettingsService.instance.setAudioInputDevice(value);
                    await TrayService.instance.rebuildMenu();
                    if (mounted) setState(() {});
                  })),
          IconButton(
              tooltip: tr('刷新设备', 'Refresh devices'),
              icon: const Icon(Icons.refresh, size: 20),
              onPressed: () =>
                  setState(() => unawaited(_loadDevices(refresh: true)))),
        ]));
  }

  // 只有一个子项：滚出屏幕的分组不会被回收，下载进度不会丢
  Widget _settings() => ListView(padding: const EdgeInsets.all(24), children: [
        Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          SettingsGroup(title: tr('通用', 'General'), children: [
            SettingsRow(
                title: tr('界面语言', 'Language'),
                control: SettingsDropdown<String>(
                    value: isZh ? 'zh' : 'en',
                    items: const {'zh': '简体中文', 'en': 'English'},
                    onChanged: (value) async {
                      await LanguageService.instance.switchLanguage(value);
                      await WindowService.instance.updateTitle();
                      await TrayService.instance.rebuildMenu();
                      if (mounted) setState(() {});
                    })),
            SettingsRow(
              title: tr('文字输入方式', 'Text input'),
              note: Text(tr('自动模式优先使用输入法。自动粘贴会临时使用剪贴板，历史管理器可能保存内容。',
                  'Auto prefers native input. Clipboard history may retain pasted text.')),
              control: SettingsDropdown<InjectionMode>(
                value: SettingsService.instance.injectionMode,
                items: {
                  InjectionMode.auto: tr('自动选择', 'Automatic'),
                  InjectionMode.paste:
                      tr('兼容模式 · 自动粘贴', 'Compatibility · paste'),
                  InjectionMode.native: tr('原生输入法', 'Native input'),
                  if (!DesktopInput.wayland ||
                      SettingsService.instance.injectionMode ==
                          InjectionMode.unicode)
                    InjectionMode.unicode:
                        tr('X11 逐字输入（实验）', 'X11 typing (experimental)'),
                },
                onChanged: (mode) async {
                  await SettingsService.instance.setInjectionMode(mode);
                  if (mode == InjectionMode.native) {
                    await PastePortal.instance.close();
                  }
                  if (mounted) setState(() {});
                },
              ),
            ),
            InputStatusRow(
              probe: SettingsWindow.probeInput,
              isZh: isZh,
              mode: SettingsService.instance.injectionMode,
              authorized: PastePortal.instance.authorized,
            ),
            if (DesktopInput.wayland)
              SettingsRow(
                title: tr('Wayland 自动粘贴', 'Wayland paste'),
                note: Text(_portalFailed
                    ? tr('未取得授权，可手动粘贴。',
                        'Permission unavailable. Paste manually.')
                    : tr('允许本次运行模拟键盘，不申请录屏。',
                        'Allow keyboard control for this run. No screen capture.')),
                control: OutlinedButton(
                  onPressed: _authorizing ? null : _toggleKeyboard,
                  child: Text(_authorizing
                      ? tr('等待授权', 'Waiting')
                      : PastePortal.instance.authorized
                          ? tr('结束授权', 'Disconnect')
                          : tr('授权键盘', 'Allow keyboard')),
                ),
              ),
            _audioSettings(),
          ]),
          ShortcutSection(isZh: isZh, mode: HotkeyService.instance.hotkeyMode),
          PolishSettingsSection(
              isZh: isZh,
              model: SettingsService.instance.polishModel,
              translateTarget: SettingsService.instance.translateTarget,
              isDownloaded: (model) =>
                  widget.modelManager.resolvePolishModelPath(model,
                      customPath:
                          SettingsService.instance.polishCustomModelPath) !=
                  null,
              // 不锁定窗口：同一模型的下载由 ModelManager 共享，关窗后在后台继续
              onDownload: (model, onProgress) => widget.modelManager
                  .ensurePolishModelReady(model,
                      onProgress: (progress, status,
                              {int downloaded = 0, int total = 0}) =>
                          onProgress(progress)),
              onSave: SettingsService.instance.savePolishSettings),
          ZipformerSection(
              isZh: isZh,
              variant: SettingsService.instance.modelType,
              autoPunctuation: SettingsService.instance.autoPunctuation,
              onVariant: (value) async {
                await SettingsService.instance.switchModelType(value);
                if (mounted) setState(() {});
              },
              onSave: SettingsService.instance.savePolishSettings),
          UpdateSection(isZh: isZh, onBusyChanged: _setBusy),
          Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                  onPressed: _exporting ? null : _exportDiagnostics,
                  icon: const Icon(Icons.file_download_outlined, size: 16),
                  label: Text(tr('导出本地诊断报告', 'Export local diagnostics')))),
          Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                  onPressed: () async {
                    await Directory(SettingsConstants.configDir)
                        .create(recursive: true);
                    await Process.run(
                        'xdg-open', [SettingsConstants.configDir]);
                  },
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: Text(tr('打开配置文件夹', 'Open configuration folder')))),
        ]),
      ]);
}
