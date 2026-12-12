import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../theme.dart';
import 'engine.dart';

// ───────────────────────── 3D-просмотр модели ─────────────────────────

class ModelView extends StatefulWidget {
  const ModelView({
    super.key,
    required this.tris,
    required this.bedX,
    required this.bedY,
    required this.height,
  });
  final Float32List? tris; // треугольники в координатах стола (для экрана, упрощённые)
  final double bedX, bedY;
  final double height;

  @override
  State<ModelView> createState() => _ModelViewState();
}

class _ModelViewState extends State<ModelView> {
  double yaw = -0.8, pitch = 0.65, zoom = 1.0;
  Offset pan = Offset.zero;
  double _zoom0 = 1.0;

  @override
  Widget build(BuildContext context) {
    final p = Pal.of(context);
    return GestureDetector(
      onDoubleTap: () => setState(() {
        yaw = -0.8;
        pitch = 0.65;
        zoom = 1.0;
        pan = Offset.zero;
      }),
      onScaleStart: (d) => _zoom0 = zoom,
      onScaleUpdate: (d) {
        setState(() {
          if (d.pointerCount >= 2) {
            zoom = (_zoom0 * d.scale).clamp(0.4, 6.0).toDouble();
            pan += d.focalPointDelta;
          } else {
            yaw -= d.focalPointDelta.dx * 0.01;
            pitch = (pitch + d.focalPointDelta.dy * 0.01).clamp(0.05, 1.5).toDouble();
          }
        });
      },
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Container(
          color: p.panel,
          child: CustomPaint(
            size: Size.infinite,
            painter: _ModelPainter(
              tris: widget.tris,
              bedX: widget.bedX,
              bedY: widget.bedY,
              height: widget.height,
              yaw: yaw,
              pitch: pitch,
              zoom: zoom,
              pan: pan,
              line: p.line,
              text: p.text,
            ),
          ),
        ),
      ),
    );
  }
}

class _ModelPainter extends CustomPainter {
  _ModelPainter({
    required this.tris,
    required this.bedX,
    required this.bedY,
    required this.height,
    required this.yaw,
    required this.pitch,
    required this.zoom,
    required this.pan,
    required this.line,
    required this.text,
  });
  final Float32List? tris;
  final double bedX, bedY, height, yaw, pitch, zoom;
  final Offset pan;
  final Color line, text;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = math.cos(yaw), sy = math.sin(yaw), cp = math.cos(pitch), sp = math.sin(pitch);
    // вектор «к зрителю» d, вправо R, вверх U
    final dx = cp * cy, dy = cp * sy, dz = sp;
    final rx = -sy, ry = cy;
    final ux = -sp * cy, uy = -sp * sy, uz = cp;
    final tx = bedX / 2, ty = bedY / 2, tz = math.min(height, 200.0) / 3;
    final diag = math.sqrt(bedX * bedX + bedY * bedY);
    final s = math.min(size.width, size.height) / diag * 1.25 * zoom;
    final ccx = size.width / 2 + pan.dx, ccy = size.height / 2 + pan.dy;

    Offset proj(double x, double y, double z) {
      final X = x - tx, Y = y - ty, Z = z - tz;
      return Offset(ccx + (X * rx + Y * ry) * s, ccy - (X * ux + Y * uy + Z * uz) * s);
    }

    // стол
    final bed = Path()
      ..moveTo(proj(0, 0, 0).dx, proj(0, 0, 0).dy)
      ..lineTo(proj(bedX, 0, 0).dx, proj(bedX, 0, 0).dy)
      ..lineTo(proj(bedX, bedY, 0).dx, proj(bedX, bedY, 0).dy)
      ..lineTo(proj(0, bedY, 0).dx, proj(0, bedY, 0).dy)
      ..close();
    final gridPaint = Paint()
      ..color = line
      ..strokeWidth = 1;
    canvas.drawPath(bed, Paint()..color = line.withAlpha(60));
    for (var v = 0.0; v <= bedX + 0.1; v += 20) {
      canvas.drawLine(proj(v, 0, 0), proj(v, bedY, 0), gridPaint);
    }
    for (var v = 0.0; v <= bedY + 0.1; v += 20) {
      canvas.drawLine(proj(0, v, 0), proj(bedX, v, 0), gridPaint);
    }
    canvas.drawPath(
      bed,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = text.withAlpha(140),
    );
    // «перед» стола — короткая метка
    canvas.drawLine(proj(bedX * 0.4, 0, 0), proj(bedX * 0.6, 0, 0), Paint()
      ..color = kAccent
      ..strokeWidth = 3);

    final t = tris;
    if (t == null || t.length < 9) return;
    final n = t.length ~/ 9;
    final depth = Float64List(n);
    final nrm = Float64List(n); // освещённость
    final sx = Float32List(n * 6);
    for (var i = 0; i < n; i++) {
      final o = i * 9;
      var dsum = 0.0;
      for (var k = 0; k < 3; k++) {
        final x = t[o + k * 3], y = t[o + k * 3 + 1], z = t[o + k * 3 + 2];
        final pt = proj(x, y, z);
        sx[i * 6 + k * 2] = pt.dx;
        sx[i * 6 + k * 2 + 1] = pt.dy;
        dsum += (x - tx) * dx + (y - ty) * dy + (z - tz) * dz;
      }
      depth[i] = dsum;
      final ax = t[o + 3] - t[o], ay = t[o + 4] - t[o + 1], az = t[o + 5] - t[o + 2];
      final bx = t[o + 6] - t[o], by = t[o + 7] - t[o + 1], bz = t[o + 8] - t[o + 2];
      var nx = ay * bz - az * by, ny = az * bx - ax * bz, nz = ax * by - ay * bx;
      final l = math.sqrt(nx * nx + ny * ny + nz * nz);
      if (l > 1e-12) {
        nx /= l;
        ny /= l;
        nz /= l;
      }
      final facing = (nx * dx + ny * dy + nz * dz).abs();
      nrm[i] = 0.25 + 0.55 * facing + 0.2 * nz.abs();
    }
    final order = List<int>.generate(n, (i) => i);
    order.sort((a, b) => depth[a].compareTo(depth[b]));
    final pos = Float32List(n * 6);
    final col = Int32List(n * 3);
    for (var j = 0; j < n; j++) {
      final i = order[j];
      for (var k = 0; k < 6; k++) {
        pos[j * 6 + k] = sx[i * 6 + k];
      }
      final f = nrm[i].clamp(0.0, 1.0);
      final r = (40 + 30 * f).round(), g = (100 + 80 * f).round(), b = (200 + 55 * f).round();
      final c = (0xFF << 24) | (r << 16) | (g << 8) | b;
      col[j * 3] = c;
      col[j * 3 + 1] = c;
      col[j * 3 + 2] = c;
    }
    final verts = ui.Vertices.raw(ui.VertexMode.triangles, pos, colors: col);
    canvas.drawVertices(verts, BlendMode.src, Paint());
  }

  @override
  bool shouldRepaint(covariant _ModelPainter old) =>
      old.tris != tris ||
      old.yaw != yaw ||
      old.pitch != pitch ||
      old.zoom != zoom ||
      old.pan != pan ||
      old.bedX != bedX ||
      old.bedY != bedY ||
      old.line != line;
}

// ───────────────────────── просмотр слоёв ─────────────────────────

class LayerView extends StatelessWidget {
  const LayerView({super.key, required this.result, required this.layer, required this.bedX, required this.bedY});
  final SliceResult result;
  final int layer;
  final double bedX, bedY;

  @override
  Widget build(BuildContext context) {
    final p = Pal.of(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: Container(
        color: p.panel,
        child: CustomPaint(
          size: Size.infinite,
          painter: _LayerPainter(result: result, layer: layer, bedX: bedX, bedY: bedY, text: p.text, dim: p.dim, line: p.line),
        ),
      ),
    );
  }
}

class _LayerPainter extends CustomPainter {
  _LayerPainter({
    required this.result,
    required this.layer,
    required this.bedX,
    required this.bedY,
    required this.text,
    required this.dim,
    required this.line,
  });
  final SliceResult result;
  final int layer;
  final double bedX, bedY;
  final Color text, dim, line;

  @override
  void paint(Canvas canvas, Size size) {
    final pad = 12.0;
    final s = math.min((size.width - pad * 2) / bedX, (size.height - pad * 2) / bedY);
    final ox = (size.width - bedX * s) / 2, oy = (size.height - bedY * s) / 2;
    // Y вверх: инвертируем
    Offset pt(double x, double y) => Offset(ox + x * s, size.height - (oy + y * s));
    canvas.drawRect(
      Rect.fromPoints(pt(0, 0), pt(bedX, bedY)),
      Paint()
        ..style = PaintingStyle.stroke
        ..color = line
        ..strokeWidth = 1,
    );

    final colors = <int, Color>{
      tOuter: text,
      tInner: dim,
      tInfill: kAccent.withAlpha(150),
      tSolid: kAccent,
      tSupport: const Color(0xFF9A9AA2),
      tBrim: dim,
    };

    void drawLayer(int l, bool faint) {
      if (l < 0 || l >= result.layers) return;
      final a = result.layerStart[l], b = result.layerStart[l + 1];
      for (var type = 0; type <= 5; type++) {
        final buf = <double>[];
        for (var k = a; k < b; k++) {
          if (result.types[k] != type) continue;
          final p0 = pt(result.segs[k * 4], result.segs[k * 4 + 1]);
          final p1 = pt(result.segs[k * 4 + 2], result.segs[k * 4 + 3]);
          buf.add(p0.dx);
          buf.add(p0.dy);
          buf.add(p1.dx);
          buf.add(p1.dy);
        }
        if (buf.isEmpty) continue;
        final c = faint ? line : colors[type]!;
        canvas.drawRawPoints(
          ui.PointMode.lines,
          Float32List.fromList(buf),
          Paint()
            ..color = c
            ..strokeWidth = math.max(1.0, 0.45 * s)
            ..strokeCap = StrokeCap.round,
        );
      }
    }

    drawLayer(layer - 1, true);
    drawLayer(layer, false);
  }

  @override
  bool shouldRepaint(covariant _LayerPainter old) =>
      old.layer != layer || old.result != result || old.text != text || old.line != line;
}
// ───────────────── 3D-предпросмотр нарезанной детали (траектории) ─────────────────

/// Цвета типов траекторий. Не зависят от темы — читаются на любой панели.
const Map<int, Color> kToolColors = <int, Color>{
  tOuter: Color(0xFFFFC24B),
  tInner: Color(0xFFFF7A45),
  tInfill: Color(0xFF4DA3FF),
  tSolid: Color(0xFF9B7BFF),
  tSupport: Color(0xFF3FBF7F),
  tBrim: Color(0xFF8A8A93),
};

const Map<int, String> kToolNames = <int, String>{
  tOuter: 'Внешняя стенка',
  tInner: 'Стенки',
  tInfill: 'Заполнение',
  tSolid: 'Сплошной слой',
  tSupport: 'Поддержки',
  tBrim: 'Кайма',
};

/// Непрерывный кусок сегментов одного типа: [start, end).
class _TpRun {
  const _TpRun(this.type, this.start, this.end);
  final int type, start, end;
}

/// Разбор результата один раз (при новой нарезке), а не на каждом кадре.
class _TpData {
  _TpData(this.result) {
    final ty = result.types;
    runs = List<List<_TpRun>>.generate(result.layers, (l) {
      final a = result.layerStart[l], b = result.layerStart[l + 1];
      final out = <_TpRun>[];
      var s = a;
      for (var k = a; k < b; k++) {
        if (ty[k] != ty[s]) {
          out.add(_TpRun(ty[s], s, k));
          s = k;
        }
      }
      if (s < b) out.add(_TpRun(ty[s], s, b));
      return out;
    });
    final total = result.segs.length ~/ 4;
    // больше ~90k отрезков за кадр телефон рисовать не любит — прореживаем нижние слои
    stride = math.max(1, (total / 90000).ceil());
    height = result.layers > 0 ? result.layerZ[result.layers - 1] : 0.0;
  }
  final SliceResult result;
  late final List<List<_TpRun>> runs;
  late final int stride;
  late final double height;
}

/// Кэш спроецированных на экран точек. Пока камера не двигалась,
/// перелистывание слоёв не пересчитывает уже нарисованное.
class _TpCache {
  double _yaw = double.nan, _pitch = 0, _zoom = 0, _bx = 0, _by = 0;
  Offset _pan = Offset.zero;
  Size _size = Size.zero;
  final Map<int, List<Float32List>> _m = <int, List<Float32List>>{};
  int _fullKey = -1;

  void sync(double yaw, double pitch, double zoom, Offset pan, Size size, double bx, double by) {
    if (yaw == _yaw && pitch == _pitch && zoom == _zoom && pan == _pan && size == _size && bx == _bx && by == _by) return;
    _yaw = yaw;
    _pitch = pitch;
    _zoom = zoom;
    _pan = pan;
    _size = size;
    _bx = bx;
    _by = by;
    clear();
  }

  void clear() {
    _m.clear();
    _fullKey = -1;
  }

  List<Float32List>? get(int key) => _m[key];

  List<Float32List> put(int key, List<Float32List> v) {
    if (key.isOdd) {
      // полное разрешение держим только для одного (текущего) слоя
      if (_fullKey >= 0) _m.remove(_fullKey);
      _fullKey = key;
    }
    _m[key] = v;
    return v;
  }
}

class ToolpathView extends StatefulWidget {
  const ToolpathView({
    super.key,
    required this.result,
    required this.layer,
    required this.bedX,
    required this.bedY,
    this.lineWidth = 0.45,
    this.onlyCurrent = false,
  });
  final SliceResult result;
  final int layer; // верхний видимый слой
  final double bedX, bedY, lineWidth;
  final bool onlyCurrent; // рисовать только текущий слой

  @override
  State<ToolpathView> createState() => _ToolpathViewState();
}

class _ToolpathViewState extends State<ToolpathView> {
  double yaw = -0.8, pitch = 0.55, zoom = 1.0;
  Offset pan = Offset.zero;
  double _zoom0 = 1.0;
  late _TpData _data = _TpData(widget.result);
  final _TpCache _cache = _TpCache();

  @override
  void didUpdateWidget(covariant ToolpathView old) {
    super.didUpdateWidget(old);
    if (old.result != widget.result) {
      _data = _TpData(widget.result);
      _cache.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Pal.of(context);
    return GestureDetector(
      onDoubleTap: () => setState(() {
        yaw = -0.8;
        pitch = 0.55;
        zoom = 1.0;
        pan = Offset.zero;
      }),
      onScaleStart: (d) => _zoom0 = zoom,
      onScaleUpdate: (d) {
        setState(() {
          if (d.pointerCount >= 2) {
            zoom = (_zoom0 * d.scale).clamp(0.4, 8.0).toDouble();
            pan += d.focalPointDelta;
          } else {
            yaw -= d.focalPointDelta.dx * 0.01;
            pitch = (pitch + d.focalPointDelta.dy * 0.01).clamp(0.05, 1.5).toDouble();
          }
        });
      },
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Container(
          color: p.panel,
          child: RepaintBoundary(
            child: CustomPaint(
              size: Size.infinite,
              painter: _ToolpathPainter(
                data: _data,
                cache: _cache,
                layer: widget.layer,
                onlyCurrent: widget.onlyCurrent,
                bedX: widget.bedX,
                bedY: widget.bedY,
                lineWidth: widget.lineWidth,
                yaw: yaw,
                pitch: pitch,
                zoom: zoom,
                pan: pan,
                line: p.line,
                text: p.text,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Проекция одного куска траекторий. Z слоя постоянный, поэтому проекция —
/// это простое смещение + два умножения на точку (быстро даже на слабых телефонах).
Float32List _projectRun(
  Float32List segs,
  _TpRun r,
  int stride,
  double ox,
  double oy,
  double kx,
  double ky,
  double vx,
  double vy,
) {
  final cnt = ((r.end - r.start) / stride).ceil();
  final buf = Float32List(cnt * 4);
  var j = 0;
  for (var k = r.start; k < r.end; k += stride) {
    final o = k * 4;
    final x0 = segs[o], y0 = segs[o + 1], x1 = segs[o + 2], y1 = segs[o + 3];
    buf[j++] = ox + x0 * kx + y0 * ky;
    buf[j++] = oy + x0 * vx + y0 * vy;
    buf[j++] = ox + x1 * kx + y1 * ky;
    buf[j++] = oy + x1 * vx + y1 * vy;
  }
  return j == buf.length ? buf : Float32List.sublistView(buf, 0, j);
}

void _paintBed(Canvas canvas, double bedX, double bedY, Offset Function(double, double, double) proj, Color line, Color text) {
  final bed = Path()
    ..moveTo(proj(0, 0, 0).dx, proj(0, 0, 0).dy)
    ..lineTo(proj(bedX, 0, 0).dx, proj(bedX, 0, 0).dy)
    ..lineTo(proj(bedX, bedY, 0).dx, proj(bedX, bedY, 0).dy)
    ..lineTo(proj(0, bedY, 0).dx, proj(0, bedY, 0).dy)
    ..close();
  canvas.drawPath(bed, Paint()..color = line.withAlpha(60));
  final grid = Paint()
    ..color = line
    ..strokeWidth = 1;
  for (var v = 0.0; v <= bedX + 0.1; v += 20) {
    canvas.drawLine(proj(v, 0, 0), proj(v, bedY, 0), grid);
  }
  for (var v = 0.0; v <= bedY + 0.1; v += 20) {
    canvas.drawLine(proj(0, v, 0), proj(bedX, v, 0), grid);
  }
  canvas.drawPath(
    bed,
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = text.withAlpha(140),
  );
  canvas.drawLine(proj(bedX * 0.4, 0, 0), proj(bedX * 0.6, 0, 0), Paint()
    ..color = kAccent
    ..strokeWidth = 3);
}

class _ToolpathPainter extends CustomPainter {
  _ToolpathPainter({
    required this.data,
    required this.cache,
    required this.layer,
    required this.onlyCurrent,
    required this.bedX,
    required this.bedY,
    required this.lineWidth,
    required this.yaw,
    required this.pitch,
    required this.zoom,
    required this.pan,
    required this.line,
    required this.text,
  });
  final _TpData data;
  final _TpCache cache;
  final int layer;
  final bool onlyCurrent;
  final double bedX, bedY, lineWidth, yaw, pitch, zoom;
  final Offset pan;
  final Color line, text;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = math.cos(yaw), sy = math.sin(yaw), cp = math.cos(pitch), sp = math.sin(pitch);
    final rx = -sy, ry = cy;
    final ux = -sp * cy, uy = -sp * sy, uz = cp;
    final res = data.result;
    final tx = bedX / 2, ty = bedY / 2, tz = math.min(data.height, 200.0) / 3;
    final diag = math.sqrt(bedX * bedX + bedY * bedY);
    final sc = math.min(size.width, size.height) / diag * 1.25 * zoom;
    final ccx = size.width / 2 + pan.dx, ccy = size.height / 2 + pan.dy;

    Offset proj(double x, double y, double z) {
      final X = x - tx, Y = y - ty, Z = z - tz;
      return Offset(ccx + (X * rx + Y * ry) * sc, ccy - (X * ux + Y * uy + Z * uz) * sc);
    }

    _paintBed(canvas, bedX, bedY, proj, line, text);
    if (res.layers == 0) return;

    cache.sync(yaw, pitch, zoom, pan, size, bedX, bedY);

    final top = layer.clamp(0, res.layers - 1).toInt();
    final from = onlyCurrent ? top : 0;
    final kx = rx * sc, ky = ry * sc, vx = -ux * sc, vy = -uy * sc;
    final baseX = ccx - (tx * rx + ty * ry) * sc;
    final baseY = ccy + (tx * ux + ty * uy) * sc;
    final segs = res.segs;

    final pCur = Paint()
      ..strokeWidth = math.max(1.1, lineWidth * sc * 1.1)
      ..strokeCap = StrokeCap.round;
    final pOld = Paint()
      ..strokeWidth = math.max(0.8, lineWidth * sc * 0.85)
      ..strokeCap = StrokeCap.round;

    // снизу вверх: верхние слои перекрывают нижние — получается естественная «деталь»
    for (var l = from; l <= top; l++) {
      final runs = data.runs[l];
      if (runs.isEmpty) continue;
      final isCur = l == top;
      final full = isCur || data.stride == 1;
      final key = l * 2 + (full ? 1 : 0);
      var bufs = cache.get(key);
      if (bufs == null) {
        final stride = full ? 1 : data.stride;
        final oy = baseY - (res.layerZ[l] - tz) * uz * sc;
        bufs = cache.put(key, <Float32List>[
          for (final r in runs) _projectRun(segs, r, stride, baseX, oy, kx, ky, vx, vy),
        ]);
      }
      for (var i = 0; i < runs.length; i++) {
        final buf = bufs[i];
        if (buf.isEmpty) continue;
        final c = kToolColors[runs[i].type] ?? text;
        final paint = isCur ? pCur : pOld;
        paint.color = isCur ? c : c.withAlpha(120);
        canvas.drawRawPoints(ui.PointMode.lines, buf, paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _ToolpathPainter old) =>
      old.data != data ||
      old.layer != layer ||
      old.onlyCurrent != onlyCurrent ||
      old.yaw != yaw ||
      old.pitch != pitch ||
      old.zoom != zoom ||
      old.pan != pan ||
      old.bedX != bedX ||
      old.bedY != bedY ||
      old.lineWidth != lineWidth ||
      old.line != line ||
      old.text != text;
}

/// Легенда цветов под превью.
class ToolpathLegend extends StatelessWidget {
  const ToolpathLegend({super.key, required this.types});
  final List<int> types;

  @override
  Widget build(BuildContext context) {
    final p = Pal.of(context);
    return Wrap(
      spacing: 12,
      runSpacing: 6,
      children: [
        for (final t in types)
          Row(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(color: kToolColors[t] ?? p.dim, borderRadius: BorderRadius.circular(3)),
            ),
            const SizedBox(width: 5),
            Text(kToolNames[t] ?? '', style: TextStyle(fontSize: 11, color: p.dim)),
          ]),
      ],
    );
  }
}
