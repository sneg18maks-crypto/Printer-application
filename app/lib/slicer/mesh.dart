import 'dart:math' as math;
import 'dart:typed_data';

import 'buf.dart';

/// Сетка = плоский Float32List, по 9 чисел на треугольник (x,y,z ×3).
class MeshInfo {
  MeshInfo(this.minX, this.minY, this.minZ, this.maxX, this.maxY, this.maxZ);
  final double minX, minY, minZ, maxX, maxY, maxZ;
  double get sx => maxX - minX;
  double get sy => maxY - minY;
  double get sz => maxZ - minZ;
}

MeshInfo meshInfo(Float32List t) {
  var minX = double.infinity, minY = double.infinity, minZ = double.infinity;
  var maxX = -double.infinity, maxY = -double.infinity, maxZ = -double.infinity;
  for (var i = 0; i + 2 < t.length; i += 3) {
    final x = t[i], y = t[i + 1], z = t[i + 2];
    if (x < minX) minX = x;
    if (x > maxX) maxX = x;
    if (y < minY) minY = y;
    if (y > maxY) maxY = y;
    if (z < minZ) minZ = z;
    if (z > maxZ) maxZ = z;
  }
  return MeshInfo(minX, minY, minZ, maxX, maxY, maxZ);
}

// ───────────── STL ─────────────

/// Для compute(): разбирает STL (бинарный или текстовый).
Float32List parseStlBytes(Uint8List b) {
  if (b.length < 15) throw const FormatException('Файл слишком маленький');
  final bd = ByteData.sublistView(b);
  if (b.length >= 84) {
    final n = bd.getUint32(80, Endian.little);
    if (n > 0 && 84 + n * 50 == b.length) return _binary(bd, n);
  }
  final head = String.fromCharCodes(b.sublist(0, 5)).toLowerCase();
  if (head == 'solid') {
    final r = _ascii(b);
    if (r.isNotEmpty) return r;
  }
  if (b.length >= 84) {
    final n = bd.getUint32(80, Endian.little);
    if (n > 0 && 84 + n * 50 <= b.length) return _binary(bd, n);
  }
  throw const FormatException('Не удалось прочитать STL');
}

Float32List _binary(ByteData bd, int n) {
  final out = Float32List(n * 9);
  var o = 84;
  for (var i = 0; i < n; i++) {
    o += 12; // нормаль не используем
    for (var k = 0; k < 9; k++) {
      out[i * 9 + k] = bd.getFloat32(o, Endian.little);
      o += 4;
    }
    o += 2;
  }
  return out;
}

Float32List _ascii(Uint8List b) {
  final s = String.fromCharCodes(b);
  final re = RegExp(r'vertex\s+(\S+)\s+(\S+)\s+(\S+)');
  final buf = F32Buf();
  for (final m in re.allMatches(s)) {
    buf.add(double.tryParse(m.group(1)!) ?? 0);
    buf.add(double.tryParse(m.group(2)!) ?? 0);
    buf.add(double.tryParse(m.group(3)!) ?? 0);
  }
  final cnt = (buf.n ~/ 9) * 9;
  final all = buf.done();
  return cnt == all.length ? all : Float32List.fromList(all.sublist(0, cnt));
}

// ───────────── преобразования ─────────────

/// Центрирует по XY и ставит нижнюю точку на стол (Z = 0).
Float32List placeOnBed(Float32List t, double bedX, double bedY) {
  final m = meshInfo(t);
  final dx = bedX / 2 - (m.minX + m.maxX) / 2;
  final dy = bedY / 2 - (m.minY + m.maxY) / 2;
  final dz = -m.minZ;
  final o = Float32List(t.length);
  for (var i = 0; i + 2 < t.length; i += 3) {
    o[i] = t[i] + dx;
    o[i + 1] = t[i + 1] + dy;
    o[i + 2] = t[i + 2] + dz;
  }
  return o;
}

Float32List scaleMesh(Float32List t, double f) {
  final o = Float32List(t.length);
  for (var i = 0; i < t.length; i++) {
    o[i] = t[i] * f;
  }
  return o;
}

/// Поворот вокруг оси (0=X, 1=Y, 2=Z) на угол в градусах.
Float32List rotateMesh(Float32List t, int axis, double deg) {
  final a = deg * math.pi / 180;
  final c = math.cos(a), s = math.sin(a);
  final o = Float32List(t.length);
  for (var i = 0; i + 2 < t.length; i += 3) {
    final x = t[i], y = t[i + 1], z = t[i + 2];
    if (axis == 0) {
      o[i] = x;
      o[i + 1] = y * c - z * s;
      o[i + 2] = y * s + z * c;
    } else if (axis == 1) {
      o[i] = x * c + z * s;
      o[i + 1] = y;
      o[i + 2] = -x * s + z * c;
    } else {
      o[i] = x * c - y * s;
      o[i + 1] = x * s + y * c;
      o[i + 2] = z;
    }
  }
  return o;
}

/// Кладёт модель на самую большую плоскую грань.
Float32List layFlat(Float32List t) {
  final n = t.length ~/ 9;
  final area = <int, double>{};
  final nxs = <int, double>{}, nys = <int, double>{}, nzs = <int, double>{};
  for (var i = 0; i < n; i++) {
    final o = i * 9;
    final ux = t[o + 3] - t[o], uy = t[o + 4] - t[o + 1], uz = t[o + 5] - t[o + 2];
    final vx = t[o + 6] - t[o], vy = t[o + 7] - t[o + 1], vz = t[o + 8] - t[o + 2];
    final cx = uy * vz - uz * vy, cy = uz * vx - ux * vz, cz = ux * vy - uy * vx;
    final len = math.sqrt(cx * cx + cy * cy + cz * cz);
    if (len < 1e-12) continue;
    final nx = cx / len, ny = cy / len, nz = cz / len;
    final key = ((nx * 40).round() + 100) * 40000 + ((ny * 40).round() + 100) * 200 + ((nz * 40).round() + 100);
    final a = len / 2;
    area[key] = (area[key] ?? 0) + a;
    nxs[key] = (nxs[key] ?? 0) + nx * a;
    nys[key] = (nys[key] ?? 0) + ny * a;
    nzs[key] = (nzs[key] ?? 0) + nz * a;
  }
  if (area.isEmpty) return t;
  var bestKey = area.keys.first;
  var bestA = -1.0;
  area.forEach((k, v) {
    if (v > bestA) {
      bestA = v;
      bestKey = k;
    }
  });
  var nx = nxs[bestKey]!, ny = nys[bestKey]!, nz = nzs[bestKey]!;
  final l = math.sqrt(nx * nx + ny * ny + nz * nz);
  if (l < 1e-12) return t;
  nx /= l;
  ny /= l;
  nz /= l;
  // повернуть так, чтобы (nx,ny,nz) смотрела вниз (0,0,-1)
  final dot = -nz;
  if (dot > 0.999999) return t;
  var kx = ny * -1 - nz * 0; // n × (0,0,-1)
  var ky = nz * 0 - nx * -1;
  var kz = 0.0;
  var kl = math.sqrt(kx * kx + ky * ky + kz * kz);
  if (kl < 1e-9) {
    kx = 1;
    ky = 0;
    kl = 1;
  }
  kx /= kl;
  ky /= kl;
  final ang = math.acos(dot.clamp(-1.0, 1.0));
  final c = math.cos(ang), s = math.sin(ang);
  final o = Float32List(t.length);
  for (var i = 0; i + 2 < t.length; i += 3) {
    final x = t[i], y = t[i + 1], z = t[i + 2];
    final cx = ky * z - kz * y;
    final cy = kz * x - kx * z;
    final cz = kx * y - ky * x;
    final kd = kx * x + ky * y + kz * z;
    o[i] = x * c + cx * s + kx * kd * (1 - c);
    o[i + 1] = y * c + cy * s + ky * kd * (1 - c);
    o[i + 2] = z * c + cz * s + kz * kd * (1 - c);
  }
  return o;
}

// ───────────── упрощение для отображения ─────────────

/// Для compute(): уменьшает число треугольников кластеризацией вершин (только для экрана).
Float32List decimateForView(Float32List t) {
  const maxTris = 22000;
  final n = t.length ~/ 9;
  if (n <= maxTris) return t;
  final m = meshInfo(t);
  final ext = math.max(m.sx, math.max(m.sy, m.sz));
  if (ext <= 0) return t;
  var res = 64.0;
  Float32List result = t;
  for (var iter = 0; iter < 7; iter++) {
    result = _cluster(t, m, ext / res);
    if (result.length ~/ 9 <= maxTris) break;
    res *= 0.75;
  }
  return result;
}

Float32List _cluster(Float32List t, MeshInfo m, double cell) {
  final idx = <int, int>{};
  final sx = <double>[], sy = <double>[], sz = <double>[];
  final cnt = <int>[];
  final nv = t.length ~/ 3;
  final ids = Int32List(nv);
  for (var i = 0; i < nv; i++) {
    final x = t[i * 3], y = t[i * 3 + 1], z = t[i * 3 + 2];
    final ix = ((x - m.minX) / cell).floor();
    final iy = ((y - m.minY) / cell).floor();
    final iz = ((z - m.minZ) / cell).floor();
    final key = (ix * 4096 + iy) * 4096 + iz;
    var id = idx[key];
    if (id == null) {
      id = sx.length;
      idx[key] = id;
      sx.add(0);
      sy.add(0);
      sz.add(0);
      cnt.add(0);
    }
    sx[id] += x;
    sy[id] += y;
    sz[id] += z;
    cnt[id]++;
    ids[i] = id;
  }
  final out = F32Buf();
  for (var tri = 0; tri < nv ~/ 3; tri++) {
    final a = ids[tri * 3], b = ids[tri * 3 + 1], c = ids[tri * 3 + 2];
    if (a == b || b == c || a == c) continue;
    for (final id in [a, b, c]) {
      out.add(sx[id] / cnt[id]);
      out.add(sy[id] / cnt[id]);
      out.add(sz[id] / cnt[id]);
    }
  }
  return out.done();
}
