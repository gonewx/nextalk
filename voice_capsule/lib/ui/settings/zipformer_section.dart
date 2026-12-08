import 'package:flutter/material.dart';
import '../../constants/settings_constants.dart';
import 'polish_settings_section.dart';
import 'settings_group.dart';

/// 只对流式 Zipformer 有效的设置：模型版本、自动补标点。
class ZipformerSection extends StatefulWidget {
  const ZipformerSection(
      {super.key,
      required this.isZh,
      required this.variant,
      required this.autoPunctuation,
      required this.onVariant,
      required this.onSave});
  final bool isZh;
  final ModelType variant;
  final bool autoPunctuation;
  final ValueChanged<ModelType> onVariant;
  final PolishSave onSave;

  @override
  State<ZipformerSection> createState() => _ZipformerSectionState();
}

class _ZipformerSectionState extends State<ZipformerSection> {
  late bool _autoPunctuation = widget.autoPunctuation;
  bool _saveFailed = false;

  String tr(String zh, String en) => widget.isZh ? zh : en;

  Future<void> _setAutoPunctuation(bool value) async {
    setState(() => _autoPunctuation = value);
    var failed = false;
    try {
      await widget.onSave(autoPunctuation: value);
    } catch (_) {
      failed = true;
    }
    if (mounted) setState(() => _saveFailed = failed);
  }

  @override
  Widget build(BuildContext context) => SettingsGroup(
          title: tr('Zipformer 识别', 'Zipformer recognition'),
          description: tr('只对流式 Zipformer 模型生效。',
              'Only applies to the streaming Zipformer model.'),
          children: [
            SettingsRow(
                title: tr('模型版本', 'Variant'),
                note: Text(tr('更改后重启应用生效', 'Restart the app to apply')),
                control: SettingsDropdown<ModelType>(
                    key: const ValueKey('zipformer-variant'),
                    value: widget.variant,
                    items: const {
                      ModelType.int8: 'INT8',
                      ModelType.standard: 'Standard'
                    },
                    onChanged: widget.onVariant)),
            SettingsRow(
                title: tr('自动补标点', 'Auto punctuation'),
                note:
                    Text(tr('下次录音生效', 'Applies to the next recording')),
                compactControl: true,
                control: Switch(
                    key: const ValueKey('polish-auto-punctuation'),
                    value: _autoPunctuation,
                    onChanged: _setAutoPunctuation),
                footer: _saveFailed ? settingsSaveFailed(widget.isZh) : null),
          ]);
}
