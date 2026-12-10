import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'core.dart';
import 'theme.dart';

void showSnack(BuildContext context, String s) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(s), duration: const Duration(seconds: 3)));
}

// ───────────────────────── Печать ─────────────────────────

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
    showSnack(context, s);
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
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Остановить')),
          ],
        ),
      );
      if (ok != true) return;
    }
    await _call('/api/job', {'action': action});
  }

  Future<void> _askTemp(String label, String key, dynamic cur, int max) async {
    final curN = numOf(cur);
    final c = TextEditingController(text: (curN ?? 0) > 0 ? '${curN!.round()}' : '');
    final v = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('$label, °C'),
        content: TextField(
          controller: c,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: const InputDecoration(helperText: '0 — выключить'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          TextButton(onPressed: () => Navigator.pop(ctx, int.tryParse(c.text.trim())), child: const Text('OK')),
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
    final p = Pal.of(context);
    Widget child;
    if (l.frame != null) {
      child = Stack(fit: StackFit.expand, children: [
        Image.memory(l.frame!, gaplessPlayback: true, fit: BoxFit.cover, errorBuilder: (_, __, ___) => const SizedBox()),
        Positioned(
          left: 12,
          top: 12,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(color: const Color(0x99000000), borderRadius: BorderRadius.circular(8)),
            child: const Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.circle, size: 8, color: kAccent),
              SizedBox(width: 6),
              Text('LIVE', style: TextStyle(fontSize: 11, color: Colors.white, letterSpacing: 1)),
            ]),
          ),
        ),
      ]);
    } else {
      final t = !l.serverUp ? 'Подключаюсь к серверу…' : !l.deviceOnline ? 'Камера не в сети' : 'Жду кадр…';
      child = Center(child: Text(t, style: TextStyle(color: p.dim)));
    }
    return GestureDetector(
      onTap: l.frame == null ? null : () => Navigator.push(context, MaterialPageRoute(builder: (_) => FullFrame(live: l))),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: AspectRatio(aspectRatio: 4 / 3, child: Container(color: p.panel, child: child)),
      ),
    );
  }

  Widget _tempTile(String label, String value, VoidCallback onTap) {
    final p = Pal.of(context);
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: TextStyle(fontSize: 12, color: p.dim)),
          const SizedBox(height: 4),
          Text(value, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600)),
        ]),
      ),
    );
  }

  Widget _status(Live l) {
    final p = Pal.of(context);
    final d = l.detail;
    if (d == null) {
      return Panel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(l.deviceOnline ? 'Нет данных от принтера' : 'Нет связи с камерой', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          if (l.statusMsg != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text(l.statusMsg!, style: TextStyle(color: p.dim))),
        ]),
      );
    }
    final st = '${d['status'] ?? ''}'.toLowerCase();
    final prog = pctOf(d['printProgress']);
    final file = '${d['printFileName'] ?? ''}';
    final layer = d['printLayer'] != null && d['targetPrintLayer'] != null ? ' · слой ${d['printLayer']}/${d['targetPrintLayer']}' : '';
    final busy = st == 'printing' || st == 'paused';
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(stateNames[st] ?? (st.isEmpty ? '—' : st), style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700)),
        if (file.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 2), child: Text(file, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: p.dim))),
        if (busy) ...[
          const SizedBox(height: 14),
          LinearProgressIndicator(value: prog / 100, minHeight: 4, color: kAccent, backgroundColor: p.line, borderRadius: BorderRadius.circular(2)),
          const SizedBox(height: 6),
          Text('${prog.toStringAsFixed(0)}%$layer', style: TextStyle(fontSize: 12, color: p.dim)),
        ],
        const SizedBox(height: 18),
        Row(children: [
          _tempTile('Сопло', degText(d['rightTemp'] ?? d['nozzleTemp'], d['rightTargetTemp'] ?? d['nozzleTargetTemp']),
              () => _askTemp('Сопло', 'nozzle', d['rightTargetTemp'] ?? d['nozzleTargetTemp'], 280)),
          Container(width: 1, height: 40, color: p.line, margin: const EdgeInsets.symmetric(horizontal: 14)),
          _tempTile('Стол', degText(d['platTemp'], d['platTargetTemp']), () => _askTemp('Стол', 'bed', d['platTargetTemp'], 110)),
        ]),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.live,
        builder: (context, _) {
          final l = widget.live;
          final st = '${l.detail?['status'] ?? ''}'.toLowerCase();
          final active = {'printing', 'paused', 'pausing', 'heating'}.contains(st);
          return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
            _video(l),
            const SizedBox(height: 12),
            _status(l),
            const SizedBox(height: 12),
            Row(children: [
              Expanded(child: FilledButton.icon(style: softStyle(context), onPressed: st == 'printing' ? () => _job('pause') : null, icon: const Icon(Icons.pause, size: 18), label: const Text('Пауза'))),
              const SizedBox(width: 8),
              Expanded(child: FilledButton.icon(style: softStyle(context), onPressed: st == 'paused' ? () => _job('continue') : null, icon: const Icon(Icons.play_arrow, size: 18), label: const Text('Далее'))),
              const SizedBox(width: 8),
              Expanded(child: FilledButton.icon(style: softStyle(context), onPressed: active ? () => _job('cancel') : null, icon: const Icon(Icons.stop, size: 18), label: const Text('Стоп'))),
            ]),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(child: FilledButton.icon(style: softStyle(context), onPressed: () => _call('/api/light', {'on': true}), icon: const Icon(Icons.lightbulb_outline, size: 18), label: const Text('Свет вкл'))),
              const SizedBox(width: 8),
              Expanded(child: FilledButton.icon(style: softStyle(context), onPressed: () => _call('/api/light', {'on': false}), icon: const Icon(Icons.lightbulb, size: 18), label: const Text('Свет выкл'))),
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
              child: live.frame == null ? const SizedBox() : Image.memory(live.frame!, gaplessPlayback: true, errorBuilder: (_, __, ___) => const SizedBox()),
            ),
          ),
        ),
      );
}

// ───────────────────────── Файлы ─────────────────────────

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
    showSnack(context, s);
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
        var msg = body;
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
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Печатать')),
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
  Widget build(BuildContext context) {
    final p = Pal.of(context);
    return ListenableBuilder(
      listenable: widget.live,
      builder: (context, _) {
        final u = widget.live.upload;
        final state = u?['state'];
        double? printerProg;
        if (state == 'sending') {
          final t = numOf(u!['total']) ?? 0;
          printerProg = t == 0 ? 0.0 : (numOf(u['sent']) ?? 0) / t;
        }
        return ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 24), children: [
          const Label('Отправить файл'),
          Panel(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SwitchListTile(contentPadding: EdgeInsets.zero, value: printNow, onChanged: (v) => setState(() => printNow = v), title: const Text('Сразу начать печать')),
              SwitchListTile(contentPadding: EdgeInsets.zero, value: leveling, onChanged: (v) => setState(() => leveling = v), title: const Text('Калибровка стола перед печатью')),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(style: primaryStyle(), onPressed: sending ? null : _pickAndUpload, icon: const Icon(Icons.upload_file, size: 20), label: const Text('Выбрать .gcode / .3mf')),
              ),
              if (sending) ...[
                const SizedBox(height: 14),
                Text('Телефон → сервер', style: TextStyle(fontSize: 12, color: p.dim)),
                const SizedBox(height: 6),
                LinearProgressIndicator(value: phoneProgress, minHeight: 4, color: kAccent, backgroundColor: p.line, borderRadius: BorderRadius.circular(2)),
              ],
              if (state == 'sending') ...[
                const SizedBox(height: 14),
                Text('Сервер → принтер', style: TextStyle(fontSize: 12, color: p.dim)),
                const SizedBox(height: 6),
                LinearProgressIndicator(value: printerProg, minHeight: 4, color: kAccent, backgroundColor: p.line, borderRadius: BorderRadius.circular(2)),
              ],
              if (state == 'done') const Padding(padding: EdgeInsets.only(top: 12), child: Text('Файл загружен на принтер')),
              if (state == 'error') Padding(padding: const EdgeInsets.only(top: 12), child: Text('Ошибка: ${u!['message']}')),
            ]),
          ),
          Row(children: [
            const Expanded(child: Label('Файлы на принтере')),
            IconButton(onPressed: loadingFiles ? null : _loadFiles, icon: const Icon(Icons.refresh)),
          ]),
          if (loadingFiles) const LinearProgressIndicator(minHeight: 2, color: kAccent),
          if (!loadingFiles && files.isEmpty) Padding(padding: const EdgeInsets.all(8), child: Text('Нажми обновить, чтобы загрузить список', style: TextStyle(color: p.dim))),
          if (files.isNotEmpty)
            Panel(
              padding: EdgeInsets.zero,
              child: Column(children: [
                for (var i = 0; i < files.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: p.line),
                  ListTile(
                    title: Text(files[i], maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: const Icon(Icons.play_arrow_rounded, color: kAccent),
                    onTap: () => _print(files[i]),
                  ),
                ],
              ]),
            ),
        ]);
      },
    );
  }
}

// ───────────────────────── Таймлапс ─────────────────────────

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
        info = out.isEmpty ? 'Кадров пока нет — они снимаются во время печати' : '${out.length} кадров, 1 кадр в ${j['intervalSec']} с';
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
    final p = Pal.of(context);
    final i = pos.round().clamp(0, frames.isEmpty ? 0 : frames.length - 1).toInt();
    return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: AspectRatio(
          aspectRatio: 4 / 3,
          child: Container(
            color: p.panel,
            child: frames.isEmpty
                ? Center(child: Padding(padding: const EdgeInsets.all(16), child: Text(info, textAlign: TextAlign.center, style: TextStyle(color: p.dim))))
                : Image.memory(frames[i], gaplessPlayback: true, fit: BoxFit.cover, errorBuilder: (_, __, ___) => const SizedBox()),
          ),
        ),
      ),
      if (frames.length > 1)
        Slider(value: pos.clamp(0, frames.length - 1).toDouble(), max: (frames.length - 1).toDouble(), onChanged: (v) => setState(() => pos = v)),
      if (frames.isNotEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text(info, textAlign: TextAlign.center, style: TextStyle(color: p.dim))),
      const SizedBox(height: 8),
      Row(children: [
        Expanded(child: FilledButton.icon(style: primaryStyle(), onPressed: loading ? null : _load, icon: const Icon(Icons.download, size: 20), label: const Text('Загрузить'))),
        const SizedBox(width: 8),
        IconButton.filledTonal(onPressed: frames.length > 1 ? _toggle : null, icon: Icon(playing ? Icons.pause : Icons.play_arrow)),
        IconButton(onPressed: loading ? null : _clear, icon: const Icon(Icons.delete_outline)),
      ]),
      if (loading) Padding(padding: const EdgeInsets.only(top: 10), child: Text(info, textAlign: TextAlign.center, style: TextStyle(color: p.dim))),
    ]);
  }
}
