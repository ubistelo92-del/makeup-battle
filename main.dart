import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:network_info_plus/network_info_plus.dart';

// ===== net.dart =====
const int kPort = 4040;

/// Mesej antara hos dan pemain. Format: baris JSON, dipisahkan '\n'.
/// Foto dihantar sebagai base64 dalam medan "img".
class Peer {
  Peer(this.socket) {
    socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
      (line) {
        try {
          _in.add(jsonDecode(line) as Map<String, dynamic>);
        } catch (_) {}
      },
      onDone: () => _in.close(),
      onError: (_) => _in.close(),
      cancelOnError: true,
    );
  }

  final Socket socket;
  final StreamController<Map<String, dynamic>> _in =
      StreamController<Map<String, dynamic>>.broadcast();
  String name = '';
  String id = '';

  Stream<Map<String, dynamic>> get messages => _in.stream;

  void send(Map<String, dynamic> m) {
    try {
      socket.write('${jsonEncode(m)}\n');
    } catch (_) {}
  }

  void close() {
    try {
      socket.destroy();
    } catch (_) {}
  }
}

class PlayerInfo {
  PlayerInfo(this.id, this.name);
  final String id;
  final String name;
  Uint8List? photo;
  int votes = 0;
}

enum Phase { lobby, playing, voting, results }

/// Keadaan permainan yang dikongsi (hos ialah sumber kebenaran).
class GameState extends ChangeNotifier {
  Phase phase = Phase.lobby;
  String theme = '';
  int durationSec = 120;
  int endsAtMs = 0;
  final Map<String, PlayerInfo> players = {};
  String myId = '';
  String? votedFor;

  void reset() {
    phase = Phase.lobby;
    theme = '';
    for (final p in players.values) {
      p.photo = null;
      p.votes = 0;
    }
    votedFor = null;
    notifyListeners();
  }

  void changed() => notifyListeners();
}

/// Hos: satu telefon bukak hotspot, jalankan server ini.
class HostService {
  HostService(this.state, this.hostName);

  final GameState state;
  final String hostName;
  ServerSocket? _server;
  final List<Peer> _peers = [];
  Timer? _ticker;

  Future<void> start() async {
    _server = await ServerSocket.bind(InternetAddress.anyIPv4, kPort,
        shared: true);
    state.myId = 'host';
    state.players['host'] = PlayerInfo('host', hostName);
    state.changed();
    _server!.listen(_onClient);
  }

  void _onClient(Socket s) {
    final peer = Peer(s);
    peer.messages.listen((m) => _onMessage(peer, m), onDone: () {
      _peers.remove(peer);
      if (peer.id.isNotEmpty && state.phase == Phase.lobby) {
        state.players.remove(peer.id);
      }
      _broadcastState();
      state.changed();
    });
  }

  void _onMessage(Peer peer, Map<String, dynamic> m) {
    switch (m['t']) {
      case 'join':
        if (state.phase != Phase.lobby) {
          peer.send({'t': 'error', 'msg': 'Permainan sudah bermula.'});
          peer.close();
          return;
        }
        peer.id = 'p${_peers.length + 1}_${DateTime.now().millisecondsSinceEpoch % 10000}';
        peer.name = (m['name'] as String? ?? 'Pemain').trim();
        if (peer.name.isEmpty) peer.name = 'Pemain';
        _peers.add(peer);
        state.players[peer.id] = PlayerInfo(peer.id, peer.name);
        peer.send({'t': 'welcome', 'id': peer.id});
        _broadcastState();
        state.changed();
        break;
      case 'photo':
        final p = state.players[peer.id];
        if (p != null && state.phase == Phase.playing) {
          p.photo = base64Decode(m['img'] as String);
          state.changed();
          _checkAllSubmitted();
        }
        break;
      case 'vote':
        _registerVote(peer.id, m['for'] as String?);
        break;
    }
  }

  void hostSubmitPhoto(Uint8List bytes) {
    final p = state.players['host'];
    if (p == null || state.phase != Phase.playing) return;
    p.photo = bytes;
    state.changed();
    _checkAllSubmitted();
  }

  void hostVote(String target) => _registerVote('host', target);

  final Map<String, String> _votes = {};

  void _registerVote(String voter, String? target) {
    if (state.phase != Phase.voting) return;
    if (target == null || target == voter) return; // tak boleh undi diri sendiri
    if (!state.players.containsKey(target)) return;
    _votes[voter] = target;
    if (voter == 'host') state.votedFor = target;
    state.changed();
    if (_votes.length >= state.players.length) _finishVoting();
  }

  void startGame(String theme, int seconds) {
    if (state.phase != Phase.lobby) return;
    state.theme = theme;
    state.durationSec = seconds;
    state.phase = Phase.playing;
    state.endsAtMs =
        DateTime.now().millisecondsSinceEpoch + seconds * 1000;
    _votes.clear();
    state.votedFor = null;
    _broadcastState();
    state.changed();
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      state.changed();
      // Beri tempoh 4 saat selepas masa tamat supaya foto auto-hantar sempat sampai.
      if (state.phase == Phase.playing &&
          DateTime.now().millisecondsSinceEpoch >= state.endsAtMs + 4000) {
        _startVoting();
      }
    });
  }

  void _checkAllSubmitted() {
    if (state.players.values.every((p) => p.photo != null)) _startVoting();
  }

  void _startVoting() {
    if (state.phase != Phase.playing) return;
    // Mod latihan: seorang sahaja, terus ke keputusan.
    if (state.players.length == 1) {
      _finishVoting();
      return;
    }
    state.phase = Phase.voting;
    _broadcastState(withPhotos: true);
    state.changed();
  }

  void _finishVoting() {
    for (final p in state.players.values) {
      p.votes = 0;
    }
    for (final t in _votes.values) {
      state.players[t]?.votes += 1;
    }
    state.phase = Phase.results;
    _ticker?.cancel();
    _broadcastState(withPhotos: true);
    state.changed();
  }

  void forceFinishVoting() {
    if (state.phase == Phase.voting) _finishVoting();
  }

  void playAgain() {
    state.reset();
    _votes.clear();
    _broadcastState();
  }

  void _broadcastState({bool withPhotos = false}) {
    final msg = {
      't': 'state',
      'phase': state.phase.name,
      'theme': state.theme,
      // Hantar baki masa (bukan masa mutlak) supaya jam telefon yang tak sama tak jadi masalah.
      'remainingMs': state.endsAtMs - DateTime.now().millisecondsSinceEpoch,
      'players': [
        for (final p in state.players.values)
          {
            'id': p.id,
            'name': p.name,
            'votes': p.votes,
            if (withPhotos && p.photo != null) 'img': base64Encode(p.photo!),
          }
      ],
    };
    for (final peer in _peers) {
      peer.send(msg);
    }
  }

  Future<void> stop() async {
    _ticker?.cancel();
    for (final p in _peers) {
      p.close();
    }
    await _server?.close();
  }
}

/// Pemain: sambung ke IP hos (gateway hotspot).
class ClientService {
  ClientService(this.state, this.playerName);

  final GameState state;
  final String playerName;
  Peer? _peer;
  String? lastError;

  Future<void> connect(String hostIp) async {
    final s = await Socket.connect(hostIp, kPort,
        timeout: const Duration(seconds: 6));
    final peer = Peer(s);
    _peer = peer;
    peer.messages.listen(_onMessage, onDone: () {
      lastError ??= 'Sambungan terputus.';
      state.changed();
    });
    peer.send({'t': 'join', 'name': playerName});
  }

  void _onMessage(Map<String, dynamic> m) {
    switch (m['t']) {
      case 'welcome':
        state.myId = m['id'] as String;
        break;
      case 'error':
        lastError = m['msg'] as String?;
        break;
      case 'state':
        final newPhase =
            Phase.values.firstWhere((e) => e.name == m['phase']);
        if (newPhase == Phase.lobby && state.phase != Phase.lobby) {
          state.votedFor = null;
        }
        state.phase = newPhase;
        state.theme = m['theme'] as String? ?? '';
        state.endsAtMs = DateTime.now().millisecondsSinceEpoch +
            (m['remainingMs'] as int? ?? 0);
        final ids = <String>{};
        for (final raw in (m['players'] as List)) {
          final d = raw as Map<String, dynamic>;
          final id = d['id'] as String;
          ids.add(id);
          final p = state.players.putIfAbsent(
              id, () => PlayerInfo(id, d['name'] as String));
          p.votes = d['votes'] as int? ?? 0;
          if (d['img'] != null) p.photo = base64Decode(d['img'] as String);
          if (newPhase == Phase.lobby) p.photo = null;
        }
        state.players.removeWhere((k, _) => !ids.contains(k));
        state.changed();
        break;
    }
  }

  void sendPhoto(Uint8List bytes) =>
      _peer?.send({'t': 'photo', 'img': base64Encode(bytes)});

  void vote(String target) {
    state.votedFor = target;
    _peer?.send({'t': 'vote', 'for': target});
    state.changed();
  }

  void close() => _peer?.close();
}


// ===== makeup.dart =====
/// Semua alat makeup.
enum Tool {
  foundation,
  lipstick,
  blush,
  eyeshadow,
  eyeliner,
  lashes,
  brow,
  contour,
  highlight,
  freckles,
  glitter,
  stickers,
  brush,
}

const List<String> kEmojis = [
  '💖',
  '⭐',
  '✨',
  '🎀',
  '🌸',
  '💎',
  '🦋',
  '🔥',
  '👑',
  '😍',
  '🌈',
  '🍓',
];

extension ToolInfo on Tool {
  String get label => switch (this) {
        Tool.foundation => 'Foundation',
        Tool.lipstick => 'Lipstik',
        Tool.blush => 'Blusher',
        Tool.eyeshadow => 'Eyeshadow',
        Tool.eyeliner => 'Eyeliner',
        Tool.lashes => 'Bulu mata',
        Tool.brow => 'Kening',
        Tool.contour => 'Kontur',
        Tool.highlight => 'Highlighter',
        Tool.freckles => 'Bintik',
        Tool.glitter => 'Glitter',
        Tool.stickers => 'Stiker',
        Tool.brush => 'Berus',
      };

  IconData get icon => switch (this) {
        Tool.foundation => Icons.face,
        Tool.lipstick => Icons.favorite,
        Tool.blush => Icons.face_retouching_natural,
        Tool.eyeshadow => Icons.remove_red_eye,
        Tool.eyeliner => Icons.edit,
        Tool.lashes => Icons.visibility,
        Tool.brow => Icons.horizontal_rule,
        Tool.contour => Icons.contrast,
        Tool.highlight => Icons.wb_sunny,
        Tool.freckles => Icons.grain,
        Tool.glitter => Icons.auto_awesome,
        Tool.stickers => Icons.emoji_emotions,
        Tool.brush => Icons.brush,
      };

  List<Color> get palette => switch (this) {
        Tool.foundation => const [
            Color(0xFFF5D0B5),
            Color(0xFFE8B896),
            Color(0xFFD39B73),
            Color(0xFFB57A55),
            Color(0xFF8D5A3C),
          ],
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
        Tool.lashes => const [
            Color(0xFF111111),
            Color(0xFF4E342E),
          ],
        Tool.brow => const [
            Color(0xFF212121),
            Color(0xFF4E342E),
            Color(0xFF8D6E63),
          ],
        Tool.contour => const [
            Color(0xFF8D5A3C),
            Color(0xFF6D4C41),
            Color(0xFFA1665A),
          ],
        Tool.highlight => const [
            Color(0xFFFFF3D6),
            Color(0xFFFFE082),
            Color(0xFFFFD6E0),
            Color(0xFFE3F2FD),
          ],
        Tool.freckles => const [
            Color(0xFF8D5A3C),
            Color(0xFF6D4C41),
          ],
        Tool.glitter => const [
            Color(0xFFFFD54F),
            Color(0xFFE0E0E0),
            Color(0xFFFF80AB),
            Color(0xFF80D8FF),
            Color(0xFFD1C4E9),
          ],
        Tool.stickers => const <Color>[],
        Tool.brush => const [
            Color(0xFFE91E63),
            Color(0xFFD32F2F),
            Color(0xFFFFEB3B),
            Color(0xFF4CAF50),
            Color(0xFF2196F3),
            Color(0xFF9C27B0),
            Color(0xFFFFFFFF),
            Color(0xFF111111),
          ],
      };

  /// Alat yang dilukis dengan jari (tidak bergantung pada pengesanan muka).
  bool get isManual => this == Tool.stickers || this == Tool.brush;

  String get sliderLabel => isManual ? 'Saiz' : 'Keamatan';
}

/// Tanda yang dilukis/diletak dengan jari. Koordinat dinormalkan (0..1).
abstract class Mark {}

class Stroke extends Mark {
  Stroke(this.color, this.width);
  final Color color;
  final double width; // pecahan lebar kanvas
  final List<Offset> pts = [];
}

class Sticker extends Mark {
  Sticker(this.emoji, this.pos, this.size);
  final String emoji;
  final Offset pos;
  final double size; // pecahan lebar kanvas
}

/// Pilihan makeup semasa.
class MakeupLook extends ChangeNotifier {
  MakeupLook() {
    colors[Tool.brush] = const Color(0xFFE91E63);
  }

  Tool active = Tool.lipstick;
  String emoji = kEmojis.first;

  final Map<Tool, Color?> colors = {for (final t in Tool.values) t: null};
  final Map<Tool, double> intensity = {
    Tool.foundation: 0.5,
    Tool.lipstick: 0.75,
    Tool.blush: 0.5,
    Tool.eyeshadow: 0.6,
    Tool.eyeliner: 0.9,
    Tool.lashes: 0.9,
    Tool.brow: 0.6,
    Tool.contour: 0.5,
    Tool.highlight: 0.7,
    Tool.freckles: 0.8,
    Tool.glitter: 0.8,
    Tool.stickers: 0.5,
    Tool.brush: 0.4,
  };
  final List<Mark> marks = [];

  bool get canUndo => marks.isNotEmpty;

  void setActive(Tool t) {
    active = t;
    notifyListeners();
  }

  void setColor(Tool t, Color? c) {
    colors[t] = c;
    notifyListeners();
  }

  void setIntensity(Tool t, double v) {
    intensity[t] = v;
    notifyListeners();
  }

  void setEmoji(String e) {
    emoji = e;
    notifyListeners();
  }

  void addMark(Mark m) {
    marks.add(m);
    notifyListeners();
  }

  void touch() => notifyListeners();

  void undo() {
    if (marks.isEmpty) return;
    marks.removeLast();
    notifyListeners();
  }

  void clearAll() {
    for (final t in Tool.values) {
      colors[t] = null;
    }
    colors[Tool.brush] = const Color(0xFFE91E63);
    marks.clear();
    notifyListeners();
  }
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

  static const List<FaceContourType> _eyes = [
    FaceContourType.leftEye,
    FaceContourType.rightEye,
  ];

  static const List<FaceLandmarkType> _cheeks = [
    FaceLandmarkType.leftCheek,
    FaceLandmarkType.rightCheek,
  ];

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
    if (faces.isNotEmpty && imageSize != Size.zero) {
      final map = CoordMapper(
          canvas: size, image: imageSize, rotation: rotation, lens: lens);

      for (final face in faces) {
        final box = face.boundingBox;
        final faceW = (map.pt(math.Point(box.right.toInt(), box.top.toInt())) -
                map.pt(math.Point(box.left.toInt(), box.top.toInt())))
            .distance;

        _foundation(canvas, face, map);
        _contour(canvas, face, map, faceW);
        _blush(canvas, face, map, faceW);
        _highlight(canvas, face, map, faceW);
        _eyeshadow(canvas, face, map);
        _glitter(canvas, face, map);
        _brows(canvas, face, map);
        _eyeliner(canvas, face, map, faceW);
        _lashes(canvas, face, map, faceW);
        _lips(canvas, face, map);
        _freckles(canvas, face, map, faceW);
      }
    }
    _marks(canvas, size);
  }

  Color _c(Tool t) =>
      look.colors[t]!.withValues(alpha: look.intensity[t]!.clamp(0.05, 1.0));

  // --- Foundation: warna kulit pada seluruh muka (kecuali mata dan bibir) ---
  void _foundation(Canvas canvas, Face face, CoordMapper map) {
    final color = look.colors[Tool.foundation];
    if (color == null) return;
    final oval = map.pts(face.contours[FaceContourType.face]?.points);
    if (oval.length < 5) return;
    var path = _smooth(oval);
    for (final type in _eyes) {
      final eye = map.pts(face.contours[type]?.points);
      if (eye.length > 4) {
        path = Path.combine(PathOperation.difference, path, _smooth(eye));
      }
    }
    final up = map.pts(face.contours[FaceContourType.upperLipTop]?.points);
    final lo = map.pts(face.contours[FaceContourType.lowerLipBottom]?.points);
    if (up.isNotEmpty && lo.isNotEmpty) {
      path = Path.combine(
          PathOperation.difference, path, _smooth([...up, ...lo.reversed]));
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color.withValues(
            alpha: (look.intensity[Tool.foundation]! * 0.55).clamp(0.05, 1.0))
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5),
    );
  }

  // --- Kontur: bayang gelap di tepi muka ---
  void _contour(Canvas canvas, Face face, CoordMapper map, double faceW) {
    final color = look.colors[Tool.contour];
    if (color == null) return;
    final oval = map.pts(face.contours[FaceContourType.face]?.points);
    if (oval.length < 5) return;
    final facePath = _smooth(oval);
    canvas.save();
    canvas.clipPath(facePath);
    canvas.drawPath(
      facePath,
      Paint()
        ..color = color.withValues(
            alpha: (look.intensity[Tool.contour]! * 0.6).clamp(0.05, 1.0))
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(4.0, faceW * 0.16)
        ..maskFilter =
            MaskFilter.blur(BlurStyle.normal, math.max(2.0, faceW * 0.05)),
    );
    canvas.restore();
  }

  void _blush(Canvas canvas, Face face, CoordMapper map, double faceW) {
    final color = look.colors[Tool.blush];
    if (color == null) return;
    final radius = math.max(8.0, faceW * 0.20);
    for (final type in _cheeks) {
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

  // --- Highlighter: batang hidung dan tulang pipi ---
  void _highlight(Canvas canvas, Face face, CoordMapper map, double faceW) {
    final color = look.colors[Tool.highlight];
    if (color == null) return;
    final a = look.intensity[Tool.highlight]!.clamp(0.05, 1.0);
    final bridge = map.pts(face.contours[FaceContourType.noseBridge]?.points);
    if (bridge.length >= 2) {
      canvas.drawLine(
        bridge.first,
        bridge.last,
        Paint()
          ..color = color.withValues(alpha: a * 0.85)
          ..strokeWidth = math.max(3.0, faceW * 0.05)
          ..strokeCap = StrokeCap.round
          ..maskFilter =
              MaskFilter.blur(BlurStyle.normal, math.max(1.5, faceW * 0.02)),
      );
    }
    for (final type in _cheeks) {
      final lm = face.landmarks[type];
      if (lm == null) continue;
      final c = map.pt(lm.position) + Offset(0, -faceW * 0.07);
      canvas.drawOval(
        Rect.fromCenter(
            center: c, width: faceW * 0.22, height: faceW * 0.09),
        Paint()
          ..color = color.withValues(alpha: a * 0.7)
          ..maskFilter =
              MaskFilter.blur(BlurStyle.normal, math.max(2.0, faceW * 0.03)),
      );
    }
  }

  void _eyeshadow(Canvas canvas, Face face, CoordMapper map) {
    final color = look.colors[Tool.eyeshadow];
    if (color == null) return;
    for (final type in _eyes) {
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
        Path.combine(PathOperation.difference,
            Path()..addRect(oval.inflate(4)), eyePath),
      );
      // Lukis bulatan beralun, kemudian regangkan menjadi bujur.
      canvas.translate(oval.center.dx, oval.center.dy);
      canvas.scale(1, oval.height / oval.width);
      canvas.drawCircle(Offset.zero, r, Paint()..shader = shader);
      canvas.restore();
    }
  }

  // --- Glitter: kerlipan di atas kelopak mata ---
  void _glitter(Canvas canvas, Face face, CoordMapper map) {
    final color = look.colors[Tool.glitter];
    if (color == null) return;
    final t = DateTime.now().millisecondsSinceEpoch / 250.0;
    final base = look.intensity[Tool.glitter]!;
    for (final type in _eyes) {
      final eye = map.pts(face.contours[type]?.points);
      if (eye.isEmpty) continue;
      final rect = _bounds(eye);
      final center = rect.center + Offset(0, -rect.height * 0.9);
      final rx = rect.width * 0.7;
      final ry = rect.height * 1.2;
      final rnd = math.Random(type == FaceContourType.leftEye ? 3 : 5);
      for (var i = 0; i < 18; i++) {
        final ang = rnd.nextDouble() * 2 * math.pi;
        final rad = math.sqrt(rnd.nextDouble());
        final p = center + Offset(math.cos(ang) * rx * rad, math.sin(ang) * ry * rad);
        final tw = 0.35 + 0.65 * (0.5 + 0.5 * math.sin(t + i * 1.7));
        canvas.drawCircle(
          p,
          1.3 + rnd.nextDouble() * 1.7,
          Paint()..color = color.withValues(alpha: (base * tw).clamp(0.0, 1.0)),
        );
      }
    }
  }

  void _eyeliner(Canvas canvas, Face face, CoordMapper map, double faceW) {
    final color = look.colors[Tool.eyeliner];
    if (color == null) return;
    for (final type in _eyes) {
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

  // --- Bulu mata: garis pendek di tepi atas mata ---
  void _lashes(Canvas canvas, Face face, CoordMapper map, double faceW) {
    final color = look.colors[Tool.lashes];
    if (color == null) return;
    for (final type in _eyes) {
      final eye = map.pts(face.contours[type]?.points);
      if (eye.length < 6) continue;
      final cen = _bounds(eye).center;
      final paint = Paint()
        ..color = _c(Tool.lashes)
        ..strokeWidth = math.max(1.2, faceW * 0.008)
        ..strokeCap = StrokeCap.round;
      for (final p in eye) {
        if (p.dy > cen.dy) continue; // hanya tepi atas
        final dir = p - cen;
        final len = dir.distance;
        if (len == 0) continue;
        final u = dir / len;
        final l = faceW * 0.035;
        canvas.drawLine(
            p, p + Offset(u.dx * l, u.dy * l - faceW * 0.015), paint);
      }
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

  // --- Bintik (freckles) pada pipi dan hidung ---
  void _freckles(Canvas canvas, Face face, CoordMapper map, double faceW) {
    final color = look.colors[Tool.freckles];
    if (color == null) return;
    final centers = <Offset>[];
    for (final type in _cheeks) {
      final lm = face.landmarks[type];
      if (lm != null) centers.add(map.pt(lm.position));
    }
    final nose = face.landmarks[FaceLandmarkType.noseBase];
    if (nose != null) {
      centers.add(map.pt(nose.position) + Offset(0, -faceW * 0.05));
    }
    final rnd = math.Random(11);
    final paint = Paint()..color = _c(Tool.freckles);
    for (final c in centers) {
      for (var i = 0; i < 14; i++) {
        final ang = rnd.nextDouble() * 2 * math.pi;
        final rad = math.sqrt(rnd.nextDouble()) * faceW * 0.1;
        canvas.drawCircle(
          c + Offset(math.cos(ang) * rad, math.sin(ang) * rad),
          1.2 + rnd.nextDouble() * 1.6,
          paint,
        );
      }
    }
  }

  // --- Berus dan stiker (dilukis dengan jari) ---
  void _marks(Canvas canvas, Size size) {
    for (final m in look.marks) {
      if (m is Stroke) {
        if (m.pts.isEmpty) continue;
        final w = m.width * size.width;
        if (m.pts.length == 1) {
          canvas.drawCircle(
            Offset(m.pts[0].dx * size.width, m.pts[0].dy * size.height),
            w / 2,
            Paint()..color = m.color,
          );
          continue;
        }
        final path = Path()
          ..moveTo(m.pts[0].dx * size.width, m.pts[0].dy * size.height);
        for (var i = 1; i < m.pts.length; i++) {
          path.lineTo(m.pts[i].dx * size.width, m.pts[i].dy * size.height);
        }
        canvas.drawPath(
          path,
          Paint()
            ..color = m.color
            ..style = PaintingStyle.stroke
            ..strokeWidth = w
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round,
        );
      } else if (m is Sticker) {
        final tp = TextPainter(
          text: TextSpan(
              text: m.emoji, style: TextStyle(fontSize: m.size * size.width)),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(
          canvas,
          Offset(m.pos.dx * size.width - tp.width / 2,
              m.pos.dy * size.height - tp.height / 2),
        );
      }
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


// ===== camera_view.dart =====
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
  String? _frameProblem;
  int _frames = 0;
  Timer? _twinkle;
  Stroke? _currentStroke;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Untuk kesan kerlipan glitter.
    _twinkle = Timer.periodic(const Duration(milliseconds: 120), (_) {
      if (widget.look.colors[Tool.glitter] != null) widget.look.touch();
    });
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
        _frameProblem =
            'Format kamera tidak disokong (${image.format.raw}, ${image.planes.length} plane)';
        if (mounted) setState(() {});
        return;
      }
      _frameProblem = null;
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
      _frames++;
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
    _twinkle?.cancel();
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
    final look = widget.look;
    return Center(
      child: AspectRatio(
        aspectRatio: 1 / c.value.aspectRatio,
        child: LayoutBuilder(builder: (context, box) {
          Offset norm(Offset p) =>
              Offset(p.dx / box.maxWidth, p.dy / box.maxHeight);
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (d) {
              if (look.active == Tool.stickers) {
                look.addMark(Sticker(look.emoji, norm(d.localPosition),
                    0.06 + look.intensity[Tool.stickers]! * 0.2));
              } else if (look.active == Tool.brush) {
                final st = Stroke(look.colors[Tool.brush] ?? Colors.pink,
                    0.01 + look.intensity[Tool.brush]! * 0.05);
                st.pts.add(norm(d.localPosition));
                look.addMark(st);
              }
            },
            onPanStart: (d) {
              if (look.active != Tool.brush) return;
              _currentStroke = Stroke(look.colors[Tool.brush] ?? Colors.pink,
                  0.01 + look.intensity[Tool.brush]! * 0.05)
                ..pts.add(norm(d.localPosition));
              look.addMark(_currentStroke!);
            },
            onPanUpdate: (d) {
              if (look.active != Tool.brush || _currentStroke == null) return;
              _currentStroke!.pts.add(norm(d.localPosition));
              look.touch();
            },
            onPanEnd: (_) => _currentStroke = null,
            child: Stack(
              fit: StackFit.expand,
              children: [
                RepaintBoundary(
                  key: _boundaryKey,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      CameraPreview(c),
                      CustomPaint(
                        painter: MakeupPainter(
                          faces: _faces,
                          imageSize: _imageSize,
                          rotation: _rotation,
                          lens: lens,
                          look: look,
                        ),
                      ),
                    ],
                  ),
                ),
                // Penunjuk status (tidak masuk dalam foto).
                Positioned(
                  left: 8,
                  top: 8,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: _faces.isNotEmpty
                          ? Colors.green.shade700
                          : Colors.orange.shade800,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      _frameProblem ??
                          (_faces.isNotEmpty
                              ? 'Muka dikesan'
                              : _frames == 0
                                  ? 'Memulakan pengesanan...'
                                  : 'Muka tidak dikesan - hadapkan muka ke kamera. Berus & stiker masih boleh digunakan.'),
                      style:
                          const TextStyle(color: Colors.white, fontSize: 11),
                    ),
                  ),
                ),
              ],
            ),
          );
        }),
      ),
    );
  }
}


// ===== main.dart =====
/// Foto beresolusi tinggi milik pemain ini (untuk disimpan ke galeri).
Uint8List? myHiResPhoto;

const List<String> kThemes = [
  'Pengantin Melayu',
  'Pesta Neon',
  'Korean Glass Skin',
  'Halloween Seram',
  'Puteri Fantasi',
  'Retro 80an',
  'Makeup Semula Jadi',
  'Bunga Raya',
];

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  runApp(const MakeupBattleApp());
}

class MakeupBattleApp extends StatelessWidget {
  const MakeupBattleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Makeup Battle',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFFE91E63), brightness: Brightness.light),
        useMaterial3: true,
      ),
      home: const HomeScreen(),
    );
  }
}

// ---------------------------------------------------------------------------
// Skrin utama
// ---------------------------------------------------------------------------

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final _name = TextEditingController();
  final _ip = TextEditingController();
  bool _busy = false;
  String? _msg;

  @override
  void initState() {
    super.initState();
    _prefillGateway();
  }

  Future<void> _prefillGateway() async {
    try {
      final gw = await NetworkInfo().getWifiGatewayIP();
      if (gw != null && mounted && _ip.text.isEmpty) _ip.text = gw;
    } catch (_) {}
  }

  String get _playerName =>
      _name.text.trim().isEmpty ? 'Pemain' : _name.text.trim();

  Future<void> _host() async {
    setState(() {
      _busy = true;
      _msg = null;
    });
    final state = GameState();
    final host = HostService(state, _playerName);
    try {
      await host.start();
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => GameScreen(state: state, host: host)),
      );
    } catch (e) {
      setState(() => _msg = 'Gagal mulakan hos: $e');
    } finally {
      await host.stop();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _join() async {
    final ip = _ip.text.trim();
    if (ip.isEmpty) {
      setState(() => _msg = 'Masukkan IP hos dahulu.');
      return;
    }
    setState(() {
      _busy = true;
      _msg = null;
    });
    final state = GameState();
    final client = ClientService(state, _playerName);
    try {
      await client.connect(ip);
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => GameScreen(state: state, client: client)),
      );
    } catch (e) {
      setState(() => _msg =
          'Tak dapat sambung ke $ip. Pastikan anda sudah sambung ke hotspot hos dan hos sudah tekan "Jadi Hos".');
    } finally {
      client.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const SizedBox(height: 12),
            Icon(Icons.face_retouching_natural, size: 72, color: cs.primary),
            const SizedBox(height: 8),
            Text('Makeup Battle',
                textAlign: TextAlign.center,
                style: Theme.of(context)
                    .textTheme
                    .headlineMedium
                    ?.copyWith(fontWeight: FontWeight.bold)),
            const SizedBox(height: 4),
            const Text('Lawan makeup bersama kawan-kawan melalui hotspot',
                textAlign: TextAlign.center),
            const SizedBox(height: 28),
            TextField(
              controller: _name,
              decoration: const InputDecoration(
                  labelText: 'Nama anda', border: OutlineInputBorder()),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: _busy ? null : _host,
              icon: const Icon(Icons.wifi_tethering),
              label: const Text('Jadi Hos (buka hotspot dahulu)'),
              style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52)),
            ),
            const SizedBox(height: 24),
            const Divider(),
            const SizedBox(height: 12),
            TextField(
              controller: _ip,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                  labelText: 'IP hos (auto-isi bila sambung hotspot)',
                  border: OutlineInputBorder()),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _busy ? null : _join,
              icon: const Icon(Icons.login),
              label: const Text('Sertai Permainan'),
              style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(52)),
            ),
            if (_msg != null) ...[
              const SizedBox(height: 16),
              Text(_msg!, style: TextStyle(color: cs.error)),
            ],
            const SizedBox(height: 24),
            const Text(
              'Cara main:\n'
              '1. Satu telefon (hos) hidupkan Hotspot, kemudian tekan "Jadi Hos".\n'
              '2. Kawan-kawan sambung ke Wi-Fi hotspot itu, buka app, tekan "Sertai".\n'
              '3. Hos pilih tema dan masa, kemudian mula.\n'
              '4. Makeup muka sendiri atau muka kawan guna kamera, ambil foto.\n'
              '5. Semua orang undi foto terbaik!',
              style: TextStyle(height: 1.5),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Skrin permainan (tukar paparan mengikut fasa)
// ---------------------------------------------------------------------------

class GameScreen extends StatelessWidget {
  const GameScreen({super.key, required this.state, this.host, this.client});
  final GameState state;
  final HostService? host;
  final ClientService? client;

  bool get isHost => host != null;

  Future<bool> _confirmExit(BuildContext context) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Keluar dari permainan?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Batal')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Keluar')),
        ],
      ),
    );
    return r ?? false;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirmExit(context) && context.mounted) {
          Navigator.pop(context);
        }
      },
      child: ListenableBuilder(
        listenable: state,
        builder: (context, _) {
          // Sambungan terputus (pemain sahaja).
          if (client?.lastError != null && state.phase != Phase.results) {
            return Scaffold(
              body: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(client!.lastError!),
                    const SizedBox(height: 12),
                    FilledButton(
                        onPressed: () => Navigator.pop(context),
                        child: const Text('Kembali')),
                  ],
                ),
              ),
            );
          }
          return switch (state.phase) {
            Phase.lobby => LobbyView(state: state, host: host),
            Phase.playing =>
              PlayView(key: ValueKey(state.endsAtMs), state: state, host: host, client: client),
            Phase.voting =>
              VoteView(state: state, host: host, client: client),
            Phase.results => ResultsView(state: state, host: host),
          };
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Lobi
// ---------------------------------------------------------------------------

class LobbyView extends StatefulWidget {
  const LobbyView({super.key, required this.state, this.host});
  final GameState state;
  final HostService? host;

  @override
  State<LobbyView> createState() => _LobbyViewState();
}

class _LobbyViewState extends State<LobbyView> {
  String _theme = kThemes.first;
  int _seconds = 120;
  List<String> _ips = [];

  @override
  void initState() {
    super.initState();
    if (widget.host != null) _loadIps();
  }

  Future<void> _loadIps() async {
    final list = await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false);
    final ips = <String>[
      for (final i in list)
        for (final a in i.addresses) a.address,
    ];
    if (mounted) setState(() => _ips = ips);
  }

  @override
  Widget build(BuildContext context) {
    final isHost = widget.host != null;
    final players = widget.state.players.values.toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Lobi')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          if (isHost) ...[
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Beritahu kawan-kawan masukkan IP ini:',
                        style: TextStyle(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 8),
                    if (_ips.isEmpty)
                      const Text(
                          'Tiada IP dijumpai. Pastikan hotspot sudah dihidupkan.')
                    else
                      for (final ip in _ips)
                        SelectableText(ip,
                            style: Theme.of(context)
                                .textTheme
                                .headlineSmall
                                ?.copyWith(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 4),
                    const Text(
                        'Biasanya yang bermula 192.168.x.x atau 10.x.x.x. Kawan yang sambung hotspot akan nampak IP ini terisi sendiri.',
                        style: TextStyle(fontSize: 12)),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
          ],
          Text('Pemain (${players.length})',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          for (final p in players)
            ListTile(
              leading: CircleAvatar(child: Text(p.name.characters.first)),
              title: Text(p.name + (p.id == widget.state.myId ? ' (anda)' : '')),
              trailing: p.id == 'host' ? const Chip(label: Text('Hos')) : null,
            ),
          const Divider(height: 32),
          if (isHost) ...[
            Text('Tema', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final t in kThemes)
                  ChoiceChip(
                    label: Text(t),
                    selected: _theme == t,
                    onSelected: (_) => setState(() => _theme = t),
                  ),
                ActionChip(
                  avatar: const Icon(Icons.casino, size: 18),
                  label: const Text('Rawak'),
                  onPressed: () => setState(() =>
                      _theme = kThemes[math.Random().nextInt(kThemes.length)]),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Text('Masa', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            SegmentedButton<int>(
              segments: const [
                ButtonSegment(value: 60, label: Text('1 min')),
                ButtonSegment(value: 120, label: Text('2 min')),
                ButtonSegment(value: 180, label: Text('3 min')),
                ButtonSegment(value: 300, label: Text('5 min')),
              ],
              selected: {_seconds},
              onSelectionChanged: (s) => setState(() => _seconds = s.first),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: () => widget.host!.startGame(_theme, _seconds),
              icon: const Icon(Icons.play_arrow),
              label: Text(players.length < 2
                  ? 'Mula (mod latihan, seorang)'
                  : 'Mula Permainan'),
              style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52)),
            ),
          ] else
            const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text('Menunggu hos memulakan permainan...'),
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Fasa bermain: kamera + alat makeup
// ---------------------------------------------------------------------------

class PlayView extends StatefulWidget {
  const PlayView(
      {super.key, required this.state, this.host, this.client});
  final GameState state;
  final HostService? host;
  final ClientService? client;

  @override
  State<PlayView> createState() => _PlayViewState();
}

class _PlayViewState extends State<PlayView> {
  final MakeupLook _look = MakeupLook();
  final GlobalKey<MakeupCameraState> _cam = GlobalKey();
  Timer? _timer;
  bool _submitted = false;
  bool _submitting = false;
  Uint8List? _sentPreview;

  @override
  void initState() {
    super.initState();
    myHiResPhoto = null;
    _timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted) return;
      setState(() {});
      if (_remaining <= 0 && !_submitted) _submit();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  int get _remaining {
    final ms = widget.state.endsAtMs - DateTime.now().millisecondsSinceEpoch;
    return (ms / 1000).ceil();
  }

  Future<void> _submit() async {
    if (_submitted || _submitting) return;
    _submitting = true;
    try {
      final cam = _cam.currentState;
      final hi = await cam?.capture(pixelRatio: 2.0);
      final lo = await cam?.capture(pixelRatio: 1.0);
      if (lo == null) {
        _submitting = false;
        return;
      }
      myHiResPhoto = hi ?? lo;
      if (widget.host != null) {
        widget.host!.hostSubmitPhoto(lo);
      } else {
        widget.client?.sendPhoto(lo);
      }
      if (mounted) {
        setState(() {
          _submitted = true;
          _sentPreview = lo;
        });
      }
    } finally {
      _submitting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final rem = math.max(0, _remaining);
    final mm = (rem ~/ 60).toString().padLeft(2, '0');
    final ss = (rem % 60).toString().padLeft(2, '0');

    if (_submitted) {
      return Scaffold(
        appBar: AppBar(title: Text('Tema: ${widget.state.theme}')),
        body: Column(
          children: [
            Expanded(
              child: _sentPreview == null
                  ? const SizedBox()
                  : Padding(
                      padding: const EdgeInsets.all(16),
                      child: Image.memory(_sentPreview!, fit: BoxFit.contain),
                    ),
            ),
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('Foto dihantar! Menunggu pemain lain...',
                  style: TextStyle(fontSize: 16)),
            ),
            Text('$mm:$ss'),
            const SizedBox(height: 24),
          ],
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            Container(
              color: Theme.of(context).colorScheme.primaryContainer,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text('Tema: ${widget.state.theme}',
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                  ),
                  Text('$mm:$ss',
                      style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                          color: rem <= 10 ? Colors.red : null)),
                ],
              ),
            ),
            Expanded(child: MakeupCamera(key: _cam, look: _look)),
            _Toolbar(
              look: _look,
              onSwitchCamera: () => _cam.currentState?.switchCamera(),
              onSubmit: _submit,
            ),
          ],
        ),
      ),
    );
  }
}

class _Toolbar extends StatelessWidget {
  const _Toolbar({
    required this.look,
    required this.onSwitchCamera,
    required this.onSubmit,
  });

  final MakeupLook look;
  final VoidCallback onSwitchCamera;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
      child: ListenableBuilder(
        listenable: look,
        builder: (context, _) {
          final tool = look.active;
          final selected = look.colors[tool];
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final t in Tool.values)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: ChoiceChip(
                          avatar: Icon(t.icon, size: 16),
                          label: Text(t.label),
                          selected: tool == t,
                          onSelected: (_) => look.setActive(t),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              if (tool == Tool.stickers)
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final e in kEmojis)
                        GestureDetector(
                          onTap: () => look.setEmoji(e),
                          child: Container(
                            margin: const EdgeInsets.symmetric(horizontal: 3),
                            padding: const EdgeInsets.all(4),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: look.emoji == e
                                    ? Colors.black
                                    : Colors.grey.shade300,
                                width: look.emoji == e ? 3 : 1,
                              ),
                            ),
                            child: Text(e, style: const TextStyle(fontSize: 24)),
                          ),
                        ),
                    ],
                  ),
                )
              else
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _Swatch(
                        color: null,
                        selected: selected == null,
                        onTap: () => look.setColor(tool, null),
                      ),
                      for (final c in tool.palette)
                        _Swatch(
                          color: c,
                          selected: selected == c,
                          onTap: () => look.setColor(tool, c),
                        ),
                    ],
                  ),
                ),
              if (tool.isManual)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    tool == Tool.brush
                        ? 'Seret jari pada muka untuk melukis'
                        : 'Ketuk pada muka untuk letak stiker',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              Row(
                children: [
                  const SizedBox(width: 8),
                  Text(tool.sliderLabel),
                  Expanded(
                    child: Slider(
                      value: look.intensity[tool]!,
                      min: 0.1,
                      max: 1.0,
                      onChanged: (selected == null && tool != Tool.stickers)
                          ? null
                          : (v) => look.setIntensity(tool, v),
                    ),
                  ),
                ],
              ),
              Row(
                children: [
                  IconButton.outlined(
                    onPressed: onSwitchCamera,
                    icon: const Icon(Icons.cameraswitch),
                    tooltip: 'Tukar kamera',
                  ),
                  const SizedBox(width: 8),
                  IconButton.outlined(
                    onPressed: look.canUndo ? look.undo : null,
                    icon: const Icon(Icons.undo),
                    tooltip: 'Buat asal',
                  ),
                  const SizedBox(width: 8),
                  IconButton.outlined(
                    onPressed: look.clearAll,
                    icon: const Icon(Icons.cleaning_services),
                    tooltip: 'Padam semua',
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: onSubmit,
                      icon: const Icon(Icons.camera_alt),
                      label: const Text('Siap & Ambil Foto'),
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

class _Swatch extends StatelessWidget {
  const _Swatch({required this.color, required this.selected, required this.onTap});
  final Color? color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 36,
        height: 36,
        margin: const EdgeInsets.symmetric(horizontal: 4),
        decoration: BoxDecoration(
          color: color ?? Colors.white,
          shape: BoxShape.circle,
          border: Border.all(
            color: selected ? Colors.black : Colors.grey.shade400,
            width: selected ? 3 : 1,
          ),
        ),
        child: color == null ? const Icon(Icons.block, size: 18) : null,
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Undian
// ---------------------------------------------------------------------------

class VoteView extends StatelessWidget {
  const VoteView({super.key, required this.state, this.host, this.client});
  final GameState state;
  final HostService? host;
  final ClientService? client;

  void _vote(String id) {
    if (host != null) {
      host!.hostVote(id);
    } else {
      client?.vote(id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final candidates =
        state.players.values.where((p) => p.photo != null).toList();
    return Scaffold(
      appBar: AppBar(title: Text('Undi! Tema: ${state.theme}')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(state.votedFor == null
                ? 'Ketuk foto yang paling cantik (anda tak boleh undi diri sendiri).'
                : 'Undi dihantar. Menunggu yang lain... (boleh tukar undi)'),
          ),
          Expanded(
            child: GridView.count(
              crossAxisCount: 2,
              childAspectRatio: 0.62,
              padding: const EdgeInsets.all(12),
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              children: [
                for (final p in candidates)
                  _VoteTile(
                    player: p,
                    mine: p.id == state.myId,
                    chosen: state.votedFor == p.id,
                    onTap: () => _vote(p.id),
                  ),
              ],
            ),
          ),
          if (host != null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: OutlinedButton(
                onPressed: host!.forceFinishVoting,
                child: const Text('Tamatkan undian sekarang'),
              ),
            ),
        ],
      ),
    );
  }
}

class _VoteTile extends StatelessWidget {
  const _VoteTile(
      {required this.player,
      required this.mine,
      required this.chosen,
      required this.onTap});
  final PlayerInfo player;
  final bool mine;
  final bool chosen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: mine ? null : onTap,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
              color: chosen ? cs.primary : Colors.transparent, width: 4),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Image.memory(player.photo!, fit: BoxFit.cover),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  color: Colors.black54,
                  padding: const EdgeInsets.all(6),
                  child: Text(
                    mine ? '${player.name} (anda)' : player.name,
                    style: const TextStyle(color: Colors.white),
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
              if (chosen)
                const Positioned(
                  top: 8,
                  right: 8,
                  child: Icon(Icons.favorite, color: Colors.pinkAccent, size: 32),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Keputusan
// ---------------------------------------------------------------------------

class ResultsView extends StatelessWidget {
  const ResultsView({super.key, required this.state, this.host});
  final GameState state;
  final HostService? host;

  Future<void> _save(BuildContext context) async {
    final me = state.players[state.myId];
    final bytes = myHiResPhoto ?? me?.photo;
    if (bytes == null) return;
    var ok = false;
    try {
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      await Gal.putImageBytes(bytes);
      ok = true;
    } catch (_) {
      ok = false;
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(ok ? 'Foto disimpan ke galeri.' : 'Gagal simpan foto.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final ranked = state.players.values.toList()
      ..sort((a, b) => b.votes.compareTo(a.votes));
    final top = ranked.isEmpty ? 0 : ranked.first.votes;
    final winners = ranked.where((p) => p.votes == top && top > 0).toList();

    return Scaffold(
      appBar: AppBar(title: const Text('Keputusan')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (state.players.length > 1)
            Center(
              child: Text(
                winners.isEmpty
                    ? 'Tiada undian diterima.'
                    : winners.length == 1
                        ? '🏆 Pemenang: ${winners.first.name}!'
                        : '🏆 Seri: ${winners.map((w) => w.name).join(', ')}',
                style: Theme.of(context)
                    .textTheme
                    .headlineSmall
                    ?.copyWith(fontWeight: FontWeight.bold),
                textAlign: TextAlign.center,
              ),
            )
          else
            const Center(child: Text('Mod latihan: cantik! 💄')),
          const SizedBox(height: 16),
          for (var i = 0; i < ranked.length; i++)
            Card(
              child: ListTile(
                leading: SizedBox(
                  width: 56,
                  height: 56,
                  child: ranked[i].photo == null
                      ? const Icon(Icons.person)
                      : ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: Image.memory(ranked[i].photo!, fit: BoxFit.cover),
                        ),
                ),
                title: Text('${i + 1}. ${ranked[i].name}'),
                trailing: Text('${ranked[i].votes} undi',
                    style: const TextStyle(fontWeight: FontWeight.bold)),
                onTap: ranked[i].photo == null
                    ? null
                    : () => showDialog(
                          context: context,
                          builder: (_) => Dialog(
                              child: Image.memory(ranked[i].photo!)),
                        ),
              ),
            ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () => _save(context),
            icon: const Icon(Icons.download),
            label: const Text('Simpan foto saya ke galeri'),
          ),
          const SizedBox(height: 8),
          if (host != null)
            OutlinedButton.icon(
              onPressed: host!.playAgain,
              icon: const Icon(Icons.replay),
              label: const Text('Main Semula'),
            )
          else
            const Center(child: Text('Menunggu hos untuk main semula...')),
        ],
      ),
    );
  }
}
