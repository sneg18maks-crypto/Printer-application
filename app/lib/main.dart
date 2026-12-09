import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() => runApp(const PrinterApp());

// ───────────────────────── helpers ─────────────────────────

num? _n(dynamic v) {
  if (v is num) return v;
  if (v is String) return num.tryParse(v);
  return null;
}

String _deg(dynamic now, dynamic target) {
  final a = _n(now), b = _n(target);
  return '${a == null ? '—' : a.round()}° / ${b == null ? '—' : b.round()}°';
}

double _pct(dynamic v) {
  final x = _n(v) ?? 0;
  final p = x <= 1 ? x * 100 : x;
  return p.clamp(0, 100).toDouble();
}

const _stateNames = {
  'ready': 'Готов',
  'printing': 'Печатает',
  'paused': 'Пауза',
  'pausing': 'Ставится на паузу',
  'heating': 'Нагрев',
  'completed': 'Печать завершена',
  'cancel': 'Отменено',
  'error': 'Ошибка',
  'busy': 'Занят',
  'calibrate_doing': 'Калибровка',
};

// ───────────────────────── API ─────────────────────────

class Api {
  Api(String base, this.token) : base = base.trim().replaceAll(RegExp(r'/+$'), '');
  final String base;
  final String token;

  Map<String, String> get authHeaders => {'x-token': token};
  Map<String, String> get _json => {'x-token': token, 'content-type': 'application/json'};
  String url(String p) => '$base$p';
  Uri ws() => Uri.parse('${base.replaceFirst('http', 'ws')}/app?token=$token');

  Map<String, dynamic> _decode(http.Response r) {
    Map<String, dynamic> j = {};
    try {
      j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
    } catch (_) {}
    if (r.statusCode >= 400) throw Exception(j['error'] ?? 'HTTP ${r.statusCode}');
    return j;
  }

  Future<Map<String, dynamic>> post(String p, [Map<String, dynamic>? body]) async {
    final r = await http
        .post(Uri.parse(url(p)), headers: _json, body: jsonEncode(body ?? {}))
        .timeout(const Duration(seconds: 60));
    return _decode(r);
  }

  Future<Map<String, dynamic>> get(String p) async {
    final r = await http.get(Uri.parse(url(p)), headers: authHeaders).timeout(const Duration(seconds: 60));
    return _decode(r);
  }

  Future<Map<String, dynamic>> delete(String p) async {
    final r = await http.delete(Uri.parse(url(p)), headers: authHeaders).timeout(const Duration(seconds: 60));
    return _decode(r);
  }
}

// ───────────────────────── живое соединение ─────────────────────────

class Live extends ChangeNotifier {
  Live(this.api);
  final Api api;

  WebSocketChannel? _ch;
  StreamSubscription? _sub;
  Timer? _retry;
  bool _disposed = false;

  Uint8List? frame;
  Map<String, dynamic>? detail;
  String? statusMsg;
  bool serverUp = false;
  bool deviceOnline = false;
  Map<String, dynamic>? upload;
  bool watch = false;

  void start() => _connect();

  void _connect() {
    if (_disposed) return;
    try {
      final ch = WebSocketChannel.connect(api.ws());
      _ch = ch;
      _sub = ch.stream.listen(_onData, onDone: _onDown, onError: (_) => _onDown());
      ch.ready.then((_) {
        if (_disposed) return;
        serverUp = true;
        if (watch) _send({'type': 'watch', 'on': true});
        notifyListeners();
      }, onError: (_) {});
    } catch (_) {
      _onDown();
    }
  }

  void _onDown() {
    if (_disposed) return;
    serverUp = false;
    deviceOnline = false;
    _sub?.cancel();
    notifyListeners();
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 3), _connect);
  }

  void _onData(dynamic data) {
    if (data is String) {
      final m = jsonDecode(data) as Map<String, dynamic>;
      switch (m['type']) {
        case 'status':
          detail = (m['detail'] as Map?)?.cast<String, dynamic>();
          deviceOnline = m['device'] == true;
          statusMsg = m['message']?.toString();
          break;
        case 'device':
          deviceOnline = m['online'] == true;
          break;
        case 'upload':
          upload = m;
          break;
      }
    } else if (data is List<int>) {
      frame = data is Uint8List ? data : Uint8List.fromList(data);
    }
    notifyListeners();
  }

  void _send(Map<String, dynamic> m) {
    if (_disposed) return;
    try {
      _ch?.sink.add(jsonEncode(m));
    } catch (_) {}
  }

  void setWatch(bool on) {
    watch = on;
    _send({'type': 'watch', 'on': on});
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _sub?.cancel();
    _ch?.sink.close();
    super.dispose();
  }
}

// ───────────────────────── приложение ─────────────────────────

class PrinterApp extends StatelessWidget {
  const PrinterApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: '3D-принтер',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: Colors.deepOrange, brightness: Brightness.dark, useMaterial3: true),
        home: const Boot(),
      );
}

class Boot extends StatefulWidget {
  const Boot({super.key});
  @override
  State<Boot> createState() => _BootState();
}

class _BootState extends State<Boot> {
  Api? api;
  bool loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    final url = p.getString('url') ?? '';
    final token = p.getString('token') ?? '';
    if (!mounted) return;
    setState(() {
      api = (url.isNotEmpty && token.isNotEmpty) ? Api(url, token) : null;
      loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (loading) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    if (api == null) return SettingsPage(onSaved: _load, canPop: false);
    return HomePage(
      key: ValueKey('${api!.base}|${api!.token}'),
      api: api!,
      onSettings: () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => SettingsPage(onSaved: _load, canPop: true)),
      ),
    );
  }
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.onSaved, required this.canPop});
  final Future<void> Function() onSaved;
  final bool canPop;
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final url = TextEditingController();
  final token = TextEditingController();

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      url.text = p.getString('url') ?? '';
      token.text = p.getString('token') ?? '';
    });
  }

  Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    var u = url.text.trim();
    if (u.isNotEmpty && !u.startsWith('http')) u = 'https://$u';
    await p.setString('url', u);
    await p.setString('token', token.text.trim());
    await widget.onSaved();
    if (widget.canPop && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Подключение')),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          TextField(
            controller: url,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(labelText: 'Адрес сервера', hintText: 'https://printer-bridge.onrender.com'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: token,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'API_TOKEN'),
          ),
          const SizedBox(height: 20),
          FilledButton(onPressed: _save, child: const Text('Сохранить')),
        ]),
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.api, required this.onSettings});
  final Api api;
  final VoidCallback onSettings;
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late final Live live = Live(widget.api);
  int tab = 0;

  @override
  void initState() {
    super.initState();
    live.start();
  }

  @override
  void dispose() {
    live.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      ControlTab(api: widget.api, live: live),
      FilesTab(api: widget.api, live: live),
      TimelapseTab(api: widget.api),
    ];
    return Scaffold(
      appBar: AppBar(
        title: const Text('3D-принтер'),
        actions: [
          ListenableBuilder(
            listenable: live,
            builder: (_, __) => Row(children: [
              Tooltip(message: 'Сервер', child: Icon(Icons.cloud, size: 20, color: live.serverUp ? Colors.green : Colors.red)),
              const SizedBox(width: 8),
              Tooltip(message: 'ESP32', child: Icon(Icons.memory, size: 20, color: live.deviceOnline ? Colors.green : Colors.red)),
            ]),
          ),
          IconButton(onPressed: widget.onSettings, icon: const Icon(Icons.settings)),
        ],
      ),
      body: pages[tab],
      bottomNavigationBar: NavigationBar(
        selectedIndex: tab,
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.videocam), label: 'Печать'),
          NavigationDestination(icon: Icon(Icons.folder), label: 'Файлы'),
          NavigationDestination(icon: Icon(Icons.movie), label: 'Таймлапс'),
        ],
      ),
    );
  }
}

// ───────────────────────── вкладка «Печать» ─────────────────────────

class ControlTab extends StatefulWidget {
  const ControlTab({super.key, required this.api, required this.live});
  final Api api;
  final Live live;
  @override
  State<ControlTab> createState() => _ControlTabState();
}

class _ControlTabState extends State<ControlTab> {
  @override
  void initState() {
    super.initState();
    widget.live.setWatch(true);
  }

  @override
  void dispose() {
    widget.live.setWatch(false);
    super.dispose();
  }

  void _snack(String s) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s), duration: const Duration(seconds: 3)));
  }

  Future<void> _call(String path, Map<String, dynamic> body) async {
    try {
      final r = await widget.api.post(path, body);
      final j = r['json'];
      final code = j is Map ? j['code'] : null;
      if (code != null && code != 0) {
        _snack('Принтер: ${(j as Map)['message'] ?? code}');
      } else if (j == null) {
        _snack('Принтер не ответил');
      } else {
        _snack('Готово');
      }
    } catch (e) {
      _snack('Ошибка: $e');
    }
  }

  Future<void> _job(String action) async {
    if (action == 'cancel') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Остановить печать?'),
          content: const Text('Печать будет отменена, это нельзя отменить.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Нет')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Остановить')),
          ],
        ),
      );
      if (ok != true) return;
    }
    await _call('/api/job', {'action': action});
  }

  Future<void> _askTemp(String label, String key, dynamic cur, int max) async {
    final curN = _n(cur);
    final c = TextEditingController(text: (curN ?? 0) > 0 ? '${curN!.round()}' : '');
    final v = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('$label, °C (0 = выкл)'),
        content: TextField(controller: c, keyboardType: TextInputType.number, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, int.tryParse(c.text.trim())), child: const Text('OK')),
        ],
      ),
    );
    if (v == null) return;
    if (v < 0 || v > max) {
      _snack('Допустимо 0–$max');
      return;
    }
    await _call('/api/temp', {key: v});
  }

  Widget _video(Live l) {
    Widget child;
    if (l.frame != null) {
      child = Image.memory(l.frame!, gaplessPlayback: true, fit: BoxFit.contain, errorBuilder: (_, __, ___) => const SizedBox());
    } else {
      final t = !l.serverUp ? 'Подключаюсь к серверу…' : !l.deviceOnline ? 'ESP32 не в сети' : 'Жду кадр…';
      child = Center(child: Text(t));
    }
    return GestureDetector(
      onTap: l.frame == null ? null : () => Navigator.push(context, MaterialPageRoute(builder: (_) => FullFrame(live: l))),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: AspectRatio(aspectRatio: 4 / 3, child: Container(color: Colors.black, child: child)),
      ),
    );
  }

  Widget _status(Live l) {
    final d = l.detail;
    if (d == null) {
      return Card(
        child: ListTile(
          title: Text(l.deviceOnline ? 'Нет данных от принтера' : 'Нет связи с ESP32'),
          subtitle: l.statusMsg == null ? null : Text(l.statusMsg!),
        ),
      );
    }
    final st = '${d['status'] ?? ''}'.toLowerCase();
    final prog = _pct(d['printProgress']);
    final file = '${d['printFileName'] ?? ''}';
    final layer = d['printLayer'] != null && d['targetPrintLayer'] != null ? '  •  слой ${d['printLayer']}/${d['targetPrintLayer']}' : '';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(_stateNames[st] ?? (st.isEmpty ? '—' : st), style: Theme.of(context).textTheme.titleLarge),
          if (file.isNotEmpty) Text(file, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (st == 'printing' || st == 'paused') ...[
            const SizedBox(height: 10),
            LinearProgressIndicator(value: prog / 100, minHeight: 8),
            const SizedBox(height: 4),
            Text('${prog.toStringAsFixed(0)}%$layer'),
          ],
          const SizedBox(height: 10),
          Row(children: [
            Expanded(child: _tempTile('Сопло', _deg(d['rightTemp'] ?? d['nozzleTemp'], d['rightTargetTemp'] ?? d['nozzleTargetTemp']),
                () => _askTemp('Сопло', 'nozzle', d['rightTargetTemp'] ?? d['nozzleTargetTemp'], 280))),
            const SizedBox(width: 8),
            Expanded(child: _tempTile('Стол', _deg(d['platTemp'], d['platTargetTemp']),
                () => _askTemp('Стол', 'bed', d['platTargetTemp'], 110))),
          ]),
        ]),
      ),
    );
  }

  Widget _tempTile(String label, String value, VoidCallback onTap) => InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(border: Border.all(color: Colors.white24), borderRadius: BorderRadius.circular(10)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label, style: const TextStyle(color: Colors.white60)),
            Text(value, style: const TextStyle(fontSize: 18)),
            const Text('нажми, чтобы задать', style: TextStyle(fontSize: 10, color: Colors.white38)),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.live,
        builder: (context, _) {
          final l = widget.live;
          final st = '${l.detail?['status'] ?? ''}'.toLowerCase();
          final active = {'printing', 'paused', 'pausing', 'heating'}.contains(st);
          return ListView(padding: const EdgeInsets.all(12), children: [
            _video(l),
            const SizedBox(height: 8),
            _status(l),
            Row(children: [
              Expanded(child: FilledButton.tonalIcon(onPressed: st == 'printing' ? () => _job('pause') : null, icon: const Icon(Icons.pause), label: const Text('Пауза'))),
              const SizedBox(width: 6),
              Expanded(child: FilledButton.tonalIcon(onPressed: st == 'paused' ? () => _job('continue') : null, icon: const Icon(Icons.play_arrow), label: const Text('Далее'))),
              const SizedBox(width: 6),
              Expanded(child: FilledButton.tonalIcon(onPressed: active ? () => _job('cancel') : null, icon: const Icon(Icons.stop), label: const Text('Стоп'))),
            ]),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(child: OutlinedButton.icon(onPressed: () => _call('/api/light', {'on': true}), icon: const Icon(Icons.lightbulb), label: const Text('Свет вкл'))),
              const SizedBox(width: 6),
              Expanded(child: OutlinedButton.icon(onPressed: () => _call('/api/light', {'on': false}), icon: const Icon(Icons.lightbulb_outline), label: const Text('Свет выкл'))),
            ]),
          ]);
        },
      );
}

class FullFrame extends StatelessWidget {
  const FullFrame({super.key, required this.live});
  final Live live;
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Камера')),
        backgroundColor: Colors.black,
        body: ListenableBuilder(
          listenable: live,
          builder: (_, __) => Center(
            child: InteractiveViewer(
              child: live.frame == null
                  ? const SizedBox()
                  : Image.memory(live.frame!, gaplessPlayback: true, errorBuilder: (_, __, ___) => const SizedBox()),
            ),
          ),
        ),
      );
}

// ───────────────────────── вкладка «Файлы» ─────────────────────────

class FilesTab extends StatefulWidget {
  const FilesTab({super.key, required this.api, required this.live});
  final Api api;
  final Live live;
  @override
  State<FilesTab> createState() => _FilesTabState();
}

class _FilesTabState extends State<FilesTab> {
  bool printNow = false;
  bool leveling = false;
  bool sending = false;
  double phoneProgress = 0;
  List<String> files = [];
  bool loadingFiles = false;

  void _snack(String s) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
  }

  Future<void> _pickAndUpload() async {
    final res = await FilePicker.platform.pickFiles(withReadStream: true, type: FileType.any);
    if (res == null) return;
    final f = res.files.single;
    if (f.readStream == null) {
      _snack('Не удалось прочитать файл');
      return;
    }
    if (!RegExp(r'\.(gcode|3mf)$', caseSensitive: false).hasMatch(f.name)) {
      _snack('Нужен файл .gcode или .3mf');
      return;
    }
    setState(() {
      sending = true;
      phoneProgress = 0;
    });
    try {
      var sent = 0;
      final counted = f.readStream!.map((chunk) {
        sent += chunk.length;
        if (mounted) setState(() => phoneProgress = f.size == 0 ? 0.0 : sent / f.size);
        return chunk;
      });
      final req = http.MultipartRequest('POST', Uri.parse(widget.api.url('/api/upload')))
        ..headers.addAll(widget.api.authHeaders)
        ..fields['printNow'] = '$printNow'
        ..fields['leveling'] = '$leveling'
        ..fields['name'] = f.name
        ..files.add(http.MultipartFile('file', counted, f.size, filename: f.name));
      final resp = await req.send();
      final body = await resp.stream.bytesToString();
      if (resp.statusCode >= 400) {
        String msg = body;
        try {
          msg = (jsonDecode(body) as Map)['error'].toString();
        } catch (_) {}
        _snack('Ошибка: $msg');
      }
    } catch (e) {
      _snack('Ошибка отправки: $e');
    }
    if (mounted) setState(() => sending = false);
  }

  Future<void> _loadFiles() async {
    setState(() => loadingFiles = true);
    try {
      final r = await widget.api.post('/api/files');
      final j = r['json'];
      final list = (j is Map ? j['gcodeList'] : null) as List? ?? [];
      files = list.map((e) => e is Map ? (e['gcodeFileName'] ?? e['fileName'] ?? '').toString() : e.toString()).where((e) => e.isNotEmpty).toList();
      if (j == null) _snack('Принтер не ответил');
    } catch (e) {
      _snack('Ошибка: $e');
    }
    if (mounted) setState(() => loadingFiles = false);
  }

  Future<void> _print(String name) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Начать печать?'),
        content: Text(name),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Нет')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Печатать')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final r = await widget.api.post('/api/print', {'fileName': name, 'leveling': leveling});
      final j = r['json'];
      final code = j is Map ? j['code'] : null;
      _snack(code == 0 ? 'Печать запущена' : 'Принтер: ${j is Map ? j['message'] ?? code : 'нет ответа'}');
    } catch (e) {
      _snack('Ошибка: $e');
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.live,
        builder: (context, _) {
          final u = widget.live.upload;
          final state = u?['state'];
          double? printerProg;
          if (state == 'sending') {
            final t = _n(u!['total']) ?? 0;
            printerProg = t == 0 ? 0.0 : (_n(u['sent']) ?? 0) / t;
          }
          return ListView(padding: const EdgeInsets.all(12), children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Отправить файл на принтер', style: Theme.of(context).textTheme.titleMedium),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: printNow,
                    onChanged: (v) => setState(() => printNow = v ?? false),
                    title: const Text('Сразу начать печать'),
                  ),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: leveling,
                    onChanged: (v) => setState(() => leveling = v ?? false),
                    title: const Text('Калибровка стола перед печатью'),
                  ),
                  FilledButton.icon(onPressed: sending ? null : _pickAndUpload, icon: const Icon(Icons.upload_file), label: const Text('Выбрать .gcode / .3mf')),
                  if (sending) ...[
                    const SizedBox(height: 10),
                    const Text('Телефон → сервер'),
                    LinearProgressIndicator(value: phoneProgress),
                  ],
                  if (state == 'sending') ...[
                    const SizedBox(height: 10),
                    const Text('Сервер → ESP32 → принтер'),
                    LinearProgressIndicator(value: printerProg),
                  ],
                  if (state == 'done') const Padding(padding: EdgeInsets.only(top: 10), child: Text('✅ Файл загружен на принтер')),
                  if (state == 'error') Padding(padding: const EdgeInsets.only(top: 10), child: Text('❌ ${u!['message']}')),
                ]),
              ),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(child: Text('Файлы на принтере', style: Theme.of(context).textTheme.titleMedium)),
              IconButton(onPressed: loadingFiles ? null : _loadFiles, icon: const Icon(Icons.refresh)),
            ]),
            if (loadingFiles) const LinearProgressIndicator(),
            if (!loadingFiles && files.isEmpty) const Padding(padding: EdgeInsets.all(8), child: Text('Нажми ⟳, чтобы загрузить список')),
            for (final f in files)
              ListTile(
                leading: const Icon(Icons.description),
                title: Text(f, maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: const Icon(Icons.print),
                onTap: () => _print(f),
              ),
          ]);
        },
      );
}

// ───────────────────────── вкладка «Таймлапс» ─────────────────────────

class TimelapseTab extends StatefulWidget {
  const TimelapseTab({super.key, required this.api});
  final Api api;
  @override
  State<TimelapseTab> createState() => _TimelapseTabState();
}

class _TimelapseTabState extends State<TimelapseTab> {
  List<Uint8List> frames = [];
  double pos = 0;
  bool playing = false;
  bool loading = false;
  Timer? timer;
  String info = 'Нажми «Загрузить»';

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    timer?.cancel();
    setState(() {
      loading = true;
      frames = [];
      pos = 0;
      playing = false;
    });
    try {
      final j = await widget.api.get('/api/timelapse');
      final n = (j['count'] as num).toInt();
      final out = <Uint8List>[];
      for (var i = 0; i < n; i++) {
        final r = await http.get(Uri.parse(widget.api.url('/api/timelapse/$i')), headers: widget.api.authHeaders);
        if (r.statusCode == 200) out.add(r.bodyBytes);
        if (!mounted) return;
        if (i % 5 == 0) setState(() => info = 'Загрузка ${i + 1}/$n');
      }
      setState(() {
        frames = out;
        info = out.isEmpty ? 'Кадров пока нет (кадры снимаются во время печати)' : '${out.length} кадров, 1 кадр в ${j['intervalSec']} с';
      });
    } catch (e) {
      info = 'Ошибка: $e';
    }
    if (mounted) setState(() => loading = false);
  }

  void _toggle() {
    if (frames.length < 2) return;
    if (playing) {
      timer?.cancel();
      setState(() => playing = false);
    } else {
      setState(() => playing = true);
      timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (!mounted) return;
        setState(() => pos = (pos + 1) % frames.length);
      });
    }
  }

  Future<void> _clear() async {
    try {
      await widget.api.delete('/api/timelapse');
      timer?.cancel();
      setState(() {
        frames = [];
        playing = false;
        info = 'Очищено';
      });
    } catch (e) {
      setState(() => info = 'Ошибка: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final i = pos.round().clamp(0, frames.isEmpty ? 0 : frames.length - 1).toInt();
    return ListView(padding: const EdgeInsets.all(12), children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: AspectRatio(
          aspectRatio: 4 / 3,
          child: Container(
            color: Colors.black,
            child: frames.isEmpty
                ? Center(child: Text(info, textAlign: TextAlign.center))
                : Image.memory(frames[i], gaplessPlayback: true, errorBuilder: (_, __, ___) => const SizedBox()),
          ),
        ),
      ),
      if (frames.length > 1) Slider(value: pos.clamp(0, frames.length - 1).toDouble(), max: (frames.length - 1).toDouble(), onChanged: (v) => setState(() => pos = v)),
      if (frames.isNotEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text(info, textAlign: TextAlign.center)),
      Row(children: [
        Expanded(child: FilledButton.icon(onPressed: loading ? null : _load, icon: const Icon(Icons.download), label: const Text('Загрузить'))),
        const SizedBox(width: 6),
        IconButton.filledTonal(onPressed: frames.length > 1 ? _toggle : null, icon: Icon(playing ? Icons.pause : Icons.play_arrow)),
        IconButton(onPressed: loading ? null : _clear, icon: const Icon(Icons.delete_outline)),
      ]),
      if (loading) Padding(padding: const EdgeInsets.only(top: 8), child: Text(info, textAlign: TextAlign.center)),
    ]);
  }
}
