import 'package:flutter/material.dart';

/// 胶囊 UI 颜色常量
/// Story 3-2: 胶囊 UI 组件
class CapsuleColors {
  CapsuleColors._();

  /// Story 3-7: 深色背景 (用于对话框)
  static const Color backgroundDark = Color(0xFF1A1A1A);

  /// 核心状态色 - 录音中/呼吸灯 [用于 Story 3-3]
  static const Color accentRed = Color(0xFFFF4757);

  /// Story 3-7: 录音红 (与 accentRed 相同，兼容别名)
  static const Color recordingRed = accentRed;

  /// 主文字颜色
  static const Color textWhite = Color(0xFFFFFFFF);

  /// 提示文字/光标颜色
  static const Color textHint = Color(0xFFA4B0BE);

  /// 内发光描边
  static const Color borderGlow = Color.fromRGBO(255, 255, 255, 0.2);

  /// 外部阴影
  static const Color shadow = Color.fromRGBO(0, 0, 0, 0.3);

  /// 警告色 - 错误状态 [Story 3-3 状态机使用]
  static const Color warning = Color(0xFFFFA502);

  /// 禁用色 - 无设备 [Story 3-3 状态机使用]
  static const Color disabled = Color(0xFF636E72);

  /// SCP-002: 成功色 - 剪贴板复制成功
  static const Color success = Color(0xFF2ECC71);
}
