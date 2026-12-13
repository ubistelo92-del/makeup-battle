import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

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
