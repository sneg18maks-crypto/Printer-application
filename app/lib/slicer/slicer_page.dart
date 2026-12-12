import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core.dart';
import '../tabs.dart' show showSnack;
import '../theme.dart';
import 'engine.dart';
import 'mesh.dart';
import 'viewer.dart';

class SlicerTab extends StatefulWidget {
  const SlicerTab({super.key, required this.api, required this.live});
  final Api api;
  final Live live;
  @override
  State<SlicerTab> createState() => _SlicerTabState();
}

class _SlicerTabState extends State<SlicerTab> {
  final SliceSettings s = SliceSettings();
  String material = 'PLA';

  Float32List? tris; // модель в координатах стола
  Float32List? viewTris; // упрощённая копия для экрана
  String? fileName;
  bool loadingFile = false;

  bool slicing = false;
  double progress = 0;
  String progressMsg = '';
  SliceResult? result;
  bool stale = false;

  int viewMode = 0; // 0 — модель, 1 — слой (2D), 2 — нарезанная деталь (3D)
  double layer = 0;
  bool onlyCurrent = false; // в 3D показывать только текущий слой
  List<int> legendTypes = const []; // какие типы линий реально есть в нарезке
  Timer? _playTimer;
  bool get playing => _playTimer != null;

  bool printAfter = false;
  bool sendingToPrinter = false;
  final scaleCtl = TextEditingController(text: '100');

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  @override
  void dispose() {
    _playTimer?.cancel();
    scaleCtl.dispose();
    super.dispose();
  }

  void _snack(String m) {
    if (!mounted) return;
    showSnack(context, m);
  }

  Future<void> _loadSettings() async {
    final p = await SharedPreferences.getInstance();
    final j = p.getString('slicer');
    if (j != null) {
      try {
        s.applyJson(jsonDecode(j) as Map<String, dynamic>);
      } catch (_) {}
    }
    material = p.getString('slicer_mat') ?? 'PLA';
    if (mounted) setState(() {});
  }

  void _save() {
    SharedPreferences.getInstance().then((p) {
      p.setString('slicer', jsonEncode(s.toJson()));
      p.setString('slicer_mat', material);
    });
  }

  /// Любое изменение настроек: сохраняем и помечаем старый результат устаревшим.
  void _set(VoidCallback f) {
    setState(() {
      f();
      if (result != null) stale = true;
    });
    _save();
  }

  // ───────────── модель ─────────────

  Future<void> _open() async {
    final res = await FilePicker.platform.pickFiles(type: FileType.any, withData: true);
    if (res == null) return;
    final f = res.files.single;
    final bytes = f.bytes;
    if (bytes == null) {
      _snack('Не удалось прочитать файл');
      return;
    }
    if (!f.name.toLowerCase().endsWith('.stl')) {
      _snack('Пока поддерживается только формат STL');
      return;
    }
    setState(() => loadingFile = true);
    try {
      final raw = await compute(parseStlBytes, bytes);
      if (raw.isEmpty) throw Exception('В файле нет треугольников');
      final t = placeOnBed(raw, s.bedX, s.bedY);
      _stopPlay();
      tris = t;
      fileName = f.name;
      result = null;
      stale = false;
      viewMode = 0;
      legendTypes = const [];
      scaleCtl.text = '100';
      await _refreshView();
    } catch (e) {
      _snack('Ошибка: ${e.toString().replaceFirst('Exception: ', '')}');
    }
    if (mounted) setState(() => loadingFile = false);
  }

  Future<void> _refreshView() async {
    final t = tris;
    if (t == null) return;
    final v = t.length ~/ 9 > 22000 ? await compute(decimateForView, t) : t;
    if (mounted) setState(() => viewTris = v);
  }

  Future<void> _apply(Float32List t) async {
    _stopPlay();
    tris = placeOnBed(t, s.bedX, s.bedY);
    result = null;
    stale = false;
    viewMode = 0;
    legendTypes = const [];
    await _refreshView();
  }

  Future<void> _scale() async {
    final t = tris;
    if (t == null) return;
    final pct = double.tryParse(scaleCtl.text.replaceAll(',', '.'));
    if (pct == null || pct < 5 || pct > 1000) {
      _snack('Масштаб от 5 до 1000 %');
      return;
    }
    await _apply(scaleMesh(t, pct / 100));
    scaleCtl.text = '100';
  }

  Future<void> _fit() async {
    final t = tris;
    if (t == null) return;
    final m = meshInfo(t);
    final f = math.min(1.0, math.min((s.bedX - 4) / m.sx, math.min((s.bedY - 4) / m.sy, (s.bedZ - 2) / m.sz)));
    if (f >= 0.9999) {
      _snack('Модель и так помещается');
      return;
    }
    await _apply(scaleMesh(t, f));
  }

  // ───────────── нарезка ─────────────

  Future<void> _slice() async {
    final t = tris;
    if (t == null || slicing) return;
    final m = meshInfo(t);
    if (m.sx > s.bedX || m.sy > s.bedY || m.sz > s.bedZ) {
      _snack('Модель не помещается на стол (${m.sx.toStringAsFixed(0)}×${m.sy.toStringAsFixed(0)}×${m.sz.toStringAsFixed(0)} мм). Нажми «Вписать».');
      return;
    }
    if (s.nozzleTemp < 150 || s.nozzleTemp > 280 || s.bedTemp < 0 || s.bedTemp > 110) {
      _snack('Проверь температуры: сопло 150–280, стол 0–110');
      return;
    }
    _save();
    _stopPlay();
    setState(() {
      slicing = true;
      progress = 0;
      progressMsg = 'Подготовка';
      result = null;
    });
    try {
      final r = await sliceInBackground(t, s, (p, msg) {
        if (mounted) {
          setState(() {
            progress = p;
            progressMsg = msg;
          });
        }
      });
      if (!mounted) return;
      final present = <int>{};
      for (final ty in r.types) present.add(ty);
      setState(() {
        result = r;
        stale = false;
        viewMode = 2; // сразу открываем 3D-предпросмотр нарезанной детали
        onlyCurrent = false;
        layer = (r.layers - 1).toDouble();
        legendTypes = present.toList()..sort();
      });
    } catch (e) {
      _snack('Ошибка нарезки: ${e.toString().replaceFirst('Exception: ', '')}');
    }
    if (mounted) setState(() => slicing = false);
  }

  String _gcodeName() {
    var base = (fileName ?? 'model').replaceAll(RegExp(r'\.stl$', caseSensitive: false), '');
    base = base.replaceAll(RegExp(r'[^A-Za-z0-9_-]+'), '_');
    if (base.replaceAll('_', '').isEmpty) base = 'model';
    return '${base}_${s.layerHeight}mm.gcode';
  }

  Future<void> _send() async {
    final r = result;
    if (r == null || sendingToPrinter) return;
    setState(() => sendingToPrinter = true);
    final err = await widget.api.uploadBytes(r.gcode, _gcodeName(), printNow: printAfter, leveling: false);
    if (mounted) setState(() => sendingToPrinter = false);
    _snack(err ?? 'Файл ушёл на сервер, дальше он загрузится на принтер');
  }

  String _fmtTime(double sec) {
    final m = (sec / 60).round();
    if (m < 60) return '$m мин';
    return '${m ~/ 60} ч ${m % 60} мин';
  }

  void _material(String m) {
    _set(() {
      material = m;
      if (m == 'PLA') {
        s.nozzleTemp = 210;
        s.bedTemp = 60;
        s.fan = 100;
      } else if (m == 'PETG') {
        s.nozzleTemp = 240;
        s.bedTemp = 80;
        s.fan = 50;
      } else {
        s.nozzleTemp = 250;
        s.bedTemp = 100;
        s.fan = 20;
      }
    });
  }

  // ───────────── проигрывание слоёв ─────────────

  void _stopPlay() {
    _playTimer?.cancel();
    _playTimer = null;
  }

  /// Проигрывание печати по слоям (~8 секунд на всю деталь).
  void _togglePlay() {
    final r = result;
    if (r == null) return;
    if (_playTimer != null) {
      setState(_stopPlay);
      return;
    }
    final step = math.max(1, (r.layers / 150).round());
    if (layer.round() >= r.layers - 1) layer = 0;
    _playTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (!mounted) {
        _stopPlay();
        return;
      }
      setState(() {
        final next = layer.round() + step;
        if (next >= r.layers - 1) {
          layer = (r.layers - 1).toDouble();
          _stopPlay();
        } else {
          layer = next.toDouble();
        }
      });
    });
    setState(() {});
  }

  void _stepLayer(int d) {
    final r = result;
    if (r == null) return;
    _stopPlay();
    setState(() => layer = (layer.round() + d).clamp(0, r.layers - 1).toDouble());
  }

  Widget _navBtn(IconData icon, VoidCallback? onTap) => IconButton(
        onPressed: onTap,
        icon: Icon(icon, size: 20),
        padding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
        color: Pal.of(context).text,
      );

  // ───────────── интерфейс ─────────────

  Widget _row(String title, Widget child) => Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: TextStyle(fontSize: 13, color: Pal.of(context).dim)),
          const SizedBox(height: 8),
          child,
        ]),
      );

  Widget _preview() {
    final p = Pal.of(context);
    final m = meshInfo(tris!);
    final r = result;
    final maxL = r == null ? 1 : math.max(1, r.layers - 1);
    final cur = r == null ? 0 : layer.round().clamp(0, r.layers - 1).toInt();

    Widget view;
    if (r != null && viewMode == 2) {
      view = ToolpathView(
        result: r,
        layer: cur,
        bedX: s.bedX,
        bedY: s.bedY,
        lineWidth: s.lineWidth,
        onlyCurrent: onlyCurrent,
      );
    } else if (r != null && viewMode == 1) {
      view = LayerView(result: r, layer: cur, bedX: s.bedX, bedY: s.bedY);
    } else {
      view = ModelView(tris: viewTris, bedX: s.bedX, bedY: s.bedY, height: m.sz);
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      SizedBox(
        height: 340,
        child: Stack(children: [
          Positioned.fill(child: view),
          if (r != null)
            Positioned(
              right: 10,
              top: 10,
              child: Pills<int>(
                items: const [(0, 'Модель'), (1, 'Слой'), (2, '3D')],
                value: viewMode,
                onChanged: (v) {
                  _stopPlay();
                  setState(() => viewMode = v);
                },
              ),
            ),
          if (r != null && viewMode != 0 && stale)
            Positioned(
              left: 10,
              top: 10,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(color: p.panel, borderRadius: BorderRadius.circular(8), border: Border.all(color: p.line)),
                child: Text('старая нарезка', style: TextStyle(fontSize: 11, color: p.dim)),
              ),
            ),
        ]),
      ),
      if (r != null && viewMode != 0) ...[
        Row(children: [
          _navBtn(playing ? Icons.pause : Icons.play_arrow, _togglePlay),
          Expanded(
            child: Slider(
              value: math.min(cur, maxL).toDouble(),
              min: 0,
              max: maxL.toDouble(),
              divisions: r.layers > 1 ? r.layers - 1 : null,
              onChanged: (v) {
                _stopPlay();
                setState(() => layer = v);
              },
            ),
          ),
          _navBtn(Icons.chevron_left, () => _stepLayer(-1)),
          _navBtn(Icons.chevron_right, () => _stepLayer(1)),
          SizedBox(
            width: 56,
            child: Text('${cur + 1}/${r.layers}', textAlign: TextAlign.right, style: TextStyle(color: p.dim, fontSize: 12)),
          ),
        ]),
        Row(children: [
          Text('Z ${r.layerZ[cur].toStringAsFixed(2)} мм', style: TextStyle(color: p.dim, fontSize: 12)),
          const Spacer(),
          if (viewMode == 2)
            TextButton.icon(
              onPressed: () => setState(() => onlyCurrent = !onlyCurrent),
              icon: Icon(onlyCurrent ? Icons.layers_clear : Icons.layers, size: 16),
              label: Text(onlyCurrent ? 'Только слой' : 'Вся деталь', style: const TextStyle(fontSize: 12)),
            ),
        ]),
        const SizedBox(height: 4),
        ToolpathLegend(types: legendTypes),
      ],
    ]);
  }

  Widget _modelInfo() {
    final p = Pal.of(context);
    final m = meshInfo(tris!);
    final fits = m.sx <= s.bedX && m.sy <= s.bedY && m.sz <= s.bedZ;
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(fileName ?? '', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
        const SizedBox(height: 4),
        Text(
          '${m.sx.toStringAsFixed(1)} × ${m.sy.toStringAsFixed(1)} × ${m.sz.toStringAsFixed(1)} мм · ${tris!.length ~/ 9} треугольников',
          style: TextStyle(color: p.dim, fontSize: 13),
        ),
        if (!fits)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text('Не помещается на стол ${s.bedX.round()}×${s.bedY.round()}×${s.bedZ.round()} мм', style: const TextStyle(color: Color(0xFFE5484D), fontSize: 13)),
          ),
        const SizedBox(height: 14),
        Wrap(spacing: 8, runSpacing: 8, children: [
          _btn('Повернуть X', Icons.rotate_90_degrees_cw, () => _apply(rotateMesh(tris!, 0, 90))),
          _btn('Повернуть Y', Icons.rotate_90_degrees_cw, () => _apply(rotateMesh(tris!, 1, 90))),
          _btn('Повернуть Z', Icons.rotate_90_degrees_cw, () => _apply(rotateMesh(tris!, 2, 90))),
          _btn('На грань', Icons.vertical_align_bottom, () => _apply(layFlat(tris!))),
          _btn('Вписать', Icons.fit_screen, _fit),
        ]),
        const SizedBox(height: 14),
        Row(children: [
          SizedBox(
            width: 110,
            child: TextField(
              controller: scaleCtl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(isDense: true, labelText: 'Масштаб', suffixText: '%', border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
            ),
          ),
          const SizedBox(width: 10),
          FilledButton(style: softStyle(context), onPressed: _scale, child: const Text('Применить')),
        ]),
      ]),
    );
  }

  Widget _btn(String label, IconData icon, VoidCallback onTap) => FilledButton.icon(
        style: softStyle(context).copyWith(minimumSize: const WidgetStatePropertyAll(Size(0, 40))),
        onPressed: onTap,
        icon: Icon(icon, size: 16),
        label: Text(label, style: const TextStyle(fontSize: 13)),
      );

  Widget _settings() {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Label('Материал'),
      Panel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Pills<String>(items: const [('PLA', 'PLA'), ('PETG', 'PETG'), ('ABS', 'ABS')], value: material, onChanged: _material),
          const SizedBox(height: 14),
          Row(children: [
            Expanded(child: NumField(label: 'Сопло', suffix: '°C', value: s.nozzleTemp, onChanged: (v) => _set(() => s.nozzleTemp = v))),
            const SizedBox(width: 10),
            Expanded(child: NumField(label: 'Стол', suffix: '°C', value: s.bedTemp, onChanged: (v) => _set(() => s.bedTemp = v))),
          ]),
        ]),
      ),
      const Label('Качество'),
      Panel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _row(
            'Высота слоя, мм',
            Pills<double>(
              items: const [(0.12, '0.12'), (0.16, '0.16'), (0.2, '0.2'), (0.28, '0.28')],
              value: s.layerHeight,
              onChanged: (v) => _set(() => s.layerHeight = v),
            ),
          ),
          _row(
            'Стенок',
            Pills<int>(items: const [(1, '1'), (2, '2'), (3, '3'), (4, '4')], value: s.perimeters, onChanged: (v) => _set(() => s.perimeters = v)),
          ),
          _row(
            'Слоёв сверху / снизу',
            Pills<int>(
              items: const [(3, '3 / 2'), (4, '4 / 3'), (5, '5 / 4'), (6, '6 / 5')],
              value: s.topLayers,
              onChanged: (v) => _set(() {
                s.topLayers = v;
                s.bottomLayers = v - 1;
              }),
            ),
          ),
          _row(
            'Заполнение: ${s.infill.round()}%',
            Slider(value: s.infill.clamp(0, 100).toDouble(), min: 0, max: 100, divisions: 20, onChanged: (v) => _set(() => s.infill = v)),
          ),
          _row(
            'Рисунок заполнения',
            Pills<bool>(items: const [(true, 'Сетка'), (false, 'Линии')], value: s.gridInfill, onChanged: (v) => _set(() => s.gridInfill = v)),
          ),
          _row(
            'Скорость печати: ${s.printSpeed.round()} мм/с',
            Slider(
              value: s.printSpeed.clamp(30, 200).toDouble(),
              min: 30,
              max: 200,
              divisions: 17,
              onChanged: (v) => _set(() {
                s.printSpeed = v;
                s.outerSpeed = v * 0.6;
              }),
            ),
          ),
        ]),
      ),
      const Label('Адгезия и поддержки'),
      Panel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _row(
            'Кайма, мм',
            Pills<double>(items: const [(0.0, 'Нет'), (3.0, '3'), (5.0, '5'), (8.0, '8')], value: s.brim, onChanged: (v) => _set(() => s.brim = v)),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: s.supports,
            onChanged: (v) => _set(() => s.supports = v),
            title: const Text('Генерировать поддержки'),
          ),
          if (s.supports) ...[
            const SizedBox(height: 6),
            _row(
              'Угол нависания, °',
              Pills<double>(items: const [(30.0, '30'), (45.0, '45'), (60.0, '60')], value: s.supportAngle, onChanged: (v) => _set(() => s.supportAngle = v)),
            ),
            _row(
              'Плотность поддержек',
              Pills<double>(items: const [(4.0, 'Редкие'), (2.5, 'Средние'), (1.5, 'Плотные')], value: s.supportSpacing, onChanged: (v) => _set(() => s.supportSpacing = v)),
            ),
          ],
        ]),
      ),
      const Label('Дополнительно'),
      Panel(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: ExpansionTile(
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(bottom: 12),
          shape: const Border(),
          collapsedShape: const Border(),
          title: const Text('Ретракт, вентилятор, координаты'),
          children: [
            Row(children: [
              Expanded(child: NumField(label: 'Ретракт', suffix: 'мм', value: s.retract, onChanged: (v) => _set(() => s.retract = v))),
              const SizedBox(width: 10),
              Expanded(child: NumField(label: 'Вентилятор', suffix: '%', value: s.fan, onChanged: (v) => _set(() => s.fan = v))),
              const SizedBox(width: 10),
              Expanded(child: NumField(label: 'Поток', suffix: '%', value: s.flow * 100, onChanged: (v) => _set(() => s.flow = v / 100))),
            ]),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: s.originCenter,
              onChanged: (v) => _set(() => s.originCenter = v),
              title: const Text('(0,0) в центре стола'),
              subtitle: const Text('Так у штатной прошивки 5M. Меняй, только если печать смещена.'),
            ),
          ],
        ),
      ),
    ]);
  }

  Widget _stat(String label, String value) {
    final p = Pal.of(context);
    return Expanded(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(label, style: TextStyle(fontSize: 12, color: p.dim)),
        const SizedBox(height: 4),
        Text(value, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
      ]),
    );
  }

  Widget _sliceArea() {
    final p = Pal.of(context);
    final r = result;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const SizedBox(height: 18),
      SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          style: primaryStyle(),
          onPressed: slicing ? null : _slice,
          icon: const Icon(Icons.layers, size: 20),
          label: Text(r == null ? 'Нарезать' : 'Нарезать заново'),
        ),
      ),
      if (slicing) ...[
        const SizedBox(height: 12),
        LinearProgressIndicator(value: progress, minHeight: 4, color: kAccent, backgroundColor: p.line, borderRadius: BorderRadius.circular(2)),
        const SizedBox(height: 6),
        Text(progressMsg, style: TextStyle(fontSize: 12, color: p.dim)),
      ],
      if (r != null && !slicing) ...[
        if (stale)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text('Настройки изменились — нарежь заново, чтобы они применились.', style: TextStyle(color: p.dim, fontSize: 13)),
          ),
        const Label('Результат'),
        Panel(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              _stat('Слоёв', '${r.layers}'),
              _stat('Время', '≈ ${_fmtTime(r.seconds)}'),
              _stat('Пластик', '${(r.filamentMm / 1000).toStringAsFixed(1)} м · ${r.filamentGrams.toStringAsFixed(0)} г'),
            ]),
            const SizedBox(height: 12),
            SwitchListTile(contentPadding: EdgeInsets.zero, value: printAfter, onChanged: (v) => setState(() => printAfter = v), title: const Text('Сразу начать печать')),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: primaryStyle(),
                onPressed: sendingToPrinter ? null : _send,
                icon: const Icon(Icons.send, size: 18),
                label: Text(sendingToPrinter ? 'Отправка…' : 'Отправить на принтер'),
              ),
            ),
            ListenableBuilder(
              listenable: widget.live,
              builder: (_, __) {
                final u = widget.live.upload;
                final st = u?['state'];
                if (st == 'sending') {
                  final t = numOf(u!['total']) ?? 0;
                  return Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: LinearProgressIndicator(value: t == 0 ? 0.0 : (numOf(u['sent']) ?? 0) / t, minHeight: 4, color: kAccent, backgroundColor: p.line, borderRadius: BorderRadius.circular(2)),
                  );
                }
                if (st == 'done') return const Padding(padding: EdgeInsets.only(top: 12), child: Text('Файл загружен на принтер'));
                if (st == 'error') return Padding(padding: const EdgeInsets.only(top: 12), child: Text('Ошибка: ${u!['message']}'));
                return const SizedBox();
              },
            ),
            const SizedBox(height: 12),
            Text(
              'Слайсер новый: на первой печати следи за первым слоем и держи руку у кнопки остановки.',
              style: TextStyle(fontSize: 12, color: p.dim),
            ),
          ]),
        ),
      ],
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final p = Pal.of(context);
    if (tris == null) {
      return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
        const SizedBox(height: 24),
        Panel(
          padding: const EdgeInsets.all(24),
          child: Column(children: [
            Icon(Icons.view_in_ar_outlined, size: 48, color: p.dim),
            const SizedBox(height: 12),
            const Text('Слайсер', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text('Открой STL-модель, нарежь её прямо на телефоне и отправь на принтер.', textAlign: TextAlign.center, style: TextStyle(color: p.dim)),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: primaryStyle(),
                onPressed: loadingFile ? null : _open,
                icon: const Icon(Icons.folder_open, size: 20),
                label: Text(loadingFile ? 'Загрузка…' : 'Открыть STL'),
              ),
            ),
          ]),
        ),
        const SizedBox(height: 16),
        Panel(
          padding: const EdgeInsets.all(16),
          child: Text('Настройки по умолчанию: PLA, слой 0.2 мм, заполнение 15 %. Модели с поддержками и без — на выбор.', style: TextStyle(color: p.dim, fontSize: 13)),
        ),
      ]);
    }
    return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
      _preview(),
      const SizedBox(height: 12),
      _modelInfo(),
      const SizedBox(height: 8),
      Row(children: [
        Expanded(child: FilledButton.icon(style: softStyle(context), onPressed: loadingFile ? null : _open, icon: const Icon(Icons.folder_open, size: 18), label: const Text('Другая модель'))),
      ]),
      _settings(),
      _sliceArea(),
    ]);
  }
}

/// Числовое поле, синхронизированное со значением (пресеты материала обновляют его).
class NumField extends StatefulWidget {
  const NumField({super.key, required this.label, required this.value, required this.onChanged, this.suffix});
  final String label;
  final double value;
  final ValueChanged<double> onChanged;
  final String? suffix;
  @override
  State<NumField> createState() => _NumFieldState();
}

class _NumFieldState extends State<NumField> {
  late final TextEditingController c = TextEditingController(text: _fmt(widget.value));

  String _fmt(double v) => v == v.roundToDouble() ? v.round().toString() : v.toString();

  @override
  void didUpdateWidget(covariant NumField old) {
    super.didUpdateWidget(old);
    final cur = double.tryParse(c.text.replaceAll(',', '.'));
    if (cur != widget.value) c.text = _fmt(widget.value);
  }

  @override
  void dispose() {
    c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextField(
        controller: c,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: InputDecoration(
          isDense: true,
          labelText: widget.label,
          suffixText: widget.suffix,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
        ),
        onChanged: (t) {
          final v = double.tryParse(t.replaceAll(',', '.'));
          if (v != null) widget.onChanged(v);
        },
      );
}
