import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';

/// Kategori alat makeup.
enum Tool { lipstick, blush, eyeshadow, eyeliner, brow }

extension ToolInfo on Tool {
  String get label => switch (this) {
        Tool.lipstick => 'Lipstik',
        Tool.blush => 'Blusher',
        Tool.eyeshadow => 'Eyeshadow',
        Tool.eyeliner => 'Eyeliner',
        Tool.brow => 'Kening',
      };

  IconData get icon => switch (this) {
        Tool.lipstick => Icons.favorite,
        Tool.blush => Icons.face_retouching_natural,
        Tool.eyeshadow => Icons.remove_red_eye,
        Tool.eyeliner => Icons.edit,
        Tool.brow => Icons.horizontal_rule,
      };

  List<Color> get palette => switch (this) {
        Tool.lipstick => const [
            Color(0xFFD32F2F),
            Color(0xFFE91E63),
            Color(0xFFAD1457),
            Color(0xFFFF7043),
            Color(0xFF8E24AA),
            Color(0xFF6D2E2E),
          ],
        Tool.blush => const [
            Color(0xFFFF8A80),
            Color(0xFFF06292),
            Color(0xFFFFAB91),
            Color(0xFFCE93D8),
            Color(0xFFE57373),
          ],
        Tool.eyeshadow => const [
            Color(0xFF7E57C2),
            Color(0xFF26A69A),
            Color(0xFFFFB300),
            Color(0xFF42A5F5),
            Color(0xFFEC407A),
            Color(0xFF8D6E63),
          ],
        Tool.eyeliner => const [
            Color(0xFF111111),
            Color(0xFF4E342E),
            Color(0xFF1A237E),
            Color(0xFF004D40),
          ],
        Tool.brow => const [
            Color(0xFF212121),
            Color(0xFF4E342E),
            Color(0xFF8D6E63),
          ],
      };
}

/// Pilihan makeup semasa. Setiap alat: warna (null = tiada) dan keamatan.
class MakeupLook extends ChangeNotifier {
  final Map<Tool, Color?> colors = {for (final t in Tool.values) t: null};
  final Map<Tool, double> intensity = {
    Tool.lipstick: 0.75,
    Tool.blush: 0.5,
    Tool.eyeshadow: 0.6,
    Tool.eyeliner: 0.9,
    Tool.brow: 0.6,
  };

  void setColor(Tool t, Color? c) {
    colors[t] = c;
    notifyListeners();
  }

  void setIntensity(Tool t, double v) {
    intensity[t] = v;
    notifyListeners();
  }

  void clearAll() {
    for (final t in Tool.values) {
      colors[t] = null;
    }
    notifyListeners();
  }

  int get toolsUsed => colors.values.where((c) => c != null).length;
}

// ---------------------------------------------------------------------------
// Pemetaan koordinat: ML Kit (piksel imej) -> skrin
// ---------------------------------------------------------------------------

class CoordMapper {
  CoordMapper({
    required this.canvas,
    required this.image,
    required this.rotation,
    required this.lens,
  });

  final Size canvas;
  final Size image; // saiz mentah CameraImage
  final InputImageRotation rotation;
  final CameraLensDirection lens;

  double _x(double x) {
    switch (rotation) {
      case InputImageRotation.rotation90deg:
        return x * canvas.width / (Platform.isIOS ? image.width : image.height);
      case InputImageRotation.rotation270deg:
        return canvas.width -
            x * canvas.width / (Platform.isIOS ? image.width : image.height);
      case InputImageRotation.rotation0deg:
      case InputImageRotation.rotation180deg:
        return lens == CameraLensDirection.back
            ? x * canvas.width / image.width
            : canvas.width - x * canvas.width / image.width;
    }
  }

  double _y(double y) {
    switch (rotation) {
      case InputImageRotation.rotation90deg:
      case InputImageRotation.rotation270deg:
        return y * canvas.height / (Platform.isIOS ? image.height : image.width);
      case InputImageRotation.rotation0deg:
      case InputImageRotation.rotation180deg:
        return y * canvas.height / image.height;
    }
  }

  Offset pt(math.Point<int> p) => Offset(_x(p.x.toDouble()), _y(p.y.toDouble()));
  List<Offset> pts(List<math.Point<int>>? l) =>
      l == null ? const [] : l.map(pt).toList();
}

// ---------------------------------------------------------------------------
// Pelukis makeup
// ---------------------------------------------------------------------------

class MakeupPainter extends CustomPainter {
  MakeupPainter({
    required this.faces,
    required this.imageSize,
    required this.rotation,
    required this.lens,
    required this.look,
  }) : super(repaint: look);

  final List<Face> faces;
  final Size imageSize;
  final InputImageRotation rotation;
  final CameraLensDirection lens;
  final MakeupLook look;

  Path _poly(List<Offset> p, {bool close = true}) {
    final path = Path();
    if (p.isEmpty) return path;
    path.moveTo(p.first.dx, p.first.dy);
    for (var i = 1; i < p.length; i++) {
      path.lineTo(p[i].dx, p[i].dy);
    }
    if (close) path.close();
    return path;
  }

  /// Laluan melengkung (lebih lembut) melalui titik menggunakan titik tengah.
  Path _smooth(List<Offset> p) {
    final path = Path();
    if (p.length < 3) return _poly(p);
    final mid0 = (p[0] + p[1]) / 2;
    path.moveTo(mid0.dx, mid0.dy);
    for (var i = 1; i < p.length; i++) {
      final a = p[i];
      final b = p[(i + 1) % p.length];
      final m = (a + b) / 2;
      path.quadraticBezierTo(a.dx, a.dy, m.dx, m.dy);
    }
    path.close();
    return path;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (faces.isEmpty) return;
    final map = CoordMapper(
        canvas: size, image: imageSize, rotation: rotation, lens: lens);

    for (final face in faces) {
      final faceW = (map.pt(math.Point(face.boundingBox.right.toInt(),
                      face.boundingBox.top.toInt())) -
                  map.pt(math.Point(face.boundingBox.left.toInt(),
                      face.boundingBox.top.toInt())))
              .distance;

      _eyeshadow(canvas, face, map, faceW);
      _blush(canvas, face, map, faceW);
      _brows(canvas, face, map);
      _eyeliner(canvas, face, map, faceW);
      _lips(canvas, face, map);
    }
  }

  Color _c(Tool t) =>
      look.colors[t]!.withValues(alpha: look.intensity[t]!.clamp(0.05, 1.0));

  void _lips(Canvas canvas, Face face, CoordMapper map) {
    final color = look.colors[Tool.lipstick];
    if (color == null) return;
    final upTop = map.pts(face.contours[FaceContourType.upperLipTop]?.points);
    final upBot = map.pts(face.contours[FaceContourType.upperLipBottom]?.points);
    final loTop = map.pts(face.contours[FaceContourType.lowerLipTop]?.points);
    final loBot = map.pts(face.contours[FaceContourType.lowerLipBottom]?.points);
    if (upTop.isEmpty || loBot.isEmpty) return;

    final outer = _smooth([...upTop, ...loBot.reversed]);
    final inner = _smooth([...upBot, ...loTop.reversed]);
    final lips = Path.combine(PathOperation.difference, outer, inner);

    final paint = Paint()
      ..color = _c(Tool.lipstick)
      ..style = PaintingStyle.fill
      ..blendMode = BlendMode.srcOver
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.2);
    canvas.drawPath(lips, paint);

    // Kilau halus pada bibir bawah.
    if (loBot.length > 4) {
      final c = loBot[loBot.length ~/ 2];
      canvas.drawCircle(
        c + const Offset(0, -4),
        3,
        Paint()
          ..color = Colors.white.withValues(alpha: 0.25)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
      );
    }
  }

  void _blush(Canvas canvas, Face face, CoordMapper map, double faceW) {
    final color = look.colors[Tool.blush];
    if (color == null) return;
    final radius = faceW * 0.20;
    for (final type in [FaceLandmarkType.leftCheek, FaceLandmarkType.rightCheek]) {
      final lm = face.landmarks[type];
      if (lm == null) continue;
      final c = map.pt(lm.position);
      final shader = ui.Gradient.radial(
        c,
        radius,
        [
          color.withValues(alpha: look.intensity[Tool.blush]! * 0.6),
          color.withValues(alpha: 0),
        ],
      );
      canvas.drawCircle(c, radius, Paint()..shader = shader);
    }
  }

  void _eyeshadow(Canvas canvas, Face face, CoordMapper map, double faceW) {
    final color = look.colors[Tool.eyeshadow];
    if (color == null) return;
    for (final type in [FaceContourType.leftEye, FaceContourType.rightEye]) {
      final eye = map.pts(face.contours[type]?.points);
      if (eye.isEmpty) continue;
      final rect = _bounds(eye);
      // Bentuk bujur di atas kelopak mata, lebih besar daripada mata.
      final center = rect.center + Offset(0, -rect.height * 0.9);
      final oval = Rect.fromCenter(
        center: center,
        width: rect.width * 1.35,
        height: rect.height * 2.4,
      );
      final r = oval.width / 2;
      final shader = ui.Gradient.radial(
        Offset.zero,
        r,
        [
          color.withValues(alpha: look.intensity[Tool.eyeshadow]! * 0.75),
          color.withValues(alpha: 0),
        ],
        const [0.35, 1.0],
      );
      // Hadkan kepada kawasan di atas garis mata supaya tidak menutup bola mata.
      canvas.save();
      final eyePath = _smooth(eye);
      canvas.clipPath(
        Path.combine(PathOperation.difference, Path()..addRect(oval.inflate(4)), eyePath),
      );
      // Lukis bulatan beralun, kemudian regangkan menjadi bujur.
      canvas.translate(oval.center.dx, oval.center.dy);
      canvas.scale(1, oval.height / oval.width);
      canvas.drawCircle(Offset.zero, r, Paint()..shader = shader);
      canvas.restore();
    }
  }

  void _eyeliner(Canvas canvas, Face face, CoordMapper map, double faceW) {
    final color = look.colors[Tool.eyeliner];
    if (color == null) return;
    for (final type in [FaceContourType.leftEye, FaceContourType.rightEye]) {
      final eye = map.pts(face.contours[type]?.points);
      if (eye.length < 6) continue;
      canvas.drawPath(
        _smooth(eye),
        Paint()
          ..color = _c(Tool.eyeliner)
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.5, faceW * 0.012)
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  void _brows(Canvas canvas, Face face, CoordMapper map) {
    final color = look.colors[Tool.brow];
    if (color == null) return;
    for (final pair in [
      [FaceContourType.leftEyebrowTop, FaceContourType.leftEyebrowBottom],
      [FaceContourType.rightEyebrowTop, FaceContourType.rightEyebrowBottom],
    ]) {
      final top = map.pts(face.contours[pair[0]]?.points);
      final bot = map.pts(face.contours[pair[1]]?.points);
      if (top.isEmpty || bot.isEmpty) continue;
      final path = _smooth([...top, ...bot.reversed]);
      canvas.drawPath(
        path,
        Paint()
          ..color = _c(Tool.brow)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5),
      );
    }
  }

  Rect _bounds(List<Offset> p) {
    var l = p.first.dx, r = p.first.dx, t = p.first.dy, b = p.first.dy;
    for (final o in p) {
      l = math.min(l, o.dx);
      r = math.max(r, o.dx);
      t = math.min(t, o.dy);
      b = math.max(b, o.dy);
    }
    return Rect.fromLTRB(l, t, r, b);
  }

  @override
  bool shouldRepaint(covariant MakeupPainter old) =>
      old.faces != faces || old.lens != lens || old.rotation != rotation;
}
