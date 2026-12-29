import 'package:flutter/material.dart';

import '../../../../core/utils/constants/colors.dart';
import '../../../device/esp32_server_service.dart';

class Esp32DisplayDialog extends StatefulWidget {
  const Esp32DisplayDialog({super.key, required this.initialConfig});

  final Esp32DisplayConfig initialConfig;

  @override
  State<Esp32DisplayDialog> createState() => _Esp32DisplayDialogState();
}

class _Esp32DisplayDialogState extends State<Esp32DisplayDialog> {
  late Esp32RenderMode _mode = widget.initialConfig.mode;
  late Esp32Vehicle _vehicle = widget.initialConfig.vehicle;
  late Esp32ImageResolution _resolution = widget.initialConfig.resolution;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('ESP32 display'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Map style', style: theme.textTheme.titleSmall),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _ModeCard(
                    mode: Esp32RenderMode.image,
                    selected: _mode == Esp32RenderMode.image,
                    darkTheme: theme.brightness == Brightness.dark,
                    onTap: () => setState(() => _mode = Esp32RenderMode.image),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _ModeCard(
                    mode: Esp32RenderMode.vector,
                    selected: _mode == Esp32RenderMode.vector,
                    darkTheme: theme.brightness == Brightness.dark,
                    onTap: () => setState(() => _mode = Esp32RenderMode.vector),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            Text('Vehicle', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            SegmentedButton<Esp32Vehicle>(
              segments: const [
                ButtonSegment(
                  value: Esp32Vehicle.car,
                  icon: Icon(Icons.directions_car_filled_outlined),
                  label: Text('Car'),
                ),
                ButtonSegment(
                  value: Esp32Vehicle.bike,
                  icon: Icon(Icons.two_wheeler_rounded),
                  label: Text('Bike'),
                ),
              ],
              selected: {_vehicle},
              onSelectionChanged: (values) =>
                  setState(() => _vehicle = values.first),
            ),
            if (_mode == Esp32RenderMode.image) ...[
              const SizedBox(height: 18),
              Text('Image detail', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              SegmentedButton<Esp32ImageResolution>(
                segments: const [
                  ButtonSegment(
                    value: Esp32ImageResolution.low,
                    label: Text('Smooth'),
                  ),
                  ButtonSegment(
                    value: Esp32ImageResolution.high,
                    label: Text('Detailed'),
                  ),
                ],
                selected: {_resolution},
                onSelectionChanged: (values) =>
                    setState(() => _resolution = values.first),
              ),
              const SizedBox(height: 4),
              Text(
                _resolution == Esp32ImageResolution.low
                    ? '120 × 140 • faster updates'
                    : '160 × 186 • more detail, may update slower',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(
            Esp32DisplayConfig(
              mode: _mode,
              vehicle: _vehicle,
              resolution: _resolution,
            ),
          ),
          child: const Text('OK'),
        ),
      ],
    );
  }
}

class _ModeCard extends StatelessWidget {
  const _ModeCard({
    required this.mode,
    required this.selected,
    required this.darkTheme,
    required this.onTap,
  });

  final Esp32RenderMode mode;
  final bool selected;
  final bool darkTheme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final imageMode = mode == Esp32RenderMode.image;
    final colors = Theme.of(context).colorScheme;
    final color = selected ? colors.primary : colors.onSurfaceVariant;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.all(7),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected
                ? AppColors.primary
                : colors.outlineVariant,
            width: selected ? 2 : 1,
          ),
          color: selected ? colors.primary.withValues(alpha: 0.08) : null,
        ),
        child: Column(
          children: [
            SizedBox(
              width: double.infinity,
              height: 78,
              child: CustomPaint(
                painter: _MapStylePreviewPainter(
                  vector: !imageMode,
                  darkTheme: darkTheme,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(
                  selected
                      ? Icons.radio_button_checked
                      : Icons.radio_button_off,
                  size: 16,
                  color: color,
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    imageMode ? 'Street map' : 'Vector route',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: selected ? colors.primary : colors.onSurface,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _MapStylePreviewPainter extends CustomPainter {
  const _MapStylePreviewPainter({
    required this.vector,
    required this.darkTheme,
  });

  final bool vector;
  final bool darkTheme;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final background = vector
        ? (darkTheme ? const Color(0xFF151B24) : const Color(0xFFF5F3EE))
        : const Color(0xFFF2EEE5);
    canvas.drawRRect(
      RRect.fromRectAndRadius(bounds, const Radius.circular(9)),
      Paint()..color = background,
    );
    if (!vector) {
      final building = Paint()..color = const Color(0xFFD6D0C6);
      for (var row = 0; row < 3; row++) {
        for (var col = 0; col < 5; col++) {
          final left = 6.0 + col * 27 + (row.isOdd ? 6 : 0);
          final top = 5.0 + row * 23;
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(left, top, 13 + (col % 2) * 5, 9),
              const Radius.circular(1),
            ),
            building,
          );
        }
      }
      _line(
        canvas,
        [Offset(0, 53), Offset(37, 45), Offset(72, 48), Offset(size.width, 29)],
        const Color(0xFFFFFFFF),
        10,
      );
      _line(
        canvas,
        [
          Offset(25, 0),
          Offset(42, 28),
          Offset(50, 51),
          Offset(64, size.height),
        ],
        const Color(0xFFFFFFFF),
        8,
      );
      _label(canvas, 'MARKET', Offset(6, 7), const Color(0xFF60665E));
      _label(
        canvas,
        'ROAD 4',
        Offset(size.width - 43, 58),
        const Color(0xFF60665E),
      );
    } else {
      _line(
        canvas,
        [Offset(0, 51), Offset(37, 44), Offset(73, 48), Offset(size.width, 28)],
        darkTheme ? const Color(0xFF69717D) : const Color(0xFFB9B9B9),
        4,
      );
      _line(
        canvas,
        [
          Offset(24, 0),
          Offset(42, 28),
          Offset(50, 51),
          Offset(65, size.height),
        ],
        darkTheme ? const Color(0xFF69717D) : const Color(0xFFB9B9B9),
        3,
      );
      _line(
        canvas,
        [Offset(0, 19), Offset(32, 24), Offset(69, 14), Offset(size.width, 57)],
        darkTheme ? const Color(0xFF3A424D) : const Color(0xFF8C8C91),
        2,
      );
    }
    _line(
      canvas,
      [
        Offset(4, 64),
        Offset(31, 53),
        Offset(48, 35),
        Offset(71, 38),
        Offset(size.width - 8, 13),
      ],
      const Color(0xFF2168F3),
      4,
    );
    final marker = Offset(size.width * 0.42, size.height * 0.54);
    canvas.drawCircle(marker, 6, Paint()..color = Colors.white);
    canvas.drawCircle(marker, 4.4, Paint()..color = const Color(0xFF2468EE));
    final arrow = Path()
      ..moveTo(marker.dx, marker.dy - 4)
      ..lineTo(marker.dx - 2.7, marker.dy + 2.5)
      ..lineTo(marker.dx + 2.7, marker.dy + 2.5)
      ..close();
    canvas.drawPath(arrow, Paint()..color = Colors.white);
  }

  void _line(Canvas canvas, List<Offset> points, Color color, double width) {
    final path = Path()..moveTo(points.first.dx, points.first.dy);
    for (final point in points.skip(1)) {
      path.lineTo(point.dx, point.dy);
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..strokeWidth = width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke,
    );
  }

  void _label(Canvas canvas, String text, Offset offset, Color color) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: 7,
          fontWeight: FontWeight.w600,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(canvas, offset);
  }

  @override
  bool shouldRepaint(covariant _MapStylePreviewPainter oldDelegate) =>
      oldDelegate.vector != vector || oldDelegate.darkTheme != darkTheme;
}
