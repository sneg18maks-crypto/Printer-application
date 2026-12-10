import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

num? numOf(dynamic v) {
  if (v is num) return v;
  if (v is String) return num.tryParse(v);
  return null;
}

String degText(dynamic now, dynamic target) {
  final a = numOf(now), b = numOf(target);
  return '${a == null ? '—' : a.round()}° / ${b == null ? '—' : b.round()}°';
}

double pctOf(dynamic v) {
  final x = numOf(v) ?? 0;
  final p = x <= 1 ? x * 100 : x;
  return p.clamp(0, 100).toDouble();
}

const stateNames = {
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

  /// Отправляет готовый файл (например, G-code из слайсера) на принтер через сервер.
  /// Возвращает текст ошибки или null, если всё хорошо.
  Future<String?> uploadBytes(Uint8List bytes, String name, {required bool printNow, required bool leveling}) async {
    try {
      final req = http.MultipartRequest('POST', Uri.parse(url('/api/upload')))
        ..headers.addAll(authHeaders)
        ..fields['printNow'] = '$printNow'
        ..fields['leveling'] = '$leveling'
        ..fields['name'] = name
        ..files.add(http.MultipartFile.fromBytes('file', bytes, filename: name));
      final resp = await req.send();
      final body = await resp.stream.bytesToString();
      if (resp.statusCode >= 400) {
        try {
          return (jsonDecode(body) as Map)['error'].toString();
        } catch (_) {
          return body;
        }
      }
      return null;
    } catch (e) {
      return '$e';
    }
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
