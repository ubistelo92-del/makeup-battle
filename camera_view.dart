import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';

import 'makeup.dart';

/// Paparan kamera + pengesanan muka + makeup. Guna [MakeupCameraState.capture]
/// untuk ambil foto (termasuk makeup) sebagai PNG.
class MakeupCamera extends StatefulWidget {
  const MakeupCamera({super.key, required this.look});
  final MakeupLook look;

  @override
  State<MakeupCamera> createState() => MakeupCameraState();
}

class MakeupCameraState extends State<MakeupCamera> with WidgetsBindingObserver {
  final GlobalKey _boundaryKey = GlobalKey();
  CameraController? _controller;
  List<CameraDescription> _cameras = [];
  int _camIndex = 0;
  late final FaceDetector _detector = FaceDetector(
    options: FaceDetectorOptions(
      enableContours: true,
      enableLandmarks: true,
      performanceMode: FaceDetectorMode.fast,
    ),
  );
  bool _busy = false;
  List<Face> _faces = [];
  Size _imageSize = Size.zero;
  InputImageRotation _rotation = InputImageRotation.rotation0deg;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _init();
  }

  Future<void> _init() async {
    try {
      _cameras = await availableCameras();
      if (_cameras.isEmpty) {
        setState(() => _error = 'Tiada kamera dijumpai.');
        return;
      }
      // Mula dengan kamera depan jika ada.
      final front = _cameras.indexWhere(
          (c) => c.lensDirection == CameraLensDirection.front);
      _camIndex = front >= 0 ? front : 0;
      await _start();
    } catch (e) {
      if (mounted) setState(() => _error = 'Kamera gagal dibuka: $e');
    }
  }

  Future<void> _start() async {
    final old = _controller;
    _controller = null;
    if (mounted) setState(() => _faces = []);
    await old?.stopImageStream().catchError((_) {});
    await old?.dispose();

    final cam = _cameras[_camIndex];
    final c = CameraController(
      cam,
      ResolutionPreset.medium,
      enableAudio: false,
      imageFormatGroup: ImageFormatGroup.nv21, // Android
    );
    await c.initialize();
    await c.lockCaptureOrientation(DeviceOrientation.portraitUp);
    await c.startImageStream(_onFrame);
    if (!mounted) return;
    setState(() => _controller = c);
  }

  Future<void> switchCamera() async {
    if (_cameras.length < 2) return;
    _camIndex = (_camIndex + 1) % _cameras.length;
    await _start();
  }

  Future<void> _onFrame(CameraImage image) async {
    if (_busy) return;
    _busy = true;
    try {
      final cam = _cameras[_camIndex];
      final rotation =
          InputImageRotationValue.fromRawValue(cam.sensorOrientation);
      final format = InputImageFormatValue.fromRawValue(image.format.raw);
      if (rotation == null ||
          format == null ||
          image.planes.length != 1) {
        return;
      }
      final input = InputImage.fromBytes(
        bytes: image.planes.first.bytes,
        metadata: InputImageMetadata(
          size: Size(image.width.toDouble(), image.height.toDouble()),
          rotation: rotation,
          format: format,
          bytesPerRow: image.planes.first.bytesPerRow,
        ),
      );
      final faces = await _detector.processImage(input);
      if (!mounted) return;
      setState(() {
        _faces = faces;
        _imageSize = Size(image.width.toDouble(), image.height.toDouble());
        _rotation = rotation;
      });
    } catch (_) {
      // abaikan bingkai yang gagal
    } finally {
      _busy = false;
    }
  }

  /// Tangkap foto (paparan kamera + makeup) sebagai PNG.
  Future<Uint8List?> capture({double pixelRatio = 1.0}) async {
    final ctx = _boundaryKey.currentContext;
    if (ctx == null) return null;
    final boundary = ctx.findRenderObject() as RenderRepaintBoundary;
    final ui.Image img = await boundary.toImage(pixelRatio: pixelRatio);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    return data?.buffer.asUint8List();
  }

  bool get hasFace => _faces.isNotEmpty;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    if (state == AppLifecycleState.inactive) {
      c.stopImageStream().catchError((_) {});
      c.dispose();
      _controller = null;
    } else if (state == AppLifecycleState.resumed) {
      _start();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller?.stopImageStream().catchError((_) {});
    _controller?.dispose();
    _detector.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Center(
          child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(_error!, textAlign: TextAlign.center),
      ));
    }
    final c = _controller;
    if (c == null || !c.value.isInitialized) {
      return const Center(child: CircularProgressIndicator());
    }
    final lens = _cameras[_camIndex].lensDirection;
    return Center(
      child: AspectRatio(
        aspectRatio: 1 / c.value.aspectRatio,
        child: RepaintBoundary(
          key: _boundaryKey,
          child: Stack(
            fit: StackFit.expand,
            children: [
              CameraPreview(c),
              if (_imageSize != Size.zero)
                CustomPaint(
                  painter: MakeupPainter(
                    faces: _faces,
                    imageSize: _imageSize,
                    rotation: _rotation,
                    lens: lens,
                    look: widget.look,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
