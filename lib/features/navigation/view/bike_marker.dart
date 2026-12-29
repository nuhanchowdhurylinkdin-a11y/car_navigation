import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/utils/constants/colors.dart';

class BikeMarker extends StatelessWidget {
  const BikeMarker({super.key, required this.bearing});

  static const double size = 56;

  /// Heading in degrees, clockwise from north.
  final double bearing;

  @override
  Widget build(BuildContext context) {
    return Transform.rotate(
      angle: bearing * math.pi / 180,
      child: const CustomPaint(
        size: Size.square(size),
        painter: _BikePainter(),
      ),
    );
  }
}

/// Top-down motorcycle with rider, facing up.
class _BikePainter extends CustomPainter {
  const _BikePainter();

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cx = w / 2;

    RRect pill(double centerY, double width, double height) {
      return RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx, h * centerY),
          width: w * width,
          height: h * height,
        ),
        Radius.circular(w * width / 2),
      );
    }

    final dark = Paint()..color = Colors.black87;
    final primary = Paint()..color = AppColors.primary;
    final white = Paint()..color = AppColors.white;

    final frontWheel = pill(0.17, 0.13, 0.26);
    final rearWheel = pill(0.82, 0.15, 0.28);

    final body = Path()
      ..moveTo(cx, h * 0.22)
      ..cubicTo(w * 0.62, h * 0.24, w * 0.66, h * 0.40, w * 0.62, h * 0.52)
      ..cubicTo(w * 0.59, h * 0.66, w * 0.58, h * 0.78, cx, h * 0.82)
      ..cubicTo(w * 0.42, h * 0.78, w * 0.41, h * 0.66, w * 0.38, h * 0.52)
      ..cubicTo(w * 0.34, h * 0.40, w * 0.38, h * 0.24, cx, h * 0.22)
      ..close();

    final shadow = Path()
      ..addRRect(frontWheel)
      ..addRRect(rearWheel)
      ..addPath(body, Offset.zero);
    canvas.drawPath(
      shadow.shift(const Offset(0, 1.5)),
      Paint()
        ..color = Colors.black.withValues(alpha: 0.28)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
    );

    canvas.drawRRect(frontWheel, dark);
    canvas.drawRRect(rearWheel, dark);

    final bar = Path()
      ..moveTo(w * 0.24, h * 0.34)
      ..quadraticBezierTo(cx, h * 0.24, w * 0.76, h * 0.34);
    canvas.drawPath(
      bar,
      Paint()
        ..color = Colors.black87
        ..style = PaintingStyle.stroke
        ..strokeWidth = w * 0.05
        ..strokeCap = StrokeCap.round,
    );

    canvas.drawPath(body, white);
    canvas.drawPath(
      body,
      Paint()
        ..color = AppColors.primary
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );

    canvas.drawRRect(pill(0.67, 0.13, 0.20), primary);

    final arms = Path()
      ..moveTo(w * 0.36, h * 0.54)
      ..quadraticBezierTo(w * 0.24, h * 0.45, w * 0.28, h * 0.35)
      ..moveTo(w * 0.64, h * 0.54)
      ..quadraticBezierTo(w * 0.76, h * 0.45, w * 0.72, h * 0.35);
    canvas.drawPath(
      arms,
      Paint()
        ..color = AppColors.primary
        ..style = PaintingStyle.stroke
        ..strokeWidth = w * 0.08
        ..strokeCap = StrokeCap.round,
    );

    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(cx, h * 0.55),
        width: w * 0.38,
        height: h * 0.18,
      ),
      primary,
    );

    final helmet = Offset(cx, h * 0.48);
    canvas.drawCircle(helmet, w * 0.12, white);
    canvas.drawCircle(
      helmet,
      w * 0.12,
      Paint()
        ..color = AppColors.primary
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );
    canvas.drawArc(
      Rect.fromCircle(center: helmet, radius: w * 0.08),
      -math.pi * 0.8,
      math.pi * 0.6,
      false,
      Paint()
        ..color = Colors.black87
        ..style = PaintingStyle.stroke
        ..strokeWidth = w * 0.045
        ..strokeCap = StrokeCap.round,
    );

    canvas.drawCircle(
      Offset(cx, h * 0.265),
      w * 0.035,
      Paint()..color = AppColors.warning,
    );
  }

  @override
  bool shouldRepaint(covariant _BikePainter oldDelegate) => false;
}
