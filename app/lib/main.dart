import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core.dart';
import 'slicer/slicer_page.dart';
import 'tabs.dart';
import 'theme.dart';

/// Тема: 0 — как в системе, 1 — светлая, 2 — тёмная.
final ValueNotifier<ThemeMode> themeMode = ValueNotifier<ThemeMode>(ThemeMode.system);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final p = await SharedPreferences.getInstance();
  final t = (p.getInt('theme') ?? 0);
  themeMode.value = ThemeMode.values[t < 0 || t > 2 ? 0 : t];
  runApp(const PrinterApp());
}

class PrinterApp extends StatelessWidget {
  const PrinterApp({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ThemeMode>(
        valueListenable: themeMode,
        builder: (_, mode, __) => MaterialApp(
          title: '3D-принтер',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: mode,
          home: const Boot(),
        ),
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

// ───────────────────────── настройки ─────────────────────────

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

  @override
  void dispose() {
    url.dispose();
    token.dispose();
    super.dispose();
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

  Future<void> _setTheme(ThemeMode m) async {
    themeMode.value = m;
    final p = await SharedPreferences.getInstance();
    await p.setInt('theme', m.index);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Настройки'), backgroundColor: Pal.of(context).bg, elevation: 0, scrolledUnderElevation: 0),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          const Label('Подключение'),
          TextField(
            controller: url,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(labelText: 'Адрес сервера', hintText: 'https://printer-bridge.onrender.com', border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: token,
            obscureText: true,
            decoration: InputDecoration(labelText: 'API_TOKEN', border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
          ),
          const SizedBox(height: 16),
          SizedBox(width: double.infinity, child: FilledButton(style: primaryStyle(), onPressed: _save, child: const Text('Сохранить'))),
          const Label('Тема'),
          ValueListenableBuilder<ThemeMode>(
            valueListenable: themeMode,
            builder: (_, m, __) => SegmentedButton<ThemeMode>(
              segments: const [
                ButtonSegment(value: ThemeMode.system, label: Text('Авто')),
                ButtonSegment(value: ThemeMode.light, label: Text('Светлая')),
                ButtonSegment(value: ThemeMode.dark, label: Text('Тёмная')),
              ],
              selected: {m},
              onSelectionChanged: (s) => _setTheme(s.first),
            ),
          ),
        ]),
      );
}

// ───────────────────────── главный экран ─────────────────────────

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.api, required this.onSettings});
  final Api api;
  final VoidCallback onSettings;
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late final Live live = Live(widget.api);
  // слайсер живёт всё время, чтобы не терять модель при переключении вкладок
  late final Widget slicer = SlicerTab(api: widget.api, live: live);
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

  Widget _page() {
    switch (tab) {
      case 0:
        return ControlTab(key: const ValueKey('control'), api: widget.api, live: live);
      case 1:
        return FilesTab(key: const ValueKey('files'), api: widget.api, live: live);
      default:
        return TimelapseTab(key: const ValueKey('timelapse'), api: widget.api);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Pal.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Принтер', style: TextStyle(fontWeight: FontWeight.w700)),
        centerTitle: false,
        backgroundColor: p.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        actions: [
          ListenableBuilder(
            listenable: live,
            builder: (_, __) => Row(children: [
              Tooltip(message: 'Сервер', child: Icon(Icons.circle, size: 10, color: live.serverUp ? kAccent : p.dim)),
              const SizedBox(width: 6),
              Tooltip(message: 'Камера', child: Icon(Icons.circle, size: 10, color: live.deviceOnline ? kAccent : p.dim)),
            ]),
          ),
          IconButton(onPressed: widget.onSettings, icon: const Icon(Icons.settings_outlined)),
        ],
      ),
      body: Stack(fit: StackFit.expand, children: [
        Offstage(offstage: tab != 2, child: slicer),
        if (tab != 2) _page(),
      ]),
      bottomNavigationBar: Container(
        decoration: BoxDecoration(border: Border(top: BorderSide(color: p.line))),
        child: NavigationBar(
          backgroundColor: p.bg,
          elevation: 0,
          indicatorColor: p.panel,
          selectedIndex: tab,
          onDestinationSelected: (i) => setState(() => tab = i),
          destinations: const [
            NavigationDestination(icon: Icon(Icons.videocam_outlined), selectedIcon: Icon(Icons.videocam), label: 'Печать'),
            NavigationDestination(icon: Icon(Icons.folder_outlined), selectedIcon: Icon(Icons.folder), label: 'Файлы'),
            NavigationDestination(icon: Icon(Icons.view_in_ar_outlined), selectedIcon: Icon(Icons.view_in_ar), label: 'Слайсер'),
            NavigationDestination(icon: Icon(Icons.movie_outlined), selectedIcon: Icon(Icons.movie), label: 'Таймлапс'),
          ],
        ),
      ),
    );
  }
}
