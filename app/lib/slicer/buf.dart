import 'dart:typed_data';

/// Растущие буферы без «упаковки» чисел в объекты — экономят память на больших моделях.
class F64Buf {
  Float64List a = Float64List(256);
  int n = 0;
  void add(double v) {
    if (n == a.length) {
      final b = Float64List(n * 2);
      b.setRange(0, n, a);
      a = b;
    }
    a[n++] = v;
  }

  Float64List done() => Float64List.fromList(Float64List.sublistView(a, 0, n));
}

class F32Buf {
  Float32List a = Float32List(1024);
  int n = 0;
  void add(double v) {
    if (n == a.length) {
      final b = Float32List(n * 2);
      b.setRange(0, n, a);
      a = b;
    }
    a[n++] = v;
  }

  Float32List done() => Float32List.fromList(Float32List.sublistView(a, 0, n));
}

class U8Buf {
  Uint8List a = Uint8List(1024);
  int n = 0;
  void add(int v) {
    if (n == a.length) {
      final b = Uint8List(n * 2);
      b.setRange(0, n, a);
      a = b;
    }
    a[n++] = v;
  }

  Uint8List done() => Uint8List.fromList(Uint8List.sublistView(a, 0, n));
}
