import 'package:flutter/material.dart';

/// 设置页的一组：标题在卡片外，卡片里每项一行，用细线隔开。
class SettingsGroup extends StatelessWidget {
  const SettingsGroup(
      {super.key,
      required this.title,
      this.description,
      required this.children});
  final String title;
  final String? description;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SettingsHeading(title: title, description: description),
        Material(
            color: const Color(0xFF242424),
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: const BorderSide(color: Colors.white12)),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (i, child) in children.indexed) ...[
                    if (i > 0)
                      const Divider(height: 1, indent: 16, endIndent: 16),
                    child,
                  ]
                ])),
      ]));
}

/// 分组标题，模型选择页也用它。
class SettingsHeading extends StatelessWidget {
  const SettingsHeading({super.key, required this.title, this.description});
  final String title;
  final String? description;

  @override
  Widget build(BuildContext context) => Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Semantics(
            header: true,
            child: Text(title,
                style: const TextStyle(
                    fontSize: 16, fontWeight: FontWeight.w600))),
        if (description != null)
          Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(description!, style: settingsNoteStyle)),
      ]));
}

const settingsNoteStyle = TextStyle(fontSize: 12, color: Colors.white60);

/// 一项设置：左边名称和说明，右边控件。窄窗口或大字体时，控件移到名称下面。
class SettingsRow extends StatelessWidget {
  const SettingsRow(
      {super.key,
      required this.title,
      this.note,
      this.control,
      this.compactControl = false,
      this.footer});
  final String title;
  final Widget? note;
  final Widget? control;

  /// 开关和按钮：按自身宽度靠右，窄窗口里也留在同一行
  final bool compactControl;

  /// 占满整行的内容，如进度和错误
  final Widget? footer;

  static const controlWidth = 260.0;

  @override
  Widget build(BuildContext context) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: LayoutBuilder(builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final stacked =
            !compactControl && constraints.maxWidth < 480 * scale;
        final label = Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: const TextStyle(fontSize: 14)),
              if (note != null)
                Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: DefaultTextStyle.merge(
                        style: settingsNoteStyle, child: note!)),
            ]);
        return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (control == null)
                label
              else if (stacked) ...[
                label,
                const SizedBox(height: 8),
                control!,
              ] else
                ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 40),
                    child: Row(children: [
                      Expanded(child: label),
                      const SizedBox(width: 16),
                      if (compactControl)
                        ConstrainedBox(
                            constraints: BoxConstraints(
                                maxWidth: constraints.maxWidth * 0.55),
                            child: control!)
                      else
                        SizedBox(width: controlWidth, child: control!),
                    ])),
              if (footer != null)
                Padding(padding: const EdgeInsets.only(top: 8), child: footer!),
            ]);
      }));
}

/// 设置页统一样式的下拉框
class SettingsDropdown<T> extends StatelessWidget {
  const SettingsDropdown(
      {super.key,
      required this.value,
      required this.items,
      required this.onChanged});
  final T value;
  final Map<T, String> items;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) => DecoratedBox(
      decoration: BoxDecoration(
          color: const Color(0xFF1A1A1A),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.white24)),
      child: DropdownButtonHideUnderline(
          child: DropdownButton<T>(
              isExpanded: true,
              isDense: true,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              borderRadius: BorderRadius.circular(8),
              value: value,
              items: [
                for (final e in items.entries)
                  DropdownMenuItem(
                      value: e.key,
                      child: Text(e.value,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 14)))
              ],
              onChanged: onChanged == null
                  ? null
                  : (value) {
                      if (value != null) onChanged!(value);
                    })));
}
