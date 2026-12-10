import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'buf.dart';

// ───────────────────────── настройки ─────────────────────────

class SliceSettings {
  double layerHeight = 0.2;
  double firstLayerHeight = 0.25;
  double lineWidth = 0.45;
  int perimeters = 2;
  int topLayers = 4;
  int bottomLayers = 3;
  double infill = 15; // %
  bool gridInfill = true;
  double printSpeed = 80; // мм/с
  double outerSpeed = 50;
  double firstLayerSpeed = 25;
  double travelSpeed = 150;
  double nozzleTemp = 210;
  double bedTemp = 60;
  double fan = 100; // %
  double retract = 0.8;
  double retractSpeed = 30;
  double filamentDia = 1.75;
  double flow = 1.0;
  double brim = 0; // мм
  bool supports = false;
  double supportAngle = 45;
  double supportSpacing = 2.5;
  double supportGap = 0.2;
  bool originCenter = true; // (0,0) в центре стола — так у сток-прошивки 5M
  double bedX = 220, bedY = 220, bedZ = 220;

  SliceSettings copy() => SliceSettings()..applyJson(toJson());

  Map<String, dynamic> toJson() => {
        'layerHeight': layerHeight,
        'firstLayerHeight': firstLayerHeight,
        'lineWidth': lineWidth,
        'perimeters': perimeters,
        'topLayers': topLayers,
        'bottomLayers': bottomLayers,
        'infill': infill,
        'gridInfill': gridInfill,
        'printSpeed': printSpeed,
        'outerSpeed': outerSpeed,
        'firstLayerSpeed': firstLayerSpeed,
        'travelSpeed': travelSpeed,
        'nozzleTemp': nozzleTemp,
        'bedTemp': bedTemp,
        'fan': fan,
        'retract': retract,
        'retractSpeed': retractSpeed,
        'filamentDia': filamentDia,
        'flow': flow,
        'brim': brim,
        'supports': supports,
        'supportAngle': supportAngle,
        'supportSpacing': supportSpacing,
        'supportGap': supportGap,
        'originCenter': originCenter,
        'bedX': bedX,
        'bedY': bedY,
        'bedZ': bedZ,
      };

  void applyJson(Map<String, dynamic> m) {
    double d(String k, double def) => (m[k] is num) ? (m[k] as num).toDouble() : def;
    int i(String k, int def) => (m[k] is num) ? (m[k] as num).toInt() : def;
    bool b(String k, bool def) => (m[k] is bool) ? m[k] as bool : def;
    layerHeight = d('layerHeight', layerHeight);
    firstLayerHeight = d('firstLayerHeight', firstLayerHeight);
    lineWidth = d('lineWidth', lineWidth);
    perimeters = i('perimeters', perimeters);
    topLayers = i('topLayers', topLayers);
    bottomLayers = i('bottomLayers', bottomLayers);
    infill = d('infill', infill);
    gridInfill = b('gridInfill', gridInfill);
    printSpeed = d('printSpeed', printSpeed);
    outerSpeed = d('outerSpeed', outerSpeed);
    firstLayerSpeed = d('firstLayerSpeed', firstLayerSpeed);
    travelSpeed = d('travelSpeed', travelSpeed);
    nozzleTemp = d('nozzleTemp', nozzleTemp);
    bedTemp = d('bedTemp', bedTemp);
    fan = d('fan', fan);
    retract = d('retract', retract);
    retractSpeed = d('retractSpeed', retractSpeed);
    filamentDia = d('filamentDia', filamentDia);
    flow = d('flow', flow);
    brim = d('brim', brim);
    supports = b('supports', supports);
    supportAngle = d('supportAngle', supportAngle);
    supportSpacing = d('supportSpacing', supportSpacing);
    supportGap = d('supportGap', supportGap);
    originCenter = b('originCenter', originCenter);
    bedX = d('bedX', bedX);
    bedY = d('bedY', bedY);
    bedZ = d('bedZ', bedZ);
  }
}

/// Типы траекторий (для предпросмотра).
const int tOuter = 0, tInner = 1, tInfill = 2, tSolid = 3, tSupport = 4, tBrim = 5;

class SliceResult {
  SliceResult({
    required this.gcode,
    required this.segs,
    required this.types,
    required this.layerStart,
    required this.layerZ,
    required this.layers,
    required this.seconds,
    required this.filamentMm,
    required this.filamentDia,
  });
  final Uint8List gcode;
  final Float32List segs; // x0,y0,x1,y1 на каждый сегмент
  final Uint8List types;
  final Int32List layerStart; // индекс первого сегмента каждого слоя (+1 элемент в конце)
  final Float32List layerZ;
  final int layers;
  final double seconds;
  final double filamentMm;
  final double filamentDia;

  double get filamentGrams {
    final area = math.pi * math.pow(filamentDia / 2, 2); // мм²
    return filamentMm * area / 1000 * 1.24; // плотность PLA ≈ 1.24 г/см³
  }
}

// ───────────────────────── запуск в фоне ─────────────────────────

void _sliceEntry(List<dynamic> args) {
  final port = args[0] as SendPort;
  try {
    final tris = args[1] as Float32List;
    final s = args[2] as SliceSettings;
    final res = runSlice(tris, s, (p, msg) => port.send(<dynamic>['p', p, msg]));
    port.send(res);
  } catch (e) {
    port.send(<dynamic>['e', e.toString()]);
  }
}

Future<SliceResult> sliceInBackground(
  Float32List tris,
  SliceSettings s,
  void Function(double, String) onProgress,
) async {
  final rp = ReceivePort();
  final c = Completer<SliceResult>();
  final iso = await Isolate.spawn(_sliceEntry, <dynamic>[rp.sendPort, tris, s.copy()]);
  rp.listen((m) {
    if (m is SliceResult) {
      if (!c.isCompleted) c.complete(m);
      rp.close();
      iso.kill();
    } else if (m is List && m.isNotEmpty) {
      if (m[0] == 'p') {
        onProgress((m[1] as num).toDouble(), m[2] as String);
      } else if (m[0] == 'e') {
        if (!c.isCompleted) c.completeError(Exception(m[1].toString()));
        rp.close();
        iso.kill();
      }
    }
  });
  return c.future;
}

// ───────────────────────── геометрия ─────────────────────────

double _hyp(double a, double b) => math.sqrt(a * a + b * b);

double _area(Float64List p) {
  var a = 0.0;
  final n = p.length ~/ 2;
  for (var i = 0; i < n; i++) {
    final j = (i + 1) % n;
    a += p[i * 2] * p[j * 2 + 1] - p[j * 2] * p[i * 2 + 1];
  }
  return a / 2;
}

List<Float64List> _sliceMesh(Float32List tris, double fh, double h, int n) {
  final segs = List<F64Buf>.generate(n, (_) => F64Buf());
  final nt = tris.length ~/ 9;
  for (var t = 0; t < nt; t++) {
    final o = t * 9;
    final ax = tris[o], ay = tris[o + 1], az = tris[o + 2];
    final bx = tris[o + 3], by = tris[o + 4], bz = tris[o + 5];
    final cx = tris[o + 6], cy = tris[o + 7], cz = tris[o + 8];
    final mn = math.min(az, math.min(bz, cz));
    final mx = math.max(az, math.max(bz, cz));
    if (mx - mn < 1e-9) continue;
    var k0 = mn <= fh / 2 ? 0 : ((mn - fh) / h + 0.5 - 1e-9).ceil();
    var k1 = mx < fh / 2 ? -1 : (mx < fh + 0.5 * h ? 0 : ((mx - fh) / h + 0.5 + 1e-9).floor());
    if (k0 < 0) k0 = 0;
    if (k1 > n - 1) k1 = n - 1;
    if (k1 < k0) continue;
    final ux = bx - ax, uy = by - ay, uz = bz - az;
    final vx = cx - ax, vy = cy - ay, vz = cz - az;
    final nx = uy * vz - uz * vy;
    final ny = uz * vx - ux * vz;
    for (var k = k0; k <= k1; k++) {
      final p = k == 0 ? fh / 2 : fh + (k - 0.5) * h;
      final sa = az < p, sb = bz < p, sc = cz < p;
      var cnt = 0;
      var x0 = 0.0, y0 = 0.0, x1 = 0.0, y1 = 0.0;
      if (sa != sb) {
        final f = (p - az) / (bz - az);
        final x = ax + f * (bx - ax), y = ay + f * (by - ay);
        if (cnt == 0) {
          x0 = x;
          y0 = y;
        } else {
          x1 = x;
          y1 = y;
        }
        cnt++;
      }
      if (sb != sc) {
        final f = (p - bz) / (cz - bz);
        final x = bx + f * (cx - bx), y = by + f * (cy - by);
        if (cnt == 0) {
          x0 = x;
          y0 = y;
        } else {
          x1 = x;
          y1 = y;
        }
        cnt++;
      }
      if (sc != sa) {
        final f = (p - cz) / (az - cz);
        final x = cx + f * (ax - cx), y = cy + f * (ay - cy);
        if (cnt == 0) {
          x0 = x;
          y0 = y;
        } else {
          x1 = x;
          y1 = y;
        }
        cnt++;
      }
      if (cnt != 2) continue;
      final dx = x1 - x0, dy = y1 - y0;
      if (dx * dx + dy * dy < 1e-12) continue;
      if (dx * (-ny) + dy * nx < 0) {
        final tx = x0, ty = y0;
        x0 = x1;
        y0 = y1;
        x1 = tx;
        y1 = ty;
      }
      final b = segs[k];
      b.add(x0);
      b.add(y0);
      b.add(x1);
      b.add(y1);
    }
  }
  return segs.map((b) => b.done()).toList();
}

int _qkey(double x, double y) => ((x + 100) * 1000).round() * 4194304 + ((y + 100) * 1000).round();

List<Float64List> _buildLoops(Float64List segs) {
  final n = segs.length ~/ 4;
  if (n == 0) return [];
  final head = <int, int>{};
  final next = Int32List(n);
  for (var s = 0; s < n; s++) {
    final k = _qkey(segs[s * 4], segs[s * 4 + 1]);
    next[s] = head[k] ?? -1;
    head[k] = s;
  }
  final used = Uint8List(n);
  final loops = <Float64List>[];
  for (var s = 0; s < n; s++) {
    if (used[s] == 1) continue;
    final pts = F64Buf();
    final startKey = _qkey(segs[s * 4], segs[s * 4 + 1]);
    pts.add(segs[s * 4]);
    pts.add(segs[s * 4 + 1]);
    var cur = s;
    var closed = false;
    while (true) {
      used[cur] = 1;
      final ex = segs[cur * 4 + 2], ey = segs[cur * 4 + 3];
      final ek = _qkey(ex, ey);
      if (ek == startKey) {
        closed = true;
        break;
      }
      pts.add(ex);
      pts.add(ey);
      var c = head[ek] ?? -1;
      var found = -1;
      while (c != -1) {
        if (used[c] == 0) {
          found = c;
          break;
        }
        c = next[c];
      }
      if (found < 0) break;
      cur = found;
    }
    if (!closed && pts.n >= 6) {
      final dx = pts.a[pts.n - 2] - pts.a[0], dy = pts.a[pts.n - 1] - pts.a[1];
      if (dx * dx + dy * dy < 0.09) closed = true;
    }
    if (closed && pts.n >= 6) loops.add(pts.done());
  }
  return loops;
}

Float64List? _simplify(Float64List p, double tol) {
  final n = p.length ~/ 2;
  if (n < 4) return p;
  final xs = <double>[p[0]], ys = <double>[p[1]];
  var px = p[0], py = p[1];
  for (var i = 1; i < n; i++) {
    final j = (i + 1) % n;
    final nx = p[j * 2], ny = p[j * 2 + 1];
    final x = p[i * 2], y = p[i * 2 + 1];
    final dx = nx - px, dy = ny - py;
    final len = _hyp(dx, dy);
    final d = len < 1e-9 ? _hyp(x - px, y - py) : ((x - px) * dy - (y - py) * dx).abs() / len;
    if (d < tol) continue;
    xs.add(x);
    ys.add(y);
    px = x;
    py = y;
  }
  if (xs.length < 3) return null;
  final out = Float64List(xs.length * 2);
  for (var i = 0; i < xs.length; i++) {
    out[i * 2] = xs[i];
    out[i * 2 + 1] = ys[i];
  }
  return out;
}

List<Float64List> _prepareLoops(List<Float64List> raw) {
  var loops = <Float64List>[];
  for (final r in raw) {
    final s = _simplify(r, 0.01);
    if (s != null && _area(s).abs() > 0.02) loops.add(s);
  }
  if (loops.isEmpty) return loops;
  var bestA = 0.0;
  for (final l in loops) {
    final a = _area(l);
    if (a.abs() > bestA.abs()) bestA = a;
  }
  if (bestA < 0) {
    // модель с «вывернутыми» нормалями — разворачиваем все контуры
    loops = loops.map((l) {
      final n = l.length ~/ 2;
      final r = Float64List(l.length);
      for (var i = 0; i < n; i++) {
        r[i * 2] = l[(n - 1 - i) * 2];
        r[i * 2 + 1] = l[(n - 1 - i) * 2 + 1];
      }
      return r;
    }).toList();
  }
  return loops;
}

/// Смещение контура: d > 0 — внутрь материала, d < 0 — наружу.
Float64List? _offsetLoop(Float64List p, double d) {
  final n = p.length ~/ 2;
  if (n < 3) return null;
  if (d == 0) return p;
  final ex = Float64List(n), ey = Float64List(n);
  for (var i = 0; i < n; i++) {
    final j = (i + 1) % n;
    final dx = p[j * 2] - p[i * 2], dy = p[j * 2 + 1] - p[i * 2 + 1];
    var len = _hyp(dx, dy);
    if (len < 1e-9) len = 1e-9;
    ex[i] = dx / len;
    ey[i] = dy / len;
  }
  var qx = <double>[], qy = <double>[], qe = <int>[];
  for (var i = 0; i < n; i++) {
    final pi = (i - 1 + n) % n;
    final n0x = -ey[pi], n0y = ex[pi], n1x = -ey[i], n1y = ex[i];
    final den = 1 + n0x * n1x + n0y * n1y;
    final x = p[i * 2], y = p[i * 2 + 1];
    if (den < 0.15) {
      qx.add(x + n0x * d);
      qy.add(y + n0y * d);
      qe.add(-1);
      qx.add(x + n1x * d);
      qy.add(y + n1y * d);
      qe.add(i);
    } else {
      qx.add(x + (n0x + n1x) / den * d);
      qy.add(y + (n0y + n1y) / den * d);
      qe.add(i);
    }
  }
  for (var pass = 0; pass < 4; pass++) {
    final m = qx.length;
    if (m < 3) return null;
    final drop = Uint8List(m);
    var changed = false;
    for (var k = 0; k < m; k++) {
      if (qe[k] < 0) continue;
      final k2 = (k + 1) % m;
      if (drop[k] == 1 || drop[k2] == 1) continue;
      final dx = qx[k2] - qx[k], dy = qy[k2] - qy[k];
      if (dx * ex[qe[k]] + dy * ey[qe[k]] <= 1e-9) {
        drop[k2] = 1;
        changed = true;
      }
    }
    if (!changed) break;
    final nx = <double>[], ny = <double>[];
    final ne = <int>[];
    for (var k = 0; k < m; k++) {
      if (drop[k] == 0) {
        nx.add(qx[k]);
        ny.add(qy[k]);
        ne.add(qe[k]);
      }
    }
    qx = nx;
    qy = ny;
    qe = ne;
  }
  final m = qx.length;
  if (m < 3) return null;
  final out = Float64List(m * 2);
  for (var i = 0; i < m; i++) {
    out[i * 2] = qx[i];
    out[i * 2 + 1] = qy[i];
  }
  final a0 = _area(p), a1 = _area(out);
  if (a0 * a1 <= 0 || a1.abs() < 0.02) return null;
  return out;
}

Uint8List _rasterize(List<Float64List> loops, double g, double gx0, double gy0, int nx, int ny) {
  final m = Uint8List(nx * ny);
  final xs = <double>[];
  for (var r = 0; r < ny; r++) {
    final yc = gy0 + (r + 0.5) * g;
    xs.clear();
    for (final l in loops) {
      final n = l.length ~/ 2;
      for (var i = 0; i < n; i++) {
        final j = (i + 1) % n;
        final y0 = l[i * 2 + 1], y1 = l[j * 2 + 1];
        if ((y0 <= yc && yc < y1) || (y1 <= yc && yc < y0)) {
          xs.add(l[i * 2] + (yc - y0) / (y1 - y0) * (l[j * 2] - l[i * 2]));
        }
      }
    }
    xs.sort();
    for (var k = 0; k + 1 < xs.length; k += 2) {
      var c0 = ((xs[k] - gx0) / g - 0.5).ceil();
      var c1 = ((xs[k + 1] - gx0) / g - 0.5).ceil();
      if (c0 < 0) c0 = 0;
      if (c1 > nx) c1 = nx;
      for (var c = c0; c < c1; c++) {
        m[r * nx + c] = 1;
      }
    }
  }
  return m;
}

/// Параллельные линии под углом, обрезанные по контурам (чётно-нечётное правило).
void _hatch(
  List<Float64List> loops,
  double angleDeg,
  double spacing,
  void Function(double x0, double y0, double x1, double y1, int line) emit,
) {
  final a = angleDeg * math.pi / 180;
  final ca = math.cos(a), sa = math.sin(a);
  final rot = <Float64List>[];
  for (final l in loops) {
    final n = l.length ~/ 2;
    final r = Float64List(l.length);
    for (var i = 0; i < n; i++) {
      final x = l[i * 2], y = l[i * 2 + 1];
      r[i * 2] = x * ca + y * sa;
      r[i * 2 + 1] = -x * sa + y * ca;
    }
    rot.add(r);
  }
  var vmin = double.infinity, vmax = -double.infinity;
  for (final r in rot) {
    for (var i = 1; i < r.length; i += 2) {
      if (r[i] < vmin) vmin = r[i];
      if (r[i] > vmax) vmax = r[i];
    }
  }
  if (vmin > vmax) return;
  final k0 = (vmin / spacing).ceil(), k1 = (vmax / spacing).floor();
  final us = <double>[];
  for (var k = k0; k <= k1; k++) {
    final v = k * spacing;
    us.clear();
    for (final r in rot) {
      final n = r.length ~/ 2;
      for (var i = 0; i < n; i++) {
        final j = (i + 1) % n;
        final v0 = r[i * 2 + 1], v1 = r[j * 2 + 1];
        if ((v0 <= v && v < v1) || (v1 <= v && v < v0)) {
          us.add(r[i * 2] + (v - v0) / (v1 - v0) * (r[j * 2] - r[i * 2]));
        }
      }
    }
    us.sort();
    for (var q = 0; q + 1 < us.length; q += 2) {
      final u0 = us[q], u1 = us[q + 1];
      if (u1 - u0 < 0.3) continue;
      emit(u0 * ca - v * sa, u0 * sa + v * ca, u1 * ca - v * sa, u1 * sa + v * ca, k);
    }
  }
}

class _Run {
  _Run(this.x0, this.y0, this.x1, this.y1, this.line);
  final double x0, y0, x1, y1;
  final int line;
}

// ───────────────────────── основной алгоритм ─────────────────────────

SliceResult runSlice(Float32List tris, SliceSettings S, void Function(double, String) progress) {
  var maxZ = 0.0;
  for (var i = 2; i < tris.length; i += 3) {
    if (tris[i] > maxZ) maxZ = tris[i];
  }
  if (maxZ <= 0.05) throw Exception('Модель плоская или пустая');
  final fh = S.firstLayerHeight, h = S.layerHeight, w = S.lineWidth;
  final n = maxZ <= fh ? 1 : 1 + ((maxZ - fh) / h - 1e-6).ceil();
  final tops = List<double>.generate(n, (k) => fh + k * h);

  progress(0.02, 'Нарезка модели на слои');
  final rawSegs = _sliceMesh(tris, fh, h, n);
  progress(0.15, 'Построение контуров');
  final loopsOf = <List<Float64List>>[];
  for (final s in rawSegs) {
    loopsOf.add(_prepareLoops(_buildLoops(s)));
  }

  var minX = double.infinity, minY = double.infinity, maxX = -double.infinity, maxY = -double.infinity;
  for (final L in loopsOf) {
    for (final l in L) {
      for (var i = 0; i < l.length; i += 2) {
        if (l[i] < minX) minX = l[i];
        if (l[i] > maxX) maxX = l[i];
        if (l[i + 1] < minY) minY = l[i + 1];
        if (l[i + 1] > maxY) maxY = l[i + 1];
      }
    }
  }
  if (minX > maxX) throw Exception('После нарезки не осталось контуров. Проверьте модель.');
  const mg = 3.0;
  minX -= mg;
  minY -= mg;
  maxX += mg;
  maxY += mg;
  var g = 0.5;
  final W = maxX - minX, H = maxY - minY;
  if ((W / g) * (H / g) > 250000) g = math.sqrt(W * H / 250000);
  final nx = (W / g).ceil(), ny = (H / g).ceil();
  final gx0 = minX, gy0 = minY;
  final cells = nx * ny;
  final zero = Uint8List(cells);
  final masks = <int, Uint8List>{};
  Uint8List maskOf(int i) {
    if (i < 0 || i >= n) return zero;
    var m = masks[i];
    if (m == null) {
      m = _rasterize(loopsOf[i], g, gx0, gy0, nx, ny);
      masks[i] = m;
    }
    return m;
  }

  final T = math.max(1, S.topLayers), B = math.max(0, S.bottomLayers);
  final above = Uint8List(cells), below = Uint8List(cells);
  for (var j = 1; j <= T; j++) {
    final m = maskOf(j);
    for (var c = 0; c < cells; c++) {
      above[c] += m[c];
    }
  }

  // ── карта нависаний для поддержек ──
  Float32List? supTop;
  if (S.supports) {
    progress(0.2, 'Поиск нависаний');
    final st = Float32List(cells);
    for (var c = 0; c < cells; c++) {
      st[c] = -1;
    }
    final thr = math.sin(S.supportAngle * math.pi / 180);
    final nt = tris.length ~/ 9;
    for (var t = 0; t < nt; t++) {
      final o = t * 9;
      final ax = tris[o], ay = tris[o + 1], az = tris[o + 2];
      final bx = tris[o + 3], by = tris[o + 4], bz = tris[o + 5];
      final cx = tris[o + 6], cy = tris[o + 7], cz = tris[o + 8];
      final ux = bx - ax, uy = by - ay, uz = bz - az;
      final vx = cx - ax, vy = cy - ay, vz = cz - az;
      final nX = uy * vz - uz * vy, nY = uz * vx - ux * vz, nZ = ux * vy - uy * vx;
      final len = math.sqrt(nX * nX + nY * nY + nZ * nZ);
      if (len < 1e-12) continue;
      if (nZ / len >= -thr) continue;
      if (math.max(az, math.max(bz, cz)) < 0.1) continue;
      final det = ux * vy - uy * vx;
      if (det.abs() < 1e-12) continue;
      final c0 = math.max(0, ((math.min(ax, math.min(bx, cx)) - gx0) / g).floor());
      final c1 = math.min(nx - 1, ((math.max(ax, math.max(bx, cx)) - gx0) / g).floor());
      final r0 = math.max(0, ((math.min(ay, math.min(by, cy)) - gy0) / g).floor());
      final r1 = math.min(ny - 1, ((math.max(ay, math.max(by, cy)) - gy0) / g).floor());
      for (var r = r0; r <= r1; r++) {
        for (var c = c0; c <= c1; c++) {
          final px = gx0 + (c + 0.5) * g - ax, py = gy0 + (r + 0.5) * g - ay;
          final s = (px * vy - py * vx) / det, tt = (ux * py - uy * px) / det;
          if (s < -0.02 || tt < -0.02 || s + tt > 1.02) continue;
          final z = az + s * uz + tt * vz;
          final idx = r * nx + c;
          if (z > st[idx]) st[idx] = z;
        }
      }
    }
    final tmp = Float32List(cells);
    for (var r = 0; r < ny; r++) {
      for (var c = 0; c < nx; c++) {
        var m = -1.0;
        for (var dr = -1; dr <= 1; dr++) {
          for (var dc = -1; dc <= 1; dc++) {
            final rr = r + dr, cc = c + dc;
            if (rr < 0 || cc < 0 || rr >= ny || cc >= nx) continue;
            final v = st[rr * nx + cc];
            if (v > m) m = v;
          }
        }
        tmp[r * nx + c] = m;
      }
    }
    supTop = tmp;
  }

  // ── G-code ──
  final out = StringBuffer();
  final pSegs = F32Buf();
  final pTypes = U8Buf();
  final layerStart = <int>[];
  final layerZ = <double>[];
  final ox = S.originCenter ? S.bedX / 2 : 0.0;
  final oy = S.originCenter ? S.bedY / 2 : 0.0;
  final fil = math.pi * math.pow(S.filamentDia / 2, 2);
  var cx = 0.0, cy = 0.0, cz = 0.0;
  var curF = -1.0;
  var retracted = false;
  var layerIdx = 0;
  var layerH = fh;
  var time = 0.0, filament = 0.0;
  var zPending = false;
  var pendingZ = 0.0;

  String fx(double x) => (x - ox).toStringAsFixed(3);
  String fy(double y) => (y - oy).toStringAsFixed(3);
  String emitF(double f) {
    if (f == curF) return '';
    curF = f;
    return ' F${(f * 60).round()}';
  }

  double epm() => ((w - layerH) * layerH + math.pi * layerH * layerH / 4) * S.flow / fil;
  void flushZ() {
    if (zPending) {
      out.writeln('G1 Z${pendingZ.toStringAsFixed(3)} F1200');
      zPending = false;
    }
  }

  void retract() {
    if (!retracted && S.retract > 0) {
      out.writeln('G1 E-${S.retract.toStringAsFixed(2)}${emitF(S.retractSpeed)}');
      retracted = true;
    }
  }

  void travel(double x, double y) {
    final d = _hyp(x - cx, y - cy);
    if (d < 0.01) {
      flushZ();
      return;
    }
    if (d > 1.5) retract();
    out.writeln('G0 X${fx(x)} Y${fy(y)}${emitF(S.travelSpeed)}');
    flushZ();
    time += d / S.travelSpeed;
    cx = x;
    cy = y;
  }

  void extrude(double x, double y, double speed, int type) {
    final d = _hyp(x - cx, y - cy);
    if (d < 1e-4) return;
    flushZ();
    if (retracted) {
      out.writeln('G1 E${S.retract.toStringAsFixed(2)}${emitF(S.retractSpeed)}');
      retracted = false;
    }
    final e = d * epm();
    filament += e;
    out.writeln('G1 X${fx(x)} Y${fy(y)} E${e.toStringAsFixed(4)}${emitF(speed)}');
    time += d / speed;
    pSegs.add(cx);
    pSegs.add(cy);
    pSegs.add(x);
    pSegs.add(y);
    pTypes.add(type);
    cx = x;
    cy = y;
  }

  double spd(double v) => layerIdx == 0 ? math.min(v, S.firstLayerSpeed) : v;

  // старт: прогрев, парковка, линия очистки у переднего края стола
  out.writeln('; generated by Printer Remote slicer');
  out.writeln('M140 S${S.bedTemp.round()}');
  out.writeln('M104 S${math.min(S.nozzleTemp, 150).round()}');
  out.writeln('G90');
  out.writeln('M83');
  out.writeln('G28');
  out.writeln('M190 S${S.bedTemp.round()}');
  out.writeln('M109 S${S.nozzleTemp.round()}');
  out.writeln('G92 E0');
  final px0 = S.bedX / 2 - 55, px1 = S.bedX / 2 + 55;
  out.writeln('G1 Z5 F1200');
  out.writeln('G0 X${fx(px0)} Y${fy(3)} F6000');
  out.writeln('G1 Z0.3 F600');
  out.writeln('G1 E2 F800');
  out.writeln('G1 X${fx(px1)} Y${fy(3)} E7 F1800');
  out.writeln('G1 E-0.8 F1800');
  out.writeln('G1 Z2 F1200');
  cx = px1;
  cy = 3;
  curF = -1;
  retracted = true;

  void printLoop(Float64List loop, double speed, int type) {
    final m = loop.length ~/ 2;
    var bi = 0;
    var bd = double.infinity;
    for (var i = 0; i < m; i++) {
      final d = _hyp(loop[i * 2] - cx, loop[i * 2 + 1] - cy);
      if (d < bd) {
        bd = d;
        bi = i;
      }
    }
    travel(loop[bi * 2], loop[bi * 2 + 1]);
    for (var k = 1; k <= m; k++) {
      final i = (bi + k) % m;
      extrude(loop[i * 2], loop[i * 2 + 1], speed, type);
    }
  }

  void printRuns(List<_Run> runs, double speed, int type) {
    // зигзаг: чётные линии вперёд, нечётные назад
    final groups = <List<_Run>>[];
    var lastLine = -999999;
    for (final r in runs) {
      if (groups.isNotEmpty && r.line == lastLine) {
        groups.last.add(r);
      } else {
        groups.add(<_Run>[r]);
        lastLine = r.line;
      }
    }
    for (var gi = 0; gi < groups.length; gi++) {
      final items = gi % 2 == 1 ? groups[gi].reversed.toList() : groups[gi];
      for (final r in items) {
        if (gi % 2 == 1) {
          travel(r.x1, r.y1);
          extrude(r.x0, r.y0, speed, type);
        } else {
          travel(r.x0, r.y0);
          extrude(r.x1, r.y1, speed, type);
        }
      }
    }
  }

  void collect(List<Float64List> loops, double angle, double spacing, bool solid, List<_Run> runs) {
    _hatch(loops, angle, spacing, (x0, y0, x1, y1, k) {
      final len = _hyp(x1 - x0, y1 - y0);
      final steps = math.max(1, (len / g).ceil());
      var start = -1;
      for (var s = 0; s < steps; s++) {
        final t = (s + 0.5) / steps;
        final x = x0 + (x1 - x0) * t, y = y0 + (y1 - y0) * t;
        final c = ((x - gx0) / g).floor(), r = ((y - gy0) / g).floor();
        var isSolid = true;
        if (c >= 0 && c < nx && r >= 0 && r < ny) {
          final ci = r * nx + c;
          isSolid = !(above[ci] == T && below[ci] == B);
        }
        final ok = isSolid == solid;
        if (ok && start < 0) start = s;
        if (start >= 0 && (!ok || s == steps - 1)) {
          final endS = ok ? steps : s;
          final a = start / steps, b = endS / steps;
          if ((b - a) * len >= 0.8) {
            runs.add(_Run(x0 + (x1 - x0) * a, y0 + (y1 - y0) * a, x0 + (x1 - x0) * b, y0 + (y1 - y0) * b, k));
          }
          start = -1;
        }
      }
    });
  }

  for (var i = 0; i < n; i++) {
    layerIdx = i;
    layerH = i == 0 ? fh : h;
    final zt = tops[i];
    cz = zt;
    layerStart.add(pTypes.n);
    layerZ.add(zt);
    out.writeln(';LAYER:$i');
    if (i == 0) {
      zPending = true;
      pendingZ = zt;
    } else {
      out.writeln('G1 Z${zt.toStringAsFixed(3)} F1200');
    }
    if (i == 2 && S.fan > 0) out.writeln('M106 S${(S.fan * 2.55).round()}');
    final loops = loopsOf[i];
    final mask = maskOf(i);

    // кайма (только первый слой)
    if (i == 0 && S.brim > 0) {
      final nb = (S.brim / w).round();
      for (var j = nb - 1; j >= 0; j--) {
        for (final l in loops) {
          if (_area(l) <= 0) continue;
          final o = _offsetLoop(l, -(w / 2 + j * w));
          if (o != null) printLoop(o, spd(S.printSpeed * 0.6), tBrim);
        }
      }
    }

    // периметры
    final infillLoops = <Float64List>[];
    final chains = <List<Float64List>>[];
    for (final l in loops) {
      final levels = <Float64List>[];
      var cur = l;
      for (var k = 0; k < S.perimeters; k++) {
        final o = _offsetLoop(cur, k == 0 ? w / 2 : w);
        if (o == null) break;
        levels.add(o);
        cur = o;
      }
      Float64List? inf;
      if (S.perimeters == 0) {
        inf = l;
      } else if (levels.length == S.perimeters) {
        inf = _offsetLoop(levels.last, w / 2 - 0.15 * w);
      }
      if (inf != null) infillLoops.add(inf);
      chains.add(levels);
    }
    for (final lv in chains) {
      for (var k = lv.length - 1; k >= 0; k--) {
        printLoop(lv[k], spd(k == 0 ? S.outerSpeed : S.printSpeed), k == 0 ? tOuter : tInner);
      }
    }

    // заполнение
    if (infillLoops.isNotEmpty) {
      final ang = i % 2 == 0 ? 45.0 : 135.0;
      final solidRuns = <_Run>[];
      collect(infillLoops, ang, w, true, solidRuns);
      printRuns(solidRuns, spd(S.printSpeed * 0.8), tSolid);
      final d = S.infill / 100;
      if (d > 0 && d < 0.95) {
        if (S.gridInfill) {
          final a1 = <_Run>[], a2 = <_Run>[];
          collect(infillLoops, 45, 2 * w / d, false, a1);
          collect(infillLoops, 135, 2 * w / d, false, a2);
          printRuns(a1, spd(S.printSpeed), tInfill);
          printRuns(a2, spd(S.printSpeed), tInfill);
        } else {
          final a = <_Run>[];
          collect(infillLoops, ang, w / d, false, a);
          printRuns(a, spd(S.printSpeed), tInfill);
        }
      }
    }

    // поддержки
    final st = supTop;
    if (st != null) {
      final gap = S.supportGap;
      final dil = Uint8List(cells);
      for (var r = 0; r < ny; r++) {
        for (var c = 0; c < nx; c++) {
          var v = 0;
          for (var dr = -1; dr <= 1 && v == 0; dr++) {
            for (var dc = -1; dc <= 1; dc++) {
              final rr = r + dr, cc = c + dc;
              if (rr < 0 || cc < 0 || rr >= ny || cc >= nx) continue;
              if (mask[rr * nx + cc] == 1) {
                v = 1;
                break;
              }
            }
          }
          dil[r * nx + c] = v;
        }
      }
      final sup = Uint8List(cells), iface = Uint8List(cells);
      var any = false;
      for (var c = 0; c < cells; c++) {
        final top = st[c];
        if (top > 0 && zt <= top - gap + 1e-6 && dil[c] == 0) {
          sup[c] = 1;
          any = true;
          if (zt > top - gap - 2 * h) iface[c] = 1;
        }
      }
      if (any) {
        final k = i == 0 ? 2 : math.max(1, (S.supportSpacing / g).round());
        final alongX = i % 2 == 0;
        final runs = <_Run>[];
        final lines = alongX ? ny : nx, len = alongX ? nx : ny;
        for (var ln = 0; ln < lines; ln++) {
          final sparseLine = ln % k == 0;
          var start = -1;
          for (var q = 0; q <= len; q++) {
            var ok = false;
            if (q < len) {
              final ci = alongX ? ln * nx + q : q * nx + ln;
              ok = sup[ci] == 1 && (sparseLine || iface[ci] == 1);
            }
            if (ok && start < 0) start = q;
            if (!ok && start >= 0) {
              if (q - start >= 2) {
                final a = (start + 0.5) * g, b = (q - 0.5) * g;
                if (alongX) {
                  runs.add(_Run(gx0 + a, gy0 + (ln + 0.5) * g, gx0 + b, gy0 + (ln + 0.5) * g, ln));
                } else {
                  runs.add(_Run(gx0 + (ln + 0.5) * g, gy0 + a, gx0 + (ln + 0.5) * g, gy0 + b, ln));
                }
              }
              start = -1;
            }
          }
        }
        printRuns(runs, spd(S.printSpeed * 0.9), tSupport);
      }
    }

    // сдвигаем окна «сверху/снизу» для определения сплошных слоёв
    final m1 = maskOf(i + 1);
    for (var c = 0; c < cells; c++) {
      above[c] -= m1[c];
    }
    final m2 = maskOf(i + T + 1);
    for (var c = 0; c < cells; c++) {
      above[c] += m2[c];
    }
    final m3 = maskOf(i);
    for (var c = 0; c < cells; c++) {
      below[c] += m3[c];
    }
    final m4 = maskOf(i - B);
    for (var c = 0; c < cells; c++) {
      below[c] -= m4[c];
    }
    masks.remove(i - B);
    if (i % 5 == 0) progress(0.25 + 0.7 * i / n, 'Слой ${i + 1} из $n');
  }

  retract();
  out.writeln('M104 S0');
  out.writeln('M140 S0');
  out.writeln('M107');
  out.writeln('G1 Z${math.min(cz + 10, S.bedZ).toStringAsFixed(2)} F1200');
  layerStart.add(pTypes.n);
  progress(0.98, 'Упаковка G-code');

  return SliceResult(
    gcode: Uint8List.fromList(utf8.encode(out.toString())),
    segs: pSegs.done(),
    types: pTypes.done(),
    layerStart: Int32List.fromList(layerStart),
    layerZ: Float32List.fromList(layerZ),
    layers: n,
    seconds: time * 1.25,
    filamentMm: filament,
    filamentDia: S.filamentDia,
  );
}
