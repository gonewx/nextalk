import 'package:flutter/material.dart';
import '../../constants/polish_constants.dart';
import '../../services/model_manager.dart';
import 'settings_group.dart';

typedef PolishSave = Future<void> Function(
    {String? model, String? translateTo, bool? autoPunctuation});

/// 设置窗口中的"润色与翻译"分区：模型、翻译目标语言。
class PolishSettingsSection extends StatefulWidget {
  const PolishSettingsSection(
      {super.key,
      required this.isZh,
      required this.model,
      required this.translateTarget,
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

  Future<void> _save({String? model, String? translateTo}) async {
    try {
      await widget.onSave(model: model, translateTo: translateTo);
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

  @override
  Widget build(BuildContext context) {
    final targets = [
      ...PolishSettingsSection.translateTargets,
      if (!PolishSettingsSection.translateTargets.contains(_target)) _target,
    ];
    final ready = _ready(_model);
    final downloading = _downloading != null;
    final percent = (_progress * 100).floor();
    return SettingsGroup(title: tr('润色与翻译', 'Polish and translate'), children: [
      SettingsRow(
          title: tr('润色模型', 'Polish model'),
          note: Wrap(spacing: 8, children: [
            Text(ready ? tr('已下载', 'Downloaded') : tr('未下载', 'Not downloaded'),
                style: ready ? const TextStyle(color: Colors.greenAccent) : null),
            Text('${(_model.sizeBytes / 1048576).round()} MB'),
          ]),
          control: SettingsDropdown<PolishModel>(
              key: const ValueKey('polish-model-dropdown'),
              value: _model,
              items: {for (final m in PolishModel.values) m: _modelLabel(m)},
              onChanged: downloading
                  ? null
                  : (value) {
                      if (value == _model) return;
                      setState(() {
                        _model = value;
                        _downloadFailed = false;
                      });
                      _save(model: _configValue(value));
                    }),
          footer: ready && !downloading
              ? null
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                      if (downloading) ...[
                        LinearProgressIndicator(
                            value: _progress > 0 ? _progress : null),
                        const SizedBox(height: 4),
                        Text(tr('正在下载 $percent%', 'Downloading $percent%'),
                            style: settingsNoteStyle),
                      ] else ...[
                        if (_downloadFailed)
                          Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Text(
                                  tr('下载失败，请检查网络后重试。',
                                      'Download failed. Check the network and retry.'),
                                  style: const TextStyle(
                                      color: Colors.orangeAccent))),
                        Align(
                            alignment: Alignment.centerRight,
                            child: OutlinedButton(
                                key: const ValueKey('polish-download'),
                                onPressed: _download,
                                child:
                                    Text(tr('下载模型', 'Download model')))),
                      ],
                    ])),
      SettingsRow(
          title: tr('翻译目标语言', 'Translate to'),
          control: SettingsDropdown<String>(
              key: const ValueKey('polish-target-dropdown'),
              value: _target,
              items: {for (final t in targets) t: t},
              onChanged: (value) {
                if (value == _target) return;
                setState(() => _target = value);
                _save(translateTo: value);
              }),
          footer: _saveFailed ? settingsSaveFailed(widget.isZh) : null),
    ]);
  }
}

Widget settingsSaveFailed(bool zh) => Text(
    zh ? '保存失败，请检查配置文件格式。' : 'Save failed. Check the settings file format.',
    style: const TextStyle(color: Colors.orangeAccent));
