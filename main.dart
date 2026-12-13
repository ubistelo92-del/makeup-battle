import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_gallery_saver_plus/image_gallery_saver_plus.dart';
import 'package:network_info_plus/network_info_plus.dart';

import 'camera_view.dart';
import 'makeup.dart';
import 'net.dart';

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
  Tool _tool = Tool.lipstick;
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
              tool: _tool,
              onTool: (t) => setState(() => _tool = t),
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
    required this.tool,
    required this.onTool,
    required this.onSwitchCamera,
    required this.onSubmit,
  });

  final MakeupLook look;
  final Tool tool;
  final ValueChanged<Tool> onTool;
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
                          onSelected: (_) => onTool(t),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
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
              Row(
                children: [
                  const SizedBox(width: 8),
                  const Text('Keamatan'),
                  Expanded(
                    child: Slider(
                      value: look.intensity[tool]!,
                      min: 0.1,
                      max: 1.0,
                      onChanged:
                          selected == null ? null : (v) => look.setIntensity(tool, v),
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
    final res = await ImageGallerySaverPlus.saveImage(
      bytes,
      quality: 100,
      name: 'makeup_battle_${DateTime.now().millisecondsSinceEpoch}',
    );
    final ok = (res is Map) && (res['isSuccess'] == true);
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
