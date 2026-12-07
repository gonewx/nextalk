import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/capsule_colors.dart';

void main() {
  group('CapsuleColors Tests', () {
    test('accentRed has correct hex value', () {
      expect(CapsuleColors.accentRed, const Color(0xFFFF4757));
    });

    test('textWhite is pure white', () {
      expect(CapsuleColors.textWhite, const Color(0xFFFFFFFF));
    });

    test('textHint has correct hex value', () {
      expect(CapsuleColors.textHint, const Color(0xFFA4B0BE));
    });

    test('borderGlow has correct RGBA values', () {
      expect((CapsuleColors.borderGlow.r * 255).round(), 255);
      expect((CapsuleColors.borderGlow.g * 255).round(), 255);
      expect((CapsuleColors.borderGlow.b * 255).round(), 255);
      expect(CapsuleColors.borderGlow.a, closeTo(0.2, 0.01));
    });

    test('shadow has correct RGBA values', () {
      expect((CapsuleColors.shadow.r * 255).round(), 0);
      expect((CapsuleColors.shadow.g * 255).round(), 0);
      expect((CapsuleColors.shadow.b * 255).round(), 0);
      expect(CapsuleColors.shadow.a, closeTo(0.3, 0.01));
    });
  });

  // Story 3-3: 状态机与动画系统测试
}
