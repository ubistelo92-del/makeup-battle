import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:image_picker/image_picker.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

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


// ===== face.dart =====
/// Susun titik mengikut sudut sekeliling pusat, supaya bentuk tertutup
/// sentiasa betul walau apa pun susunan asal titik.
List<Offset> ringSort(List<Offset> pts) {
  if (pts.length < 3) return pts;
  final c = centroidOf(pts);
  final l = [...pts];
  l.sort((a, b) => math
      .atan2(a.dy - c.dy, a.dx - c.dx)
      .compareTo(math.atan2(b.dy - c.dy, b.dx - c.dx)));
  return l;
}

Offset centroidOf(List<Offset> pts) {
  if (pts.isEmpty) return Offset.zero;
  var x = 0.0, y = 0.0;
  for (final p in pts) {
    x += p.dx;
    y += p.dy;
  }
  return Offset(x / pts.length, y / pts.length);
}

Rect boundsOf(List<Offset> p) {
  if (p.isEmpty) return Rect.zero;
  var l = p.first.dx, r = p.first.dx, t = p.first.dy, b = p.first.dy;
  for (final o in p) {
    l = math.min(l, o.dx);
    r = math.max(r, o.dx);
    t = math.min(t, o.dy);
    b = math.max(b, o.dy);
  }
  return Rect.fromLTRB(l, t, r, b);
}

/// Garis atas kelopak mata, disusun kiri ke kanan.
List<Offset> upperLid(List<Offset> eye) {
  if (eye.length < 4) return eye;
  final s = [...eye]..sort((a, b) => a.dx.compareTo(b.dx));
  final cy = centroidOf(eye).dy;
  return [
    for (var i = 0; i < s.length; i++)
      if (i == 0 || i == s.length - 1 || s[i].dy <= cy) s[i]
  ];
}

/// Titik pada garisan berpoligon, t dari 0 hingga 1.
Offset along(List<Offset> pts, double t) {
  if (pts.isEmpty) return Offset.zero;
  if (pts.length == 1) return pts.first;
  final tt = math.min(1.0, math.max(0.0, t));
  final f = tt * (pts.length - 1);
  final i = math.min(pts.length - 2, f.floor());
  final u = f - i;
  return pts[i] + (pts[i + 1] - pts[i]) * u;
}

/// Data bentuk muka dalam koordinat piksel imej.
class FaceData {
  Rect box = Rect.zero;
  List<Offset> faceOval = [];
  List<Offset> leftEye = [];
  List<Offset> rightEye = [];
  List<Offset> leftBrow = [];
  List<Offset> rightBrow = [];
  List<Offset> outerLip = [];
  List<Offset> innerLip = [];
  List<Offset> noseBridge = [];
  Offset leftCheek = Offset.zero;
  Offset rightCheek = Offset.zero;
  Offset noseBase = Offset.zero;
  double width = 100;
  Offset center = Offset.zero;
  bool template = false;

  List<List<Offset>> get eyes => [leftEye, rightEye];
  List<List<Offset>> get brows => [leftBrow, rightBrow];
  List<Offset> get cheeks => [leftCheek, rightCheek];

  bool get usable =>
      faceOval.length > 8 &&
      leftEye.length > 4 &&
      rightEye.length > 4 &&
      outerLip.length > 6;

  void _finish() {
    final b = boundsOf(faceOval);
    width = b.width;
    center = b.center;
  }

  /// Daripada hasil ML Kit.
  factory FaceData.fromMlKit(Face f) {
    List<Offset> pts(FaceContourType t) {
      final c = f.contours[t];
      if (c == null) return <Offset>[];
      return [for (final p in c.points) Offset(p.x.toDouble(), p.y.toDouble())];
    }

    Offset? lm(FaceLandmarkType t) {
      final l = f.landmarks[t];
      if (l == null) return null;
      return Offset(l.position.x.toDouble(), l.position.y.toDouble());
    }

    final d = FaceData();
    d.box = f.boundingBox;
    d.faceOval = ringSort(pts(FaceContourType.face));
    d.leftEye = ringSort(pts(FaceContourType.leftEye));
    d.rightEye = ringSort(pts(FaceContourType.rightEye));
    d.leftBrow = ringSort([
      ...pts(FaceContourType.leftEyebrowTop),
      ...pts(FaceContourType.leftEyebrowBottom)
    ]);
    d.rightBrow = ringSort([
      ...pts(FaceContourType.rightEyebrowTop),
      ...pts(FaceContourType.rightEyebrowBottom)
    ]);
    d.outerLip = ringSort([
      ...pts(FaceContourType.upperLipTop),
      ...pts(FaceContourType.lowerLipBottom)
    ]);
    d.innerLip = ringSort([
      ...pts(FaceContourType.upperLipBottom),
      ...pts(FaceContourType.lowerLipTop)
    ]);
    d.noseBridge = pts(FaceContourType.noseBridge);
    if (!d.usable) return FaceData.fromTemplate(f.boundingBox.center, f.boundingBox.width);
    d._finish();

    final mouth = centroidOf(d.outerLip);
    Offset cheekFor(List<Offset> eye) {
      final ec = centroidOf(eye);
      return Offset(ec.dx + (ec.dx - d.center.dx) * 0.12,
          ec.dy + (mouth.dy - ec.dy) * 0.55);
    }

    d.leftCheek = lm(FaceLandmarkType.leftCheek) ?? cheekFor(d.leftEye);
    d.rightCheek = lm(FaceLandmarkType.rightCheek) ?? cheekFor(d.rightEye);
    d.noseBase = lm(FaceLandmarkType.noseBase) ??
        Offset(d.center.dx, mouth.dy - d.width * 0.12);
    if (d.noseBridge.length < 2) {
      final eyeMid = Offset(
          (centroidOf(d.leftEye).dx + centroidOf(d.rightEye).dx) / 2,
          (centroidOf(d.leftEye).dy + centroidOf(d.rightEye).dy) / 2);
      d.noseBridge = [eyeMid, d.noseBase];
    }
    return d;
  }

  /// Bentuk muka piawai (untuk laras manual bila muka tidak dikesan).
  factory FaceData.fromTemplate(Offset c, double w) {
    final d = FaceData();
    d.template = true;
    d.width = w;
    d.center = c;
    d.box = Rect.fromCenter(center: c, width: w, height: w * 1.3);

    Offset pt(double u, double v) => Offset(c.dx + u * w, c.dy + v * w);

    List<Offset> ellipse(double u, double v, double rx, double ry, int n) => [
          for (var i = 0; i < n; i++)
            pt(u + rx * math.cos(2 * math.pi * i / n),
                v + ry * math.sin(2 * math.pi * i / n))
        ];

    // Muka: lebih sempit di dagu.
    d.faceOval = [
      for (var i = 0; i < 36; i++)
        () {
          final a = 2 * math.pi * i / 36;
          final s = math.sin(a);
          final narrow = s > 0 ? 1.0 - 0.22 * s * s : 1.0;
          return pt(0.5 * math.cos(a) * narrow, 0.02 + 0.66 * s);
        }()
    ];
    d.leftEye = ellipse(-0.2, -0.08, 0.095, 0.034, 16);
    d.rightEye = ellipse(0.2, -0.08, 0.095, 0.034, 16);

    List<Offset> brow(double x0, double x1) {
      final top = <Offset>[];
      final bot = <Offset>[];
      for (var i = 0; i <= 8; i++) {
        final t = i / 8;
        final x = x0 + (x1 - x0) * t;
        final y = -0.19 - 0.035 * math.sin(math.pi * t);
        top.add(pt(x, y));
        bot.add(pt(x, y + 0.032));
      }
      return ringSort([...top, ...bot]);
    }

    d.leftBrow = brow(-0.32, -0.08);
    d.rightBrow = brow(0.08, 0.32);

    final cy = 0.27;
    final outer = <Offset>[];
    final inner = <Offset>[];
    for (var i = 0; i <= 10; i++) {
      final t = i / 10;
      final x = -0.14 + 0.28 * t;
      final s = math.max(0.0, math.sin(math.pi * t));
      outer.add(pt(x, cy - 0.05 * math.pow(s, 0.9).toDouble()));
      if (i > 0 && i < 10) {
        outer.add(pt(x, cy + 0.07 * math.pow(s, 0.9).toDouble()));
        inner.add(pt(x, cy - 0.004 * s));
        inner.add(pt(x, cy + 0.004 * s));
      }
    }
    d.outerLip = ringSort(outer);
    d.innerLip = ringSort(inner);
    d.noseBridge = [pt(0, -0.1), pt(0, 0.1)];
    d.noseBase = pt(0, 0.14);
    d.leftCheek = pt(-0.28, 0.12);
    d.rightCheek = pt(0.28, 0.12);
    return d;
  }
}

/// Kesan muka pada imej. Mengembalikan null jika tiada muka.
Future<FaceData?> detectFace(ui.Image img, String tempDir) async {
  final data = await img.toByteData(format: ui.ImageByteFormat.png);
  if (data == null) return null;
  final file = File(
      '$tempDir/face_${DateTime.now().microsecondsSinceEpoch}.png');
  await file.writeAsBytes(data.buffer.asUint8List());
  final det = FaceDetector(
    options: FaceDetectorOptions(
      enableContours: true,
      enableLandmarks: true,
      performanceMode: FaceDetectorMode.accurate,
      minFaceSize: 0.1,
    ),
  );
  try {
    final faces = await det.processImage(InputImage.fromFilePath(file.path));
    if (faces.isEmpty) return null;
    faces.sort((a, b) => (b.boundingBox.width * b.boundingBox.height)
        .compareTo(a.boundingBox.width * a.boundingBox.height));
    return FaceData.fromMlKit(faces.first);
  } catch (_) {
    return null;
  } finally {
    await det.close();
    try {
      await file.delete();
    } catch (_) {}
  }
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

  /// Warna percuma. Warna tambahan dibeli di kedai.
  List<Color> get palette => switch (this) {
        Tool.foundation => const [
            Color(0xFFF2CDB2),
            Color(0xFFDDA983),
            Color(0xFFB57A55),
          ],
        Tool.lipstick => const [
            Color(0xFFC62828),
            Color(0xFFE0476E),
            Color(0xFFB5524A),
          ],
        Tool.blush => const [
            Color(0xFFF08080),
            Color(0xFFE88AA5),
          ],
        Tool.eyeshadow => const [
            Color(0xFF8D6E63),
            Color(0xFFB07AA1),
            Color(0xFF5C8D89),
          ],
        Tool.eyeliner => const [
            Color(0xFF111111),
            Color(0xFF4E342E),
          ],
        Tool.lashes => const [
            Color(0xFF111111),
            Color(0xFF4E342E),
          ],
        Tool.brow => const [
            Color(0xFF2B2320),
            Color(0xFF5A3F31),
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
          ],
        Tool.stickers => const <Color>[],
        Tool.brush => const [
            Color(0xFFE91E63),
            Color(0xFFFFEB3B),
            Color(0xFF2196F3),
            Color(0xFFFFFFFF),
            Color(0xFF111111),
          ],
      };

  /// Alat yang dilukis dengan jari.
  bool get isManual => this == Tool.stickers || this == Tool.brush;

  String get sliderLabel => isManual ? 'Saiz' : 'Keamatan';
}

/// Tanda yang dilukis/diletak dengan jari. Koordinat dinormalkan (0..1).
abstract class Mark {}

class BrushStroke extends Mark {
  BrushStroke(this.color, this.width);
  final Color color;
  final double width; // pecahan lebar imej
  final List<Offset> pts = [];
}

class StickerMark extends Mark {
  StickerMark(this.emoji, this.pos, this.size);
  final String emoji;
  final Offset pos;
  final double size; // pecahan lebar imej
}

/// Pilihan makeup semasa dan keadaan suntingan.
class MakeupLook extends ChangeNotifier {
  Tool active = Tool.lipstick;
  String emoji = kEmojis.first;

  final Map<Tool, Color?> colors = {for (final t in Tool.values) t: null};
  final Map<Tool, double> intensity = {
    Tool.foundation: 0.6,
    Tool.lipstick: 0.8,
    Tool.blush: 0.6,
    Tool.eyeshadow: 0.7,
    Tool.eyeliner: 0.9,
    Tool.lashes: 0.9,
    Tool.brow: 0.6,
    Tool.contour: 0.6,
    Tool.highlight: 0.7,
    Tool.freckles: 0.8,
    Tool.glitter: 0.8,
    Tool.stickers: 0.5,
    Tool.brush: 0.4,
  };
  final List<Mark> marks = [];

  FaceData? face;
  bool manual = false;
  Offset tplCenter = Offset.zero;
  double tplWidth = 300;
  double imgW = 1;
  double imgH = 1;

  MakeupLook() {
    colors[Tool.brush] = const Color(0xFFE91E63);
  }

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

  /// Imej baru: kosongkan tanda dan tetapkan bentuk muka.
  void newImage(double w, double h, FaceData? detected) {
    imgW = w;
    imgH = h;
    marks.clear();
    if (detected != null && !detected.template) {
      face = detected;
      manual = false;
      tplCenter = detected.center;
      tplWidth = detected.width;
    } else {
      tplCenter = Offset(w / 2, h * 0.45);
      tplWidth = w * 0.5;
      face = FaceData.fromTemplate(tplCenter, tplWidth);
      manual = true;
    }
    notifyListeners();
  }

  void startManual() {
    if (face != null && !face!.template) {
      tplCenter = face!.center;
      tplWidth = face!.width;
    }
    face = FaceData.fromTemplate(tplCenter, tplWidth);
    manual = true;
    notifyListeners();
  }

  void endManual() {
    manual = false;
    notifyListeners();
  }

  void moveTemplate(Offset delta) {
    tplCenter += delta;
    face = FaceData.fromTemplate(tplCenter, tplWidth);
    notifyListeners();
  }

  void scaleTemplate(double w) {
    tplWidth = w;
    face = FaceData.fromTemplate(tplCenter, tplWidth);
    notifyListeners();
  }
}

// ---------------------------------------------------------------------------
// Pelukis imej + makeup
// ---------------------------------------------------------------------------

class PhotoPainter extends CustomPainter {
  PhotoPainter(this.image, this.look) : super(repaint: look);
  final ui.Image image;
  final MakeupLook look;

  @override
  void paint(Canvas canvas, Size size) {
    final iw = image.width.toDouble(), ih = image.height.toDouble();
    final s = math.min(size.width / iw, size.height / ih);
    final dx = (size.width - iw * s) / 2;
    final dy = (size.height - ih * s) / 2;
    canvas.save();
    canvas.translate(dx, dy);
    canvas.scale(s);
    canvas.clipRect(Rect.fromLTWH(0, 0, iw, ih));
    paintScene(canvas, image, look.face, look, guide: look.manual);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant PhotoPainter old) =>
      old.image != image || old.look != look;
}

/// Hasilkan PNG (untuk dihantar/disimpan). maxSide = 0 bermaksud saiz penuh.
Future<Uint8List?> renderPng(
    ui.Image image, FaceData? face, MakeupLook look,
    {double maxSide = 0}) async {
  final w = image.width, h = image.height;
  final scale =
      maxSide > 0 ? math.min(1.0, maxSide / math.max(w, h)) : 1.0;
  final rec = ui.PictureRecorder();
  final c = Canvas(rec);
  c.scale(scale);
  paintScene(c, image, face, look);
  final pic = rec.endRecording();
  final out = await pic.toImage(
      math.max(1, (w * scale).round()), math.max(1, (h * scale).round()));
  final bd = await out.toByteData(format: ui.ImageByteFormat.png);
  return bd?.buffer.asUint8List();
}

void paintScene(Canvas canvas, ui.Image image, FaceData? face,
    MakeupLook look,
    {bool guide = false}) {
  final iw = image.width.toDouble(), ih = image.height.toDouble();
  canvas.drawImage(image, Offset.zero,
      Paint()..filterQuality = FilterQuality.high);
  if (face != null) {
    _FaceRenderer(canvas, image, face, look).render();
  }
  // Berus dan stiker.
  for (final m in look.marks) {
    if (m is BrushStroke) {
      if (m.pts.isEmpty) continue;
      final w = m.width * iw;
      if (m.pts.length == 1) {
        canvas.drawCircle(Offset(m.pts[0].dx * iw, m.pts[0].dy * ih), w / 2,
            Paint()..color = m.color);
        continue;
      }
      final path = Path()..moveTo(m.pts[0].dx * iw, m.pts[0].dy * ih);
      for (var i = 1; i < m.pts.length; i++) {
        path.lineTo(m.pts[i].dx * iw, m.pts[i].dy * ih);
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
    } else if (m is StickerMark) {
      final tp = TextPainter(
        text: TextSpan(text: m.emoji, style: TextStyle(fontSize: m.size * iw)),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas,
          Offset(m.pos.dx * iw - tp.width / 2, m.pos.dy * ih - tp.height / 2));
    }
  }
  if (guide && face != null) {
    final line = Paint()
      ..color = Colors.white.withValues(alpha: 0.9)
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(2.0, iw * 0.003);
    Path poly(List<Offset> p) {
      final path = Path();
      if (p.isEmpty) return path;
      path.moveTo(p.first.dx, p.first.dy);
      for (final o in p.skip(1)) {
        path.lineTo(o.dx, o.dy);
      }
      path.close();
      return path;
    }

    canvas.drawPath(poly(face.faceOval), line);
    for (final e in face.eyes) {
      canvas.drawPath(poly(e), line);
    }
    for (final b in face.brows) {
      canvas.drawPath(poly(b), line);
    }
    canvas.drawPath(poly(face.outerLip), line);
  }
}

Color shade(Color c, double dl) {
  final h = HSLColor.fromColor(c);
  return h
      .withLightness(math.min(1.0, math.max(0.0, h.lightness + dl)))
      .toColor();
}

class _FaceRenderer {
  _FaceRenderer(this.canvas, this.image, this.f, this.look)
      : w = f.width,
        cx = f.center.dx;

  final Canvas canvas;
  final ui.Image image;
  final FaceData f;
  final MakeupLook look;
  final double w; // lebar muka (piksel)
  final double cx; // pusat muka (x)

  Color? col(Tool t) => look.colors[t];
  double amt(Tool t) => look.intensity[t]!;

  Paint _p(Color c,
      {BlendMode blend = BlendMode.srcOver, double blur = 0}) {
    final p = Paint()
      ..color = c
      ..blendMode = blend
      ..isAntiAlias = true;
    if (blur > 0) p.maskFilter = MaskFilter.blur(BlurStyle.normal, blur);
    return p;
  }

  Path _smooth(List<Offset> p) {
    final path = Path();
    if (p.length < 3) {
      if (p.isEmpty) return path;
      path.moveTo(p.first.dx, p.first.dy);
      for (final o in p.skip(1)) {
        path.lineTo(o.dx, o.dy);
      }
      return path;
    }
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

  Path _lineThrough(List<Offset> p) {
    final path = Path();
    if (p.isEmpty) return path;
    path.moveTo(p.first.dx, p.first.dy);
    for (final o in p.skip(1)) {
      path.lineTo(o.dx, o.dy);
    }
    return path;
  }

  /// Jalur di atas satu garisan, tinggi di tengah dan sifar di hujung.
  Path _band(List<Offset> line, double up) {
    final n = line.length;
    final path = Path()..moveTo(line.first.dx, line.first.dy);
    for (var i = 1; i < n; i++) {
      path.lineTo(line[i].dx, line[i].dy);
    }
    for (var i = n - 1; i >= 0; i--) {
      final t = n == 1 ? 0.5 : i / (n - 1);
      final s = math.max(0.0, math.sin(math.pi * t));
      final h = up * math.pow(s, 0.8).toDouble();
      path.lineTo(line[i].dx, line[i].dy - h);
    }
    path.close();
    return path;
  }

  Offset _outerPoint(List<Offset> lid) =>
      (lid.first.dx - cx).abs() > (lid.last.dx - cx).abs()
          ? lid.first
          : lid.last;

  Path _skinPath() {
    var p = _smooth(f.faceOval);
    for (final e in f.eyes) {
      if (e.length > 3) {
        p = Path.combine(PathOperation.difference, p, _smooth(e));
      }
    }
    for (final b in f.brows) {
      if (b.length > 3) {
        p = Path.combine(PathOperation.difference, p, _smooth(b));
      }
    }
    if (f.outerLip.length > 3) {
      p = Path.combine(PathOperation.difference, p, _smooth(f.outerLip));
    }
    return p;
  }

  void render() {
    _foundation();
    _contour();
    _blush();
    _highlight();
    _eyeshadow();
    _glitter();
    _brows();
    _eyeliner();
    _lashes();
    _lips();
    _freckles();
  }

  // --- Foundation: kulit licin + warna asas ---
  void _foundation() {
    final c = col(Tool.foundation);
    if (c == null) return;
    final a = amt(Tool.foundation);
    final skin = _skinPath();
    // Kulit dilicinkan (imej dikaburkan sedikit dan dicampur).
    canvas.save();
    canvas.clipPath(skin);
    final sigma = math.max(1.0, w * 0.012);
    canvas.saveLayer(
      f.box.inflate(w * 0.3),
      Paint()
        ..color = Colors.white.withValues(alpha: 0.25 + 0.6 * a)
        ..imageFilter = ui.ImageFilter.blur(
            sigmaX: sigma, sigmaY: sigma, tileMode: TileMode.clamp),
    );
    canvas.drawImage(image, Offset.zero, Paint());
    canvas.restore();
    canvas.restore();
    // Warna kulit.
    canvas.drawPath(
        skin,
        _p(c.withValues(alpha: 0.12 + 0.38 * a),
            blend: BlendMode.color, blur: w * 0.02));
  }

  // --- Kontur ---
  void _contour() {
    final c = col(Tool.contour);
    if (c == null) return;
    final a = amt(Tool.contour);
    final oval = _smooth(f.faceOval);
    canvas.save();
    canvas.clipPath(oval);
    canvas.drawPath(
      oval,
      Paint()
        ..color = c.withValues(alpha: 0.5 * a)
        ..style = PaintingStyle.stroke
        ..strokeWidth = w * 0.17
        ..blendMode = BlendMode.multiply
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, w * 0.05),
    );
    // Bawah tulang pipi.
    for (final cheek in f.cheeks) {
      final side = cheek.dx < cx ? -1.0 : 1.0;
      final target = Offset(cx + side * w * 0.5, cheek.dy - w * 0.09);
      Offset ear = f.faceOval.first;
      for (final p in f.faceOval) {
        if ((p - target).distance < (ear - target).distance) ear = p;
      }
      final start = Offset(cheek.dx + side * w * 0.01, cheek.dy + w * 0.02);
      canvas.drawLine(
        start,
        ear,
        Paint()
          ..color = c.withValues(alpha: 0.5 * a)
          ..strokeWidth = w * 0.07
          ..strokeCap = StrokeCap.round
          ..blendMode = BlendMode.multiply
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, w * 0.03),
      );
    }
    canvas.restore();
    // Sisi hidung.
    if (f.noseBridge.length >= 2) {
      final top = f.noseBridge.first, bot = f.noseBridge.last;
      for (final s in [-1.0, 1.0]) {
        canvas.drawLine(
          top + Offset(s * w * 0.05, w * 0.02),
          bot + Offset(s * w * 0.055, 0),
          Paint()
            ..color = c.withValues(alpha: 0.35 * a)
            ..strokeWidth = w * 0.025
            ..strokeCap = StrokeCap.round
            ..blendMode = BlendMode.multiply
            ..maskFilter = MaskFilter.blur(BlurStyle.normal, w * 0.012),
        );
      }
    }
  }

  // --- Blusher ---
  void _blush() {
    final c = col(Tool.blush);
    if (c == null) return;
    final a = amt(Tool.blush);
    canvas.save();
    canvas.clipPath(_smooth(f.faceOval));
    final r = w * 0.19;
    for (final cheek in f.cheeks) {
      final center = cheek + Offset(0, -w * 0.015);
      for (final mode in [BlendMode.srcOver, BlendMode.multiply]) {
        final k = mode == BlendMode.srcOver ? 0.45 : 0.4;
        final shader = ui.Gradient.radial(center, r, [
          c.withValues(alpha: k * a),
          c.withValues(alpha: k * a * 0.35),
          c.withValues(alpha: 0),
        ], [
          0.0,
          0.55,
          1.0
        ]);
        canvas.drawCircle(
            center, r, Paint()..shader = shader..blendMode = mode);
      }
    }
    canvas.restore();
  }

  // --- Highlighter ---
  void _highlight() {
    final c = col(Tool.highlight);
    if (c == null) return;
    final a = amt(Tool.highlight);
    final paint = (double alpha, double blur) =>
        _p(c.withValues(alpha: alpha), blend: BlendMode.screen, blur: blur);
    if (f.noseBridge.length >= 2) {
      final top = f.noseBridge.first + Offset(0, w * 0.03);
      final bot = f.noseBridge.last - Offset(0, w * 0.02);
      canvas.drawLine(
        top,
        bot,
        Paint()
          ..color = c.withValues(alpha: 0.7 * a)
          ..strokeWidth = w * 0.035
          ..strokeCap = StrokeCap.round
          ..blendMode = BlendMode.screen
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, w * 0.014),
      );
    }
    for (final cheek in f.cheeks) {
      final side = cheek.dx < cx ? -1.0 : 1.0;
      final center = cheek + Offset(side * w * 0.03, -w * 0.075);
      canvas.save();
      canvas.translate(center.dx, center.dy);
      canvas.rotate(side * -0.35);
      canvas.drawOval(
          Rect.fromCenter(
              center: Offset.zero, width: w * 0.2, height: w * 0.06),
          paint(0.6 * a, w * 0.02));
      canvas.restore();
    }
    // Penjuru dalam mata.
    for (final e in f.eyes) {
      if (e.length < 4) continue;
      final lid = upperLid(e);
      final inner = _outerPoint(lid) == lid.first ? lid.last : lid.first;
      canvas.drawCircle(inner, w * 0.016, paint(0.7 * a, w * 0.01));
    }
    // Busur Cupid.
    if (f.outerLip.length > 4) {
      var topPt = f.outerLip.first;
      for (final p in f.outerLip) {
        if (p.dy < topPt.dy) topPt = p;
      }
      canvas.drawCircle(topPt + Offset(0, -w * 0.018), w * 0.014,
          paint(0.55 * a, w * 0.008));
    }
  }

  // --- Eyeshadow (kelopak, lipatan, penjuru luar, tulang kening) ---
  void _eyeshadow() {
    final c = col(Tool.eyeshadow);
    if (c == null) return;
    final a = amt(Tool.eyeshadow);
    final dark = shade(c, -0.18);
    for (final eye in f.eyes) {
      if (eye.length < 5) continue;
      final lid = upperLid(eye);
      if (lid.length < 2) continue;
      final eb = boundsOf(eye);
      final lift = math.max(eb.height * 1.1, w * 0.04);
      // Kelopak.
      final lidPath = _band(lid, lift);
      canvas.drawPath(lidPath,
          _p(c.withValues(alpha: 0.55 * a), blur: w * 0.01));
      canvas.drawPath(lidPath,
          _p(c.withValues(alpha: 0.4 * a), blend: BlendMode.multiply, blur: w * 0.012));
      // Lipatan.
      final crease = [for (final p in lid) p + Offset(0, -lift * 0.65)];
      canvas.drawPath(_band(crease, lift * 0.5),
          _p(dark.withValues(alpha: 0.5 * a), blend: BlendMode.multiply, blur: w * 0.012));
      // Penjuru luar lebih gelap.
      final outer = _outerPoint(lid);
      final oc = outer + Offset(0, -lift * 0.35);
      final r = w * 0.065;
      canvas.drawCircle(
        oc,
        r,
        Paint()
          ..shader = ui.Gradient.radial(oc, r, [
            dark.withValues(alpha: 0.65 * a),
            dark.withValues(alpha: 0),
          ])
          ..blendMode = BlendMode.multiply,
      );
      // Tulang kening bercahaya.
      final mid = along(lid, 0.5);
      canvas.drawOval(
        Rect.fromCenter(
            center: mid + Offset(0, -lift * 1.75),
            width: eb.width * 0.8,
            height: lift * 0.55),
        _p(Colors.white.withValues(alpha: 0.28 * a),
            blend: BlendMode.screen, blur: w * 0.015),
      );
    }
  }

  // --- Glitter ---
  void _glitter() {
    final c = col(Tool.glitter);
    if (c == null) return;
    final a = amt(Tool.glitter);
    final rnd = math.Random(7);
    void sparkle(Offset p, double r) {
      canvas.drawCircle(p, r * 1.8,
          _p(c.withValues(alpha: 0.35 * a), blend: BlendMode.plus, blur: r));
      canvas.drawCircle(p, r, _p(c.withValues(alpha: 0.95 * a)));
      canvas.drawCircle(p, r * 0.45, _p(Colors.white.withValues(alpha: 0.95 * a)));
    }

    for (final eye in f.eyes) {
      if (eye.length < 5) continue;
      final lid = upperLid(eye);
      final eb = boundsOf(eye);
      final lift = math.max(eb.height * 1.1, w * 0.04);
      for (var i = 0; i < 40; i++) {
        final t = rnd.nextDouble();
        final base = along(lid, t);
        final s = math.max(0.0, math.sin(math.pi * t));
        final p = base + Offset(0, -rnd.nextDouble() * lift * s);
        sparkle(p, w * (0.003 + rnd.nextDouble() * 0.004));
      }
    }
    for (final cheek in f.cheeks) {
      for (var i = 0; i < 14; i++) {
        final ang = rnd.nextDouble() * 2 * math.pi;
        final rad = math.sqrt(rnd.nextDouble()) * w * 0.1;
        sparkle(cheek + Offset(math.cos(ang) * rad, -w * 0.06 + math.sin(ang) * rad * 0.5),
            w * (0.003 + rnd.nextDouble() * 0.003));
      }
    }
  }

  // --- Kening: warna lembut + helaian rambut ---
  void _brows() {
    final c = col(Tool.brow);
    if (c == null) return;
    final a = amt(Tool.brow);
    final rnd = math.Random(3);
    for (final b in f.brows) {
      if (b.length < 4) continue;
      canvas.drawPath(
          _smooth(b), _p(c.withValues(alpha: 0.4 * a), blur: w * 0.006));
      final cy = centroidOf(b).dy;
      final s = [...b]..sort((p, q) => p.dx.compareTo(q.dx));
      var top = [for (final p in s) if (p.dy <= cy) p];
      var bot = [for (final p in s) if (p.dy > cy) p];
      if (top.length < 2) top = s;
      if (bot.length < 2) bot = s;
      final side = centroidOf(b).dx < cx ? -1.0 : 1.0;
      for (var i = 0; i < 40; i++) {
        final t = rnd.nextDouble();
        final p = along(top, t) + (along(bot, t) - along(top, t)) * rnd.nextDouble();
        final dir = Offset(-side * w * 0.02, -w * 0.006 * (1 - t));
        canvas.drawLine(
          p,
          p + dir,
          Paint()
            ..color = c.withValues(alpha: (0.35 + 0.4 * rnd.nextDouble()) * a)
            ..strokeWidth = math.max(1.0, w * 0.0035)
            ..strokeCap = StrokeCap.round,
        );
      }
    }
  }

  // --- Eyeliner bersayap ---
  void _eyeliner() {
    final c = col(Tool.eyeliner);
    if (c == null) return;
    final a = amt(Tool.eyeliner);
    for (final eye in f.eyes) {
      if (eye.length < 5) continue;
      final lid = upperLid(eye);
      if (lid.length < 2) continue;
      final outer = _outerPoint(lid);
      final side = outer.dx < cx ? -1.0 : 1.0;
      final width = math.max(2.0, w * 0.011);
      final color = c.withValues(alpha: 0.5 + 0.5 * a);
      canvas.drawPath(
        _lineThrough(lid),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 0.6),
      );
      // Sayap.
      final tip = outer + Offset(side * w * 0.06, -w * 0.032);
      final idx = lid.indexOf(outer);
      final near = idx == 0 ? lid[math.min(2, lid.length - 1)] : lid[math.max(0, lid.length - 3)];
      final wing = Path()
        ..moveTo(outer.dx, outer.dy + width * 0.4)
        ..lineTo(tip.dx, tip.dy)
        ..lineTo(near.dx, near.dy - width * 1.1)
        ..close();
      canvas.drawPath(wing, Paint()..color = color..isAntiAlias = true);
    }
  }

  // --- Bulu mata melengkung ---
  void _lashes() {
    final c = col(Tool.lashes);
    if (c == null) return;
    final a = amt(Tool.lashes);
    for (final eye in f.eyes) {
      if (eye.length < 5) continue;
      final lid = upperLid(eye);
      if (lid.length < 2) continue;
      final ec = centroidOf(eye);
      final outer = _outerPoint(lid);
      final side = outer.dx < cx ? -1.0 : 1.0;
      const n = 22;
      for (var i = 0; i < n; i++) {
        final t = i / (n - 1);
        final p = along(lid, t);
        // t menghampiri penjuru luar -> lebih panjang.
        final outerness = _outerPoint(lid) == lid.last ? t : 1 - t;
        var dir = p - ec;
        if (dir.distance == 0) continue;
        dir = dir / dir.distance;
        dir = Offset(dir.dx + side * 0.25 * outerness, dir.dy - 0.7);
        dir = dir / dir.distance;
        final len = w * (0.032 + 0.03 * outerness);
        final end = p + dir * len;
        final ctrl = p + dir * (len * 0.55) + Offset(side * len * 0.25, -len * 0.1);
        final path = Path()
          ..moveTo(p.dx, p.dy)
          ..quadraticBezierTo(ctrl.dx, ctrl.dy, end.dx, end.dy);
        canvas.drawPath(
          path,
          Paint()
            ..color = c.withValues(alpha: 0.9 * a)
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(1.2, w * 0.0055)
            ..strokeCap = StrokeCap.round,
        );
      }
    }
  }

  // --- Lipstik: warna + kedalaman + garis bibir + kilauan ---
  void _lips() {
    final c = col(Tool.lipstick);
    if (c == null || f.outerLip.length < 4) return;
    final a = amt(Tool.lipstick);
    final outer = _smooth(f.outerLip);
    var lips = outer;
    if (f.innerLip.length > 3) {
      final inner = _smooth(f.innerLip);
      // Hanya potong bahagian dalam jika mulut terbuka dengan jelas.
      if (inner.getBounds().height > w * 0.025) {
        lips = Path.combine(PathOperation.difference, outer, inner);
      }
    }
    final edge = math.max(0.8, w * 0.004);
    canvas.drawPath(
        lips, _p(c.withValues(alpha: 0.85 * a), blend: BlendMode.color, blur: edge));
    canvas.drawPath(
        lips, _p(c.withValues(alpha: 0.45 * a), blend: BlendMode.multiply, blur: edge));
    canvas.drawPath(lips, _p(c.withValues(alpha: 0.22 * a), blur: edge));
    // Garis bibir lebih gelap.
    canvas.drawPath(
      outer,
      Paint()
        ..color = shade(c, -0.12).withValues(alpha: 0.35 * a)
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.0, w * 0.005)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, edge),
    );
    // Kilauan pada bibir bawah.
    final cen = centroidOf(f.outerLip);
    final b = boundsOf(f.outerLip);
    final glossC = Offset(cen.dx, cen.dy + (b.bottom - cen.dy) * 0.45);
    canvas.save();
    canvas.clipPath(lips);
    canvas.drawOval(
      Rect.fromCenter(
          center: glossC, width: b.width * 0.42, height: b.height * 0.16),
      _p(Colors.white.withValues(alpha: 0.5), blend: BlendMode.screen, blur: w * 0.01),
    );
    canvas.restore();
  }

  // --- Bintik ---
  void _freckles() {
    final c = col(Tool.freckles);
    if (c == null) return;
    final a = amt(Tool.freckles);
    final rnd = math.Random(11);
    final centers = <Offset>[...f.cheeks];
    if (f.noseBridge.isNotEmpty) {
      centers.add(f.noseBase + Offset(0, -w * 0.06));
    }
    for (final ce in centers) {
      for (var i = 0; i < 22; i++) {
        final ang = rnd.nextDouble() * 2 * math.pi;
        final rad = math.sqrt(rnd.nextDouble()) * w * 0.1;
        canvas.drawCircle(
          ce + Offset(math.cos(ang) * rad, math.sin(ang) * rad * 0.7 - w * 0.03),
          math.max(0.8, w * (0.0028 + rnd.nextDouble() * 0.0035)),
          _p(c.withValues(alpha: (0.25 + 0.5 * rnd.nextDouble()) * a),
              blend: BlendMode.multiply, blur: 0.4),
        );
      }
    }
  }
}


// ===== store.dart =====
/// Alat yang perlu dibeli di kedai.
const Set<Tool> kPremiumTools = {
  Tool.lashes,
  Tool.contour,
  Tool.highlight,
  Tool.freckles,
  Tool.glitter,
  Tool.stickers,
};

const List<String> kPremiumEmojis = [
  '🦄',
  '🧚',
  '💄',
  '🪄',
  '🌟',
  '🍑',
  '🐱',
  '🎉',
  '💋',
  '🥰',
  '🌺',
  '🧸',
];

/// Warna tambahan (dibuka bila beli pek warna).
final Map<Tool, List<Color>> kPremiumColors = {
  Tool.foundation: const [
    Color(0xFFFBE3D0),
    Color(0xFFEBC3A0),
    Color(0xFFC98E68),
    Color(0xFF9C6644),
    Color(0xFF6F4529),
  ],
  Tool.lipstick: const [
    Color(0xFFD81B60),
    Color(0xFF880E4F),
    Color(0xFFFF6F61),
    Color(0xFF7B1FA2),
    Color(0xFF5D1F2B),
    Color(0xFFFF8A65),
  ],
  Tool.blush: const [
    Color(0xFFFFAB91),
    Color(0xFFCE93D8),
    Color(0xFFE57373),
    Color(0xFFFFCC80),
  ],
  Tool.eyeshadow: const [
    Color(0xFF7E57C2),
    Color(0xFF42A5F5),
    Color(0xFFFFB300),
    Color(0xFFEC407A),
    Color(0xFF26A69A),
    Color(0xFF3E2723),
  ],
  Tool.eyeliner: const [
    Color(0xFF1A237E),
    Color(0xFF004D40),
    Color(0xFF6A1B9A),
  ],
  Tool.brush: const [
    Color(0xFFFF5722),
    Color(0xFF00E5FF),
    Color(0xFF76FF03),
    Color(0xFFD500F9),
    Color(0xFFFFD600),
    Color(0xFFFF4081),
  ],
};

class ShopItem {
  const ShopItem(this.id, this.title, this.desc, this.price, this.icon);
  final String id;
  final String title;
  final String desc;
  final int price;
  final IconData icon;
}

const List<ShopItem> kShop = [
  ShopItem('tool_lashes', 'Bulu mata', 'Alat bulu mata melengkung', 150,
      Icons.visibility),
  ShopItem('tool_contour', 'Kontur', 'Bayang pipi, rahang dan hidung', 200,
      Icons.contrast),
  ShopItem('tool_highlight', 'Highlighter',
      'Cahaya pada hidung, pipi dan mata', 200, Icons.wb_sunny),
  ShopItem('tool_freckles', 'Bintik', 'Bintik semula jadi pada pipi', 100,
      Icons.grain),
  ShopItem('tool_glitter', 'Glitter', 'Kerlipan pada mata dan pipi', 250,
      Icons.auto_awesome),
  ShopItem('tool_stickers', 'Stiker', 'Letak emoji pada gambar', 120,
      Icons.emoji_emotions),
  ShopItem('pack_lipstick', 'Pek Lipstik', '6 warna lipstik baru', 180,
      Icons.favorite),
  ShopItem('pack_eyeshadow', 'Pek Eyeshadow', '6 warna eyeshadow baru', 200,
      Icons.remove_red_eye),
  ShopItem('pack_blush', 'Pek Blusher', '4 warna blusher baru', 150,
      Icons.face_retouching_natural),
  ShopItem('pack_foundation', 'Pek Foundation', '5 warna kulit tambahan', 120,
      Icons.face),
  ShopItem('pack_eyeliner', 'Pek Eyeliner', '3 warna eyeliner berwarna', 100,
      Icons.edit),
  ShopItem('pack_brush', 'Pek Berus Neon', '6 warna neon', 100, Icons.brush),
  ShopItem('pack_emoji', 'Pek Emoji', '12 emoji stiker baru', 100,
      Icons.emoji_emotions_outlined),
];

/// Syiling dan barang yang dimiliki (disimpan dalam telefon).
class Inventory extends ChangeNotifier {
  Inventory._();
  static final Inventory I = Inventory._();

  int coins = 100;
  final Set<String> owned = {};

  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      if (!p.containsKey('coins')) await p.setInt('coins', 100);
      coins = p.getInt('coins') ?? 100;
      owned
        ..clear()
        ..addAll(p.getStringList('owned') ?? const <String>[]);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> _save() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt('coins', coins);
      await p.setStringList('owned', owned.toList());
    } catch (_) {}
  }

  Future<void> addCoins(int n) async {
    coins += n;
    notifyListeners();
    await _save();
  }

  bool has(String id) => owned.contains(id);

  Future<bool> buy(ShopItem it) async {
    if (has(it.id) || coins < it.price) return false;
    coins -= it.price;
    owned.add(it.id);
    notifyListeners();
    await _save();
    return true;
  }

  bool hasTool(Tool t) => !kPremiumTools.contains(t) || has('tool_${t.name}');

  List<Color> palette(Tool t) => [
        ...t.palette,
        if (has('pack_${t.name}')) ...(kPremiumColors[t] ?? const <Color>[]),
      ];

  List<String> get emojis => [
        ...kEmojis,
        if (has('pack_emoji')) ...kPremiumEmojis,
      ];
}

class CoinChip extends StatelessWidget {
  const CoinChip({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Inventory.I,
      builder: (context, _) => Chip(
        avatar: const Icon(Icons.monetization_on, color: Colors.amber),
        label: Text('${Inventory.I.coins}',
            style: const TextStyle(fontWeight: FontWeight.bold)),
      ),
    );
  }
}

class ShopScreen extends StatelessWidget {
  const ShopScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Kedai Makeup'),
        actions: const [CoinChip(), SizedBox(width: 12)],
      ),
      body: ListenableBuilder(
        listenable: Inventory.I,
        builder: (context, _) {
          final inv = Inventory.I;
          return ListView(
            padding: const EdgeInsets.all(12),
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(4, 4, 4, 12),
                child: Text(
                    'Menang pertandingan untuk dapat syiling: sertai +20, setiap undi +10, pemenang +100.'),
              ),
              for (final it in kShop)
                Card(
                  child: ListTile(
                    leading: CircleAvatar(child: Icon(it.icon)),
                    title: Text(it.title),
                    subtitle: Text(it.desc),
                    trailing: inv.has(it.id)
                        ? const Chip(label: Text('Dimiliki'))
                        : FilledButton.icon(
                            onPressed: inv.coins >= it.price
                                ? () async {
                                    final ok = await inv.buy(it);
                                    if (context.mounted && ok) {
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(SnackBar(
                                              content: Text(
                                                  '${it.title} dibeli!')));
                                    }
                                  }
                                : null,
                            icon: const Icon(Icons.monetization_on, size: 18),
                            label: Text('${it.price}'),
                          ),
                  ),
                ),
            ],
          );
        },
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
  await Inventory.I.load();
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
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const CoinChip(),
                const SizedBox(width: 12),
                OutlinedButton.icon(
                  onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => const ShopScreen())),
                  icon: const Icon(Icons.storefront),
                  label: const Text('Kedai'),
                ),
              ],
            ),
            const SizedBox(height: 20),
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
              '4. Ambil gambar muka kawan (atau pilih dari galeri) dan makeup pada gambar itu.\n'
              '5. Semua orang undi gambar terbaik. Menang = dapat syiling untuk beli alat makeup di Kedai!',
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

// ---------------------------------------------------------------------------
// Fasa bermain: pilih gambar + makeup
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
  Timer? _timer;
  bool _submitted = false;
  bool _submitting = false;
  Uint8List? _sentPreview;
  ui.Image? _image;
  bool _busy = false;
  String? _note;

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
    _look.dispose();
    super.dispose();
  }

  int get _remaining {
    final ms = widget.state.endsAtMs - DateTime.now().millisecondsSinceEpoch;
    return (ms / 1000).ceil();
  }

  // --- Gambar ---------------------------------------------------------------

  Future<ui.Image> _decode(Uint8List bytes) async {
    final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
    final desc = await ui.ImageDescriptor.encoded(buf);
    final longest = math.max(desc.width, desc.height);
    final f = longest > 1024 ? 1024 / longest : 1.0;
    final codec = await desc.instantiateCodec(
        targetWidth: math.max(1, (desc.width * f).round()),
        targetHeight: math.max(1, (desc.height * f).round()));
    final frame = await codec.getNextFrame();
    codec.dispose();
    desc.dispose();
    buf.dispose();
    return frame.image;
  }

  Future<void> _pick(ImageSource src) async {
    try {
      final x = await ImagePicker().pickImage(
          source: src, maxWidth: 2000, maxHeight: 2000, imageQuality: 90);
      if (x == null) return;
      if (mounted) {
        setState(() {
          _busy = true;
          _note = null;
        });
      }
      final img = await _decode(await x.readAsBytes());
      await _useImage(img);
    } catch (e) {
      if (mounted) setState(() => _note = 'Gagal buka gambar: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _useImage(ui.Image img) async {
    FaceData? face;
    try {
      final dir = await getTemporaryDirectory();
      face = await detectFace(img, dir.path);
    } catch (_) {
      face = null;
    }
    _look.newImage(img.width.toDouble(), img.height.toDouble(), face);
    if (!mounted) return;
    setState(() {
      _image = img;
      _note = (face == null || face.template)
          ? 'Muka tidak dikesan secara automatik. Seret bingkai putih ke muka dan laraskan saiznya, kemudian tekan Siap.'
          : null;
    });
  }

  Future<void> _rotate() async {
    final img = _image;
    if (img == null) return;
    setState(() => _busy = true);
    try {
      final rec = ui.PictureRecorder();
      final c = Canvas(rec);
      c.translate(img.height.toDouble(), 0);
      c.rotate(math.pi / 2);
      c.drawImage(img, Offset.zero, Paint());
      final out = await rec.endRecording().toImage(img.height, img.width);
      await _useImage(out);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _retake() {
    setState(() {
      _image = null;
      _note = null;
    });
  }

  // --- Hantar ---------------------------------------------------------------

  Future<void> _submit() async {
    if (_submitted || _submitting) return;
    final img = _image;
    if (img == null) return;
    _submitting = true;
    try {
      final lo = await renderPng(img, _look.face, _look, maxSide: 600);
      final hi = await renderPng(img, _look.face, _look);
      if (lo == null) return;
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

  // --- Paparan --------------------------------------------------------------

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
              child: Text('Gambar dihantar! Menunggu pemain lain...',
                  style: TextStyle(fontSize: 16)),
            ),
            Text('$mm:$ss'),
            const SizedBox(height: 24),
          ],
        ),
      );
    }

    final img = _image;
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
            if (_note != null && img != null)
              Container(
                width: double.infinity,
                color: Colors.orange.shade800,
                padding: const EdgeInsets.all(8),
                child: Text(_note!,
                    style: const TextStyle(color: Colors.white, fontSize: 12)),
              ),
            Expanded(
              child: img == null
                  ? _PickPanel(
                      busy: _busy,
                      note: _note,
                      onCamera: () => _pick(ImageSource.camera),
                      onGallery: () => _pick(ImageSource.gallery),
                    )
                  : Stack(
                      fit: StackFit.expand,
                      children: [
                        _PhotoCanvas(image: img, look: _look),
                        if (_busy)
                          const Center(child: CircularProgressIndicator()),
                      ],
                    ),
            ),
            if (img != null)
              _Toolbar(
                look: _look,
                onRetake: _retake,
                onRotate: _rotate,
                onSubmit: _submit,
              ),
          ],
        ),
      ),
    );
  }
}

class _PickPanel extends StatelessWidget {
  const _PickPanel({
    required this.busy,
    required this.note,
    required this.onCamera,
    required this.onGallery,
  });
  final bool busy;
  final String? note;
  final VoidCallback onCamera;
  final VoidCallback onGallery;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.white,
      width: double.infinity,
      padding: const EdgeInsets.all(24),
      child: busy
          ? const Center(child: CircularProgressIndicator())
          : Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.add_a_photo,
                    size: 72, color: Theme.of(context).colorScheme.primary),
                const SizedBox(height: 12),
                const Text(
                  'Ambil gambar muka kawan anda, atau pilih gambar dari galeri, kemudian mekapkan gambar itu.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: onCamera,
                  icon: const Icon(Icons.camera_alt),
                  label: const Text('Ambil gambar'),
                  style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(50)),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: onGallery,
                  icon: const Icon(Icons.photo_library),
                  label: const Text('Pilih dari galeri'),
                  style: OutlinedButton.styleFrom(
                      minimumSize: const Size.fromHeight(50)),
                ),
                if (note != null) ...[
                  const SizedBox(height: 12),
                  Text(note!, style: const TextStyle(color: Colors.red)),
                ],
              ],
            ),
    );
  }
}

/// Papan lukisan: gambar + makeup, dengan sentuhan untuk berus, stiker dan
/// laras bingkai muka.
class _PhotoCanvas extends StatefulWidget {
  const _PhotoCanvas({required this.image, required this.look});
  final ui.Image image;
  final MakeupLook look;

  @override
  State<_PhotoCanvas> createState() => _PhotoCanvasState();
}

class _PhotoCanvasState extends State<_PhotoCanvas> {
  BrushStroke? _current;

  @override
  Widget build(BuildContext context) {
    final look = widget.look;
    final iw = widget.image.width.toDouble();
    final ih = widget.image.height.toDouble();
    return Container(
      color: Colors.black,
      child: LayoutBuilder(builder: (context, box) {
        final s = math.min(box.maxWidth / iw, box.maxHeight / ih);
        final dx = (box.maxWidth - iw * s) / 2;
        final dy = (box.maxHeight - ih * s) / 2;
        Offset norm(Offset p) =>
            Offset((p.dx - dx) / s / iw, (p.dy - dy) / s / ih);
        bool inside(Offset n) => n.dx >= 0 && n.dx <= 1 && n.dy >= 0 && n.dy <= 1;
        double brushW() => 0.006 + look.intensity[Tool.brush]! * 0.04;

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (d) {
            if (look.manual) return;
            final n = norm(d.localPosition);
            if (!inside(n)) return;
            if (look.active == Tool.stickers) {
              look.addMark(StickerMark(look.emoji, n,
                  0.06 + look.intensity[Tool.stickers]! * 0.2));
            } else if (look.active == Tool.brush) {
              final st = BrushStroke(
                  look.colors[Tool.brush] ?? Colors.pink, brushW());
              st.pts.add(n);
              look.addMark(st);
            }
          },
          onPanStart: (d) {
            if (look.manual || look.active != Tool.brush) return;
            final n = norm(d.localPosition);
            _current = BrushStroke(
                look.colors[Tool.brush] ?? Colors.pink, brushW())
              ..pts.add(n);
            look.addMark(_current!);
          },
          onPanUpdate: (d) {
            if (look.manual) {
              look.moveTemplate(d.delta / s);
              return;
            }
            if (look.active != Tool.brush || _current == null) return;
            _current!.pts.add(norm(d.localPosition));
            look.touch();
          },
          onPanEnd: (_) => _current = null,
          child: SizedBox.expand(
            child: CustomPaint(painter: PhotoPainter(widget.image, look)),
          ),
        );
      }),
    );
  }
}

class _Toolbar extends StatelessWidget {
  const _Toolbar({
    required this.look,
    required this.onRetake,
    required this.onRotate,
    required this.onSubmit,
  });

  final MakeupLook look;
  final VoidCallback onRetake;
  final VoidCallback onRotate;
  final VoidCallback onSubmit;

  void _openShop(BuildContext context) {
    Navigator.push(
        context, MaterialPageRoute(builder: (_) => const ShopScreen()));
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
      child: ListenableBuilder(
        listenable: Listenable.merge([look, Inventory.I]),
        builder: (context, _) {
          final inv = Inventory.I;

          if (look.manual) {
            final minW = look.imgW * 0.15;
            final maxW = look.imgW * 1.0;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                    'Seret pada gambar untuk gerakkan bingkai putih ke muka. Laraskan saiz dengan slider.',
                    style: TextStyle(fontSize: 12)),
                Row(
                  children: [
                    const Text('Saiz'),
                    Expanded(
                      child: Slider(
                        value: math.min(maxW, math.max(minW, look.tplWidth)),
                        min: minW,
                        max: maxW,
                        onChanged: look.scaleTemplate,
                      ),
                    ),
                    FilledButton(
                        onPressed: look.endManual, child: const Text('Siap')),
                  ],
                ),
              ],
            );
          }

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
                          avatar: Icon(inv.hasTool(t) ? t.icon : Icons.lock,
                              size: 16),
                          label: Text(t.label),
                          selected: look.active == t,
                          onSelected: (_) {
                            if (!inv.hasTool(t)) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                      '${t.label} dikunci. Beli di Kedai.'),
                                  action: SnackBarAction(
                                      label: 'Kedai',
                                      onPressed: () => _openShop(context)),
                                ),
                              );
                              return;
                            }
                            look.setActive(t);
                          },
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
                      for (final e in inv.emojis)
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
                      for (final c in inv.palette(tool))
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
                        ? 'Seret jari pada gambar untuk melukis'
                        : 'Ketuk pada gambar untuk letak stiker',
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
                    onPressed: onRetake,
                    icon: const Icon(Icons.add_a_photo),
                    tooltip: 'Tukar gambar',
                  ),
                  const SizedBox(width: 6),
                  IconButton.outlined(
                    onPressed: onRotate,
                    icon: const Icon(Icons.rotate_right),
                    tooltip: 'Putar gambar',
                  ),
                  const SizedBox(width: 6),
                  IconButton.outlined(
                    onPressed: look.startManual,
                    icon: const Icon(Icons.center_focus_strong),
                    tooltip: 'Laras bingkai muka',
                  ),
                  const SizedBox(width: 6),
                  IconButton.outlined(
                    onPressed: look.canUndo ? look.undo : null,
                    icon: const Icon(Icons.undo),
                    tooltip: 'Buat asal',
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: onSubmit,
                      icon: const Icon(Icons.check),
                      label: const Text('Hantar'),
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

class ResultsView extends StatefulWidget {
  const ResultsView({super.key, required this.state, this.host});
  final GameState state;
  final HostService? host;

  @override
  State<ResultsView> createState() => _ResultsViewState();
}

class _ResultsViewState extends State<ResultsView> {
  int _earned = 0;
  List<String> _lines = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _award());
  }

  Future<void> _award() async {
    final st = widget.state;
    final me = st.players[st.myId];
    if (me == null) return;
    var total = 0;
    final lines = <String>[];
    if (st.players.length < 2) {
      total = 10;
      lines.add('Mod latihan: +10');
    } else {
      total += 20;
      lines.add('Sertai pertandingan: +20');
      if (me.votes > 0) {
        total += me.votes * 10;
        lines.add('${me.votes} undi: +${me.votes * 10}');
      }
      final top = st.players.values.fold<int>(0, (m, p) => math.max(m, p.votes));
      if (top > 0 && me.votes == top) {
        total += 100;
        lines.add('Pemenang: +100');
      }
    }
    await Inventory.I.addCoins(total);
    if (mounted) {
      setState(() {
        _earned = total;
        _lines = lines;
      });
    }
  }

  Future<void> _save(BuildContext context) async {
    final me = widget.state.players[widget.state.myId];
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
          content: Text(ok ? 'Gambar disimpan ke galeri.' : 'Gagal simpan gambar.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final host = widget.host;
    final ranked = state.players.values.toList()
      ..sort((a, b) => b.votes.compareTo(a.votes));
    final top = ranked.isEmpty ? 0 : ranked.first.votes;
    final winners = ranked.where((p) => p.votes == top && top > 0).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Keputusan'),
        actions: const [CoinChip(), SizedBox(width: 12)],
      ),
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
          const SizedBox(height: 12),
          if (_earned > 0)
            Card(
              color: Colors.amber.shade100,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  children: [
                    Text('+$_earned syiling',
                        style: Theme.of(context)
                            .textTheme
                            .titleLarge
                            ?.copyWith(fontWeight: FontWeight.bold)),
                    for (final l in _lines) Text(l),
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      onPressed: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const ShopScreen())),
                      icon: const Icon(Icons.storefront),
                      label: const Text('Belanja di Kedai'),
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 8),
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
            label: const Text('Simpan gambar saya ke galeri'),
          ),
          const SizedBox(height: 8),
          if (host != null)
            OutlinedButton.icon(
              onPressed: host.playAgain,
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
