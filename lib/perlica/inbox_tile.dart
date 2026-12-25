import 'package:flutter/material.dart';
import 'package:luna/theme/luna_prism.dart' as prism;

/// Fallback inbox entry for the independent mobile or legacy V3 conversation.
class PerlicaInboxTile extends StatelessWidget {
  const PerlicaInboxTile({
    super.key,
    required this.onTap,
    required this.ink,
    required this.accent,
    required this.isLight,
    required this.showDivider,
    this.pocketMode = false,
    this.pocketStatus,
    this.registrationStatus,
  });

  static const Key tileKey = Key('perlica_inbox_tile');

  final VoidCallback onTap;
  final Color ink;
  final Color accent;
  final bool isLight;
  final bool showDivider;
  final bool pocketMode;
  final String? pocketStatus;
  final String? registrationStatus;

  @override
  Widget build(BuildContext context) {
    final Color secondary = ink.withValues(alpha: isLight ? 0.58 : 0.56);
    final Color divider = ink.withValues(alpha: isLight ? 0.085 : 0.09);
    final pocketSubtitle = [
      pocketStatus ?? '私聊模型独立设置',
      if (registrationStatus case final status? when status.isNotEmpty) status,
    ].join(' · ');
    return Semantics(
      button: true,
      label: pocketMode ? '小佩私聊' : '小佩 · 电脑 V3，会话入口，非在线状态',
      child: prism.PressSurface(
        fill: const Color(0x00000000),
        shape: const RoundedRectangleBorder(),
        inkColor: ink,
        onPressed: onTap,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Row(
                children: <Widget>[
                  _PerlicaMoonMark(color: accent),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                pocketMode ? '小佩' : '小佩 · 电脑 V3',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: ink,
                                  fontSize: 16.2,
                                  fontWeight: FontWeight.w600,
                                  height: 1.25,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: accent.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                pocketMode ? '私聊' : '电脑会话',
                                style: TextStyle(
                                  color: accent,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  height: 1.2,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 5),
                        Text(
                          pocketMode
                              ? pocketSubtitle
                              : '通过 Luna 原生入口打开 · 连接状态以会话内显示为准',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: secondary,
                            fontSize: 12.5,
                            height: 1.25,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 79, right: 16),
              child: Divider(
                height: 0.6,
                thickness: 0.6,
                color: showDivider ? divider : Colors.transparent,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PerlicaMoonMark extends StatelessWidget {
  const _PerlicaMoonMark({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 50,
    child: CustomPaint(painter: _OrbitMoonPainter(color)),
  );
}

class _OrbitMoonPainter extends CustomPainter {
  const _OrbitMoonPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.35
      ..color = color.withValues(alpha: 0.72);
    canvas.drawOval(
      Rect.fromCenter(center: center, width: 43, height: 25),
      paint,
    );
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(-0.55);
    canvas.drawOval(
      Rect.fromCenter(center: Offset.zero, width: 35, height: 18),
      paint,
    );
    canvas.restore();

    final moonPath = Path()
      ..moveTo(29, 12)
      ..cubicTo(23, 8, 23, 0, 29, -4)
      ..cubicTo(19, -4, 14, 3, 16, 10)
      ..cubicTo(18, 17, 26, 19, 32, 14)
      ..cubicTo(31, 13, 30, 12, 29, 12)
      ..close();
    canvas.save();
    canvas.translate(center.dx - 25, center.dy - 13);
    canvas.drawPath(moonPath, Paint()..color = color);
    canvas.restore();
    canvas.drawCircle(
      Offset(center.dx + 18, center.dy - 8),
      1.8,
      Paint()..color = color.withValues(alpha: 0.8),
    );
  }

  @override
  bool shouldRepaint(covariant _OrbitMoonPainter oldDelegate) =>
      oldDelegate.color != color;
}
