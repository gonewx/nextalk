import 'package:flutter/material.dart';
import '../../constants/polish_constants.dart';
import '../../services/hotkey_service.dart';
import '../../services/model_manager.dart';

typedef PolishSave = Future<void> Function(
    {String? model, String? translateTo, bool? autoPunctuation});

/// 设置窗口中的"润色与翻译"分区：模型、翻译目标语言、自动补标点、快捷键说明。
class PolishSettingsSection extends StatefulWidget {
  const PolishSettingsSection(
      {super.key,
      required this.isZh,
      required this.model,
      required this.translateTarget,
      required this.autoPunctuation,
      required this.hotkeyMode,
      required this.isDownloaded,
      required this.onDownload,
      required this.onSave});

  /// 翻译目标语言：保存的值就是选项文字本身，直接填进翻译提示词。
  static const translateTargets = [
    'English',
    '日本語',
    '한국어',
    'Français',
    'Deutsch',
    'Español',
    'Русский',
    '繁體中文'
  ];

  final bool isZh;
  final PolishModel model;
  final String translateTarget;
  final bool autoPunctuation;
  final HotkeyMode hotkeyMode;
  final bool Function(PolishModel) isDownloaded;
  final Future<ModelError> Function(PolishModel, void Function(double progress))
      onDownload;
  final PolishSave onSave;

  @override
  State<PolishSettingsSection> createState() => _PolishSettingsSectionState();
}

class _PolishSettingsSectionState extends State<PolishSettingsSection> {
  late PolishModel _model = widget.model;
  late String _target = widget.translateTarget;
  late bool _autoPunctuation = widget.autoPunctuation;
  final _downloaded = <PolishModel>{};
  PolishModel? _downloading;
  double _progress = 0;
  bool _downloadFailed = false;
  bool _saveFailed = false;

  String tr(String zh, String en) => widget.isZh ? zh : en;

  String _modelLabel(PolishModel m) => switch (m) {
        PolishModel.qwen35_2b =>
          tr('Qwen3.5-2B（推荐）', 'Qwen3.5-2B (recommended)'),
        PolishModel.qwen35_0_8b =>
          tr('Qwen3.5-0.8B（较快，质量较低）', 'Qwen3.5-0.8B (faster, lower quality)'),
      };

  String _configValue(PolishModel m) =>
      m == PolishModel.qwen35_0_8b ? '0.8b' : '2b';

  bool _ready(PolishModel m) =>
      _downloaded.contains(m) || widget.isDownloaded(m);

  Future<void> _save(
      {String? model, String? translateTo, bool? autoPunctuation}) async {
    try {
      await widget.onSave(
          model: model,
          translateTo: translateTo,
          autoPunctuation: autoPunctuation);
      if (mounted) setState(() => _saveFailed = false);
    } catch (_) {
      if (mounted) setState(() => _saveFailed = true);
    }
  }

  Future<void> _download() async {
    final target = _model;
    if (!mounted) return;
    setState(() {
      _downloading = target;
      _progress = 0;
      _downloadFailed = false;
    });
    var failed = false;
    try {
      final error = await widget.onDownload(target, (value) {
        if (mounted) setState(() => _progress = value.clamp(0.0, 1.0));
      });
      failed = error != ModelError.none;
      if (!failed) _downloaded.add(target);
    } catch (_) {
      failed = true;
    }
    if (mounted) {
      setState(() {
        _downloading = null;
        _downloadFailed = failed;
      });
    }
  }

  Widget _hotkeyHelp() {
    if (widget.hotkeyMode == HotkeyMode.portal) {
      return Text(tr(
          '润色快捷键：Super+Shift+Z；翻译快捷键默认未绑定。'
              '可以在桌面系统设置的快捷键设置里修改。',
          'Polish shortcut: Super+Shift+Z; the translate shortcut is unbound '
              'by default. You can change them in the desktop shortcut settings.'));
    }
    const commands = [
      'nextalk --toggle-polish',
      'nextalk --toggle-translate',
      'nextalk-toggle.sh toggle-polish',
      'nextalk-toggle.sh toggle-translate',
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(tr('在系统快捷键设置中为下面两条命令分别绑定按键：',
          'Bind keys to these two commands in the system shortcut settings:')),
      const SizedBox(height: 4),
      SelectableText('${commands[0]}\n${commands[1]}',
          style: const TextStyle(fontFamily: 'monospace')),
      const SizedBox(height: 4),
      Text(tr('推荐使用脚本写法：', 'Recommended script form:')),
      const SizedBox(height: 4),
      SelectableText('${commands[2]}\n${commands[3]}',
          style: const TextStyle(fontFamily: 'monospace')),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final targets = [
      ...PolishSettingsSection.translateTargets,
      if (!PolishSettingsSection.translateTargets.contains(_target)) _target,
    ];
    final ready = _ready(_model);
    final downloading = _downloading != null;
    final percent = (_progress * 100).floor();
    return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Divider(),
          Text(tr('润色与翻译', 'Polish and translate'),
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          Text(tr('润色模型', 'Polish model')),
          DropdownButton<PolishModel>(
              key: const ValueKey('polish-model-dropdown'),
              isExpanded: true,
              value: _model,
              items: [
                for (final m in PolishModel.values)
                  DropdownMenuItem(
                      value: m,
                      child:
                          Text(_modelLabel(m), overflow: TextOverflow.ellipsis))
              ],
              onChanged: downloading
                  ? null
                  : (value) {
                      if (value == null || value == _model) return;
                      setState(() {
                        _model = value;
                        _downloadFailed = false;
                      });
                      _save(model: _configValue(value));
                    }),
          const SizedBox(height: 4),
          Wrap(
              spacing: 12,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                    ready
                        ? tr('已下载', 'Downloaded')
                        : tr('未下载', 'Not downloaded'),
                    style: TextStyle(
                        color: ready ? Colors.greenAccent : Colors.white70)),
                Text('${(_model.sizeBytes / 1048576).round()} MB',
                    style: const TextStyle(color: Colors.white54)),
                if (!ready && !downloading)
                  OutlinedButton(
                      key: const ValueKey('polish-download'),
                      onPressed: _download,
                      child: Text(tr('下载模型', 'Download model'))),
              ]),
          if (downloading) ...[
            const SizedBox(height: 8),
            LinearProgressIndicator(value: _progress > 0 ? _progress : null),
            const SizedBox(height: 4),
            Text(tr('正在下载 $percent%', 'Downloading $percent%')),
          ],
          if (_downloadFailed)
            Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                    tr('下载失败，请检查网络后重试。',
                        'Download failed. Check the network and retry.'),
                    style: const TextStyle(color: Colors.orangeAccent))),
          const SizedBox(height: 12),
          Text(tr('翻译目标语言', 'Translate to')),
          DropdownButton<String>(
              key: const ValueKey('polish-target-dropdown'),
              isExpanded: true,
              value: _target,
              items: [
                for (final t in targets)
                  DropdownMenuItem(
                      value: t, child: Text(t, overflow: TextOverflow.ellipsis))
              ],
              onChanged: (value) {
                if (value == null || value == _target) return;
                setState(() => _target = value);
                _save(translateTo: value);
              }),
          SwitchListTile(
              key: const ValueKey('polish-auto-punctuation'),
              contentPadding: EdgeInsets.zero,
              title: Text(tr('自动补标点', 'Auto punctuation')),
              subtitle: Text(tr('仅对流式 Zipformer 生效，下次录音生效',
                  'Only applies to streaming Zipformer; effective from the next recording')),
              value: _autoPunctuation,
              onChanged: (value) {
                setState(() => _autoPunctuation = value);
                _save(autoPunctuation: value);
              }),
          if (_saveFailed)
            Text(
                tr('保存失败，请检查配置文件格式。',
                    'Save failed. Check the settings file format.'),
                style: const TextStyle(color: Colors.orangeAccent)),
          const SizedBox(height: 8),
          Text(tr('润色与翻译快捷键', 'Polish and translate shortcuts')),
          const SizedBox(height: 4),
          _hotkeyHelp(),
        ]));
  }
}
