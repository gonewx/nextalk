import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 卡片底板：分层阴影、描边、渐变底色、上下边缘高光和圆点的反光
class VoiceCardPainter extends CustomPainter {
  VoiceCardPainter(this.glow);

  final Color glow;

  static const Radius _radius = Radius.circular(20);

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final card = RRect.fromRectAndRadius(rect, _radius);

    // 原型的大阴影左右超出窗口会被切断，这里收窄并减小模糊
    canvas.drawRRect(
        card.shift(const Offset(0, 16)).deflate(12),
        Paint()
          ..color = const Color.fromRGBO(0, 0, 0, .5)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10));
    canvas.drawRRect(
        card.shift(const Offset(0, 3)),
        Paint()
          ..color = const Color.fromRGBO(0, 0, 0, .28)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3));
    canvas.drawDRRect(card.inflate(1), card,
        Paint()..color = const Color.fromRGBO(255, 255, 255, .1));

    // CSS 160deg 渐变线
    const angle = 160 * math.pi / 180;
    final dir = Offset(math.sin(angle), -math.cos(angle));
    final half = dir * (size.width * dir.dx.abs() + size.height * dir.dy.abs()) / 2;
    canvas.drawRRect(
        card,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment(-half.dx / size.width * 2, -half.dy / size.height * 2),
            end: Alignment(half.dx / size.width * 2, half.dy / size.height * 2),
            colors: const [
              Color.fromRGBO(54, 57, 63, .96),
              Color.fromRGBO(22, 23, 26, .97),
              Color.fromRGBO(16, 17, 19, .98),
            ],
            stops: const [0, .45, 1],
          ).createShader(rect));

    canvas.save();
    canvas.clipRRect(card);
    canvas.translate(44, 36);
    canvas.scale(1, 120 / 170);
    const reach = Rect.fromLTRB(-119, -119, 119, 119);
    canvas.drawRect(
        reach,
        Paint()
          ..shader = RadialGradient(colors: [glow, glow.withValues(alpha: 0)])
              .createShader(reach));
    canvas.restore();

    Path edge(double dy) => Path.combine(PathOperation.difference,
        Path()..addRRect(card), Path()..addRRect(card.shift(Offset(0, dy))));
    canvas.drawPath(
        edge(1), Paint()..color = const Color.fromRGBO(255, 255, 255, .28));
    canvas.drawPath(edge(-1), Paint()..color = const Color.fromRGBO(0, 0, 0, .6));
  }

  @override
  bool shouldRepaint(VoiceCardPainter oldDelegate) => oldDelegate.glow != glow;
}
