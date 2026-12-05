// ============================================================================
// core.dart —— 基础设施层：路径、日志、配置模型、网络路由、指纹、连接池、并发闸门
// 依赖：仅 Flutter / dart:io / crypto / http
// ============================================================================

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path/path.dart' as p;

// ────────────────────────────── 便携路径 ──────────────────────────────

class AppPaths {
  static Directory root = Directory.current;
  static bool portable = true;

  static Directory get logs => Directory(p.join(root.path, 'logs'));
  static Directory get cache => Directory(p.join(root.path, 'cache'));
  static Directory get cacheBooks => Directory(p.join(cache.path, 'books'));
  static Directory get configDir => Directory(p.join(root.path, 'config'));
  static Directory get temp => Directory(p.join(root.path, 'temp'));

  static File get configFile => File(p.join(configDir.path, 'config.json'));
  static File get cacheIndex => File(p.join(cache.path, 'index.json'));

  /// 每个进程独占临时子目录：双开时不会互删对方正在播的音频
  static Directory get runTemp =>
      Directory(p.join(temp.path, 'run_${pid}'));


  /// 绿色版策略：所有数据放在 exe 同级 tts_data 目录；若不可写则退回 LOCALAPPDATA。
  static Future<void> init() async {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final preferred = Directory(p.join(exeDir, 'tts_data'));
    if (await _writable(preferred)) {
      root = preferred;
      portable = true;
    } else {
      final local = Platform.environment['LOCALAPPDATA'] ?? Platform.environment['HOME'] ?? exeDir;
      root = Directory(p.join(local, 'TtsReader'));
      portable = false;
    }
    for (final d in [logs, cache, cacheBooks, configDir, temp]) {
      if (!d.existsSync()) d.createSync(recursive: true);
    }
    try {
      if (!runTemp.existsSync()) runTemp.createSync(recursive: true);
    } catch (_) {}
    _sweepTemp();
    _clearLegacyBookCache();
  }

  /// 清理上次异常退出遗留的音频 / 导出临时文件。
  /// 只动「别的进程且超过 6 小时」的子目录，当前进程目录不扫；
  /// 旧版本留下的无扩展名管道文件直接删。
  static void _sweepTemp() {
    try {
      for (final e in temp.listSync()) {
        if (e is File) {
          final name = p.basename(e.path);
          if (name.startsWith('pipe_') ||
              name.startsWith('buf_') ||
              name.startsWith('single_play_buffer') ||
              name.endsWith('.mp3')) {
            try {
              e.deleteSync();
            } catch (_) {}
          }
          continue;
        }
        if (e is! Directory) continue;
        final name = p.basename(e.path);
        if (!name.startsWith('run_') && !name.startsWith('export_')) continue;
        if (e.path == runTemp.path) continue;
        try {
          final age = DateTime.now().difference(e.statSync().modified);
          if (age.inHours >= 6) e.deleteSync(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 旧版把整本书复制进 cache/books，占双份空间；启动时清掉，之后只用内存缓存
  static void _clearLegacyBookCache() {
    try {
      if (!cacheBooks.existsSync()) return;
      for (final f in cacheBooks.listSync().whereType<File>()) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
      final idx = cacheIndex;
      if (idx.existsSync()) idx.deleteSync();
    } catch (_) {}
  }

  static Future<bool> _writable(Directory dir) async {
    try {
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final probe = File(p.join(dir.path, '.write_probe'));
      probe.writeAsStringSync('ok');
      probe.deleteSync();
      return true;
    } catch (_) {
      return false;
    }
  }
}

// ────────────────────────────── 三级日志 ──────────────────────────────

enum LogLevel { error, info, all }

class LogLine {
  final DateTime time;
  final String level;
  final String message;
  LogLine(this.time, this.level, this.message);

  String get text {
    final t = '${_two(time.month)}-${_two(time.day)} ${_two(time.hour)}:${_two(time.minute)}:${_two(time.second)}.${time.millisecond.toString().padLeft(3, '0')}';
    return '[$t][$level] $message';
  }

  static String _two(int v) => v < 10 ? '0$v' : '$v';
}

class AppLogger {
  static LogLevel level = LogLevel.all;

  /// 界面用 ValueListenableBuilder 刷新；内部做了节流，避免每写一行就重建 UI
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static final ListQueue<LogLine> _ring = ListQueue<LogLine>();
  static final List<String> _pending = <String>[];
  static IOSink? _sink;
  static File? _file;
  static bool _ready = false;

  /// 子 isolate 里无法写主日志：调用方临时挂一个采集器，把日志带回主线程
  static void Function(String line)? capture;

  static const int _maxRing = 1200;
  static const int _rotateBytes = 4 * 1024 * 1024;
  static const int _flushEveryLines = 12;

  static int _linesSinceRotate = 0;
  static int _linesSinceFlush = 0;
  static Timer? _flushTimer;
  static bool _revPending = false;
  static bool _rotating = false;

  static Future<void> init() async {
    try {
      final f = File(p.join(AppPaths.logs.path, 'app_${_day(DateTime.now())}.log'));
      _file = f;
      _sink = f.openWrite(mode: FileMode.append);
      _ready = true;
      if (_pending.isNotEmpty) {
        _sink!.write('${_pending.join('\n')}\n');
        _pending.clear();
      }
      unawaited(_sink!.flush());
      _pruneOldLogs();
      _startFlushTimer();
    } catch (_) {
      _ready = false;
    }
  }

  /// 只保留最近 7 天日志，避免常年累月无限增长
  static void _pruneOldLogs() {
    try {
      final now = DateTime.now();
      for (final f in AppPaths.logs.listSync().whereType<File>()) {
        final name = p.basename(f.path);
        final m = RegExp(r'app_(\d{8})\.log').firstMatch(name);
        if (m == null) continue;
        final ds = m.group(1)!;
        final d = DateTime.tryParse('${ds.substring(0, 4)}-${ds.substring(4, 6)}-${ds.substring(6, 8)}');
        if (d == null) continue;
        if (now.difference(d).inDays > 7) {
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  static void _startFlushTimer() {
    _flushTimer?.cancel();
    _flushTimer = Timer.periodic(const Duration(seconds: 2), (_) => _flush());
  }

  static String _day(DateTime d) =>
      '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';

  /// 写入是缓冲的：行数攒够或定时器到点才 flush 一次，避免每行一次系统调用
  static void _flush() {
    _linesSinceFlush = 0;
    final s = _sink;
    if (s == null) return;
    try {
      unawaited(s.flush());
    } catch (_) {}
  }

  /// 退出前调用：确保最后一批日志落盘
  static Future<void> flushNow() async {
    try {
      await _sink?.flush();
    } catch (_) {}
    // 注意：不能被外部每 10s 的兜底调用把内部节流定时器永久取消
    if (_ready) _startFlushTimer();
  }

  static Future<void> shutdown() async {
    try {
      _flushTimer?.cancel();
      await _sink?.flush();
      await _sink?.close();
    } catch (_) {}
    _sink = null;
    _ready = false;
  }

  static void _signalRevision() {
    if (_revPending) return;
    _revPending = true;
    Timer(const Duration(milliseconds: 260), () {
      _revPending = false;
      revision.value = revision.value + 1;
    });
  }

  static void _rotateIfNeeded() {
    final f = _file;
    if (f == null || _rotating) return;
    try {
      if (!f.existsSync() || f.lengthSync() <= _rotateBytes) return;
      _rotating = true;
      unawaited(_rotate(f));
    } catch (_) {
      _rotating = false;
    }
  }

  static Future<void> _rotate(File f) async {
    try {
      await _sink?.flush();
      await _sink?.close();
      final bak = File('${f.path}.1');
      if (bak.existsSync()) {
        try {
          bak.deleteSync();
        } catch (_) {}
      }
      f.renameSync(bak.path);
      _sink = File(f.path).openWrite(mode: FileMode.append);
    } catch (_) {
      _sink = File(f.path).openWrite(mode: FileMode.append);
    } finally {
      _rotating = false;
    }
  }

  static void _emit(String lv, String message, [String? detail]) {
    final msg = detail == null || detail.isEmpty ? message : '$message | $detail';
    final cap = capture;
    if (cap != null) {
      cap('[$lv] $msg');
      return;
    }
    final line = LogLine(DateTime.now(), lv, msg);
    _ring.addLast(line);
    if (_ring.length > _maxRing) _ring.removeFirst();
    _signalRevision();

    final lvIndex = (lv == 'E' ? 0 : (lv == 'I' ? 1 : 2));
    final filterIndex = (level == LogLevel.error ? 0 : (level == LogLevel.info ? 1 : 2));
    if (lvIndex > filterIndex) return;

    if (_ready && _sink != null) {
      try {
        _sink!.write('${line.text}\n');
        _linesSinceFlush++;
        if (_linesSinceFlush >= _flushEveryLines) _flush();
        _linesSinceRotate++;
        if (_linesSinceRotate >= 200) {
          _linesSinceRotate = 0;
          _rotateIfNeeded();
        }
      } catch (_) {}
    } else {
      _pending.add(line.text);
      if (_pending.length > 500) _pending.removeAt(0);
    }
  }

  static void error(String message, [Object? err, StackTrace? st]) {
    var detail = '';
    if (err != null) detail = '$err';
    if (st != null) detail = '$detail\n$st';
    _emit('E', message, detail);
  }

  static void info(String message, [String? detail]) => _emit('I', message, detail);

  static void debug(String message, [String? detail]) => _emit('D', message, detail);

  static List<LogLine> tail(int count) {
    if (count >= _ring.length) return List<LogLine>.from(_ring);
    return _ring.skip(_ring.length - count).toList();
  }

  static List<LogLine> get all => List<LogLine>.from(_ring);

  static void setLevel(LogLevel value) => level = value;

  static String levelName(LogLevel value) => value.name;

  static LogLevel levelFromName(String name) {
    switch (name) {
      case 'error':
        return LogLevel.error;
      case 'info':
        return LogLevel.info;
      default:
        return LogLevel.all;
    }
  }

  static void clear() {
    _ring.clear();
    revision.value = revision.value + 1;
  }

  static void refresh() => revision.value = revision.value + 1;

  /// 清空内存与当天日志文件，并保留“已清空”提示
  static Future<void> clearAll() async {
    _ring.clear();
    revision.value = revision.value + 1;
    try {
      await _sink?.flush();
      final f = _file;
      if (f != null && f.existsSync()) {
        await _sink?.close();
        await f.writeAsString('', flush: true);
        _sink = f.openWrite(mode: FileMode.append);
      }
    } catch (_) {}
    info('日志已清空');
  }

  static Future<String> dumpFile() async {
    try {
      final dir = AppPaths.logs;
      final buf = StringBuffer();
      for (final f in dir.listSync().whereType<File>()) {
        buf.writeln('===== ${p.basename(f.path)} =====');
        try {
          buf.writeln(f.readAsStringSync());
        } catch (_) {}
      }
      return buf.toString();
    } catch (e) {
      return '读取日志失败: $e';
    }
  }
}

// ────────────────────────────── 通用工具 ──────────────────────────────

String md5Hex(String input) => md5.convert(utf8.encode(input)).toString();

String formatFileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) return '${(bytes / 1024 / 1024).toStringAsFixed(2)} MB';
  return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

/// 导出文件名用：20261205-1430
String fileStamp(DateTime t) {
  String two(int v) => v < 10 ? '0$v' : '$v';
  return '${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}';
}

/// 去掉 Windows 文件名非法字符
String sanitizeFileName(String name) {
  var s = name.replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]'), '_');
  s = s.replaceAll(RegExp(r'_{2,}'), '_').trim();
  if (s.length > 90) s = s.substring(0, 90).trim();
  return s.isEmpty ? 'tts_export' : s;
}

int asInt(dynamic v, [int def = 0]) {
  if (v is int) return v;
  if (v is double) return v.toInt();
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? def;
  if (v is bool) return v ? 1 : 0;
  return def;
}

double asDouble(dynamic v, [double def = 0]) {
  if (v is double) return v;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim()) ?? def;
  return def;
}

bool asBool(dynamic v, [bool def = false]) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no') return false;
  }
  return def;
}

String asString(dynamic v, [String def = '']) {
  if (v == null) return def;
  if (v is String) return v;
  return v.toString();
}

List<dynamic> asList(dynamic v) {
  if (v is List) return v;
  if (v is Map) return <dynamic>[v];
  return <dynamic>[];
}

Map<String, dynamic> asMap(dynamic v) {
  if (v is Map) return Map<String, dynamic>.from(v.map((k, val) => MapEntry('$k', val)));
  return <String, dynamic>{};
}

int parseHexInt(String s, [int def = 0xFF000000]) {
  var t = s.trim();
  if (t.startsWith('#')) t = t.substring(1);
  if (t.length == 6) t = 'FF$t';
  final v = int.tryParse(t, radix: 16);
  return v ?? def;
}

String hexOf(int argb) {
  final s = (argb & 0xFFFFFFFF).toRadixString(16).padLeft(8, '0');
  return '#${s.substring(2).toUpperCase()}';
}

double luminanceOf(int argb) => Color(argb).computeLuminance();

/// 亮度自适应：背景偏暗则用浅色文字
int contrastTextOn(int bgArgb, {int dark = 0xFF1B1B1B, int light = 0xFFF2F2F2}) =>
    luminanceOf(bgArgb) < 0.45 ? light : dark;

int blendColor(int fg, int bg, double alpha) {
  final a = alpha.clamp(0.0, 1.0);
  final r = Color(fg).red * a + Color(bg).red * (1 - a);
  final g = Color(fg).green * a + Color(bg).green * (1 - a);
  final b = Color(fg).blue * a + Color(bg).blue * (1 - a);
  return 0xFF000000 | (r.round() << 16) | (g.round() << 8) | b.round();
}

// ────────────────────────────── 并发闸门 ──────────────────────────────

/// 限制同时进行的合成请求数（正文 1 句 + 预读共用同一个闸门）
class Semaphore {
  Semaphore(this.max);

  final int max;
  int _running = 0;
  final List<Completer<void>> _waiters = <Completer<void>>[];

  int get running => _running;
  int get waiting => _waiters.length;

  Future<void> acquire() async {
    if (_running < max) {
      _running++;
      return;
    }
    final c = Completer<void>();
    _waiters.add(c);
    await c.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete();
      return;
    }
    if (_running > 0) _running--;
  }
}

// ────────────────────────────── 网络路由 ──────────────────────────────

enum RouteMode { direct, system, custom }

class NetworkRoute {
  RouteMode mode;
  String host;
  int port;

  NetworkRoute({this.mode = RouteMode.system, this.host = '127.0.0.1', this.port = 7890});

  factory NetworkRoute.direct() => NetworkRoute(mode: RouteMode.direct);
  factory NetworkRoute.system() => NetworkRoute(mode: RouteMode.system);
  factory NetworkRoute.custom(String host, int port) =>
      NetworkRoute(mode: RouteMode.custom, host: host, port: port);

  factory NetworkRoute.fromJson(dynamic raw) {
    if (raw is String) {
      // 旧版字段：'none' / 'system' / 'host:port'
      final s = raw.trim();
      if (s.isEmpty || s == 'none' || s == 'direct' || s == 'directConnect') {
        return NetworkRoute(mode: RouteMode.direct);
      }
      if (s == 'system' || s == 'auto') return NetworkRoute(mode: RouteMode.system);
      final colon = s.lastIndexOf(':');
      if (colon > 0) {
        final h = s.substring(0, colon);
        final pt = int.tryParse(s.substring(colon + 1)) ?? 7890;
        return NetworkRoute(mode: RouteMode.custom, host: h, port: pt);
      }
      return NetworkRoute(mode: RouteMode.system);
    }
    final m = asMap(raw);
    final modeStr = asString(m['mode'], 'system');
    final mode = modeStr == 'direct'
        ? RouteMode.direct
        : (modeStr == 'custom' ? RouteMode.custom : RouteMode.system);
    return NetworkRoute(
      mode: mode,
      host: asString(m['host'], '127.0.0.1'),
      port: asInt(m['port'], 7890),
    );
  }

  Map<String, dynamic> toJson() => {'mode': mode.name, 'host': host, 'port': port};

  String get label {
    switch (mode) {
      case RouteMode.direct:
        return '直连';
      case RouteMode.system:
        return '系统代理';
      case RouteMode.custom:
        return '自定义 $host:$port';
    }
  }

  /// 连接池按此键缓存 client，路由变了自然换新连接
  String get key => '${mode.name}|$host|$port';
}

class ProxyResolver {
  static String? _cached;
  static DateTime _cachedAt = DateTime.fromMillisecondsSinceEpoch(0);

  static Future<String?> detectSystemProxy({bool force = false}) async {
    final now = DateTime.now();
    if (!force && now.difference(_cachedAt).inSeconds < 25) return _cached;
    _cachedAt = now;
    String? value;
    if (Platform.isWindows) {
      value = await _fromRegistry();
    }
    if (value == null || value.isEmpty) {
      final env = Platform.environment;
      value = env['HTTPS_PROXY'] ??
          env['https_proxy'] ??
          env['HTTP_PROXY'] ??
          env['http_proxy'] ??
          env['ALL_PROXY'] ??
          env['all_proxy'];
      if (value != null && !value.startsWith('http')) {
        value = '';
      }
    }
    _cached = _normalize(value);
    return _cached;
  }

  static Future<String?> _fromRegistry() async {
    try {
      final r = await Process.run(
        'reg',
        ['query', r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings'],
        stdoutEncoding: systemEncoding,
        stderrEncoding: systemEncoding,
      );
      if (r.exitCode != 0) return null;
      final out = r.stdout.toString();
      var enable = false;
      String? server;
      for (final line in out.split(RegExp(r'\r?\n'))) {
        if (line.contains('ProxyEnable')) {
          final parts = line.trim().split(RegExp(r'\s{2,}'));
          enable = parts.isNotEmpty && parts.last.trim().startsWith('0x1');
        }
        if (line.contains('ProxyServer')) {
          final parts = line.trim().split(RegExp(r'\s{2,}'));
          if (parts.length >= 2) server = parts.last.trim();
        }
      }
      if (!enable || server == null || server.isEmpty) return null;
      return _normalize(server);
    } catch (e) {
      AppLogger.debug('读取系统代理失败', '$e');
      return null;
    }
  }

  /// 只接受 http 代理（dart:io 的 findProxy 不支持 socks）
  static String? _normalize(String? raw) {
    if (raw == null) return null;
    var v = raw.trim();
    if (v.isEmpty) return null;
    // "http=127.0.0.1:8080;https=127.0.0.1:8080" 取第一条 http/https
    if (v.contains('=')) {
      final parts = v.split(';').where((e) => e.contains('=')).toList();
      String? picked;
      for (final e in parts) {
        final k = e.split('=').first.trim().toLowerCase();
        if (k == 'http' || k == 'https') {
          picked = e.split('=').last.trim();
          break;
        }
      }
      if (picked == null) return null; // 只有 socks=，不支持
      v = picked;
    }
    v = v.replaceFirst(RegExp(r'^[a-zA-Z]+://'), '');
    v = v.split('/').first;
    if (!v.contains(':')) return null;
    return v;
  }
}

class HttpClientFactory {
  static final Map<String, http.Client> _cache = <String, http.Client>{};

  /// 同一个路由复用同一个 client（长连接），不再每合成一句握手一次
  static Future<http.Client> create(
    NetworkRoute route, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    String? proxy;
    switch (route.mode) {
      case RouteMode.direct:
        proxy = null;
        break;
      case RouteMode.system:
        proxy = await ProxyResolver.detectSystemProxy();
        break;
      case RouteMode.custom:
        proxy = '${route.host.trim()}:${route.port}';
        break;
    }

    // 系统代理是动态的：把解析结果写进 key，Clash 开关后自然换新连接池，
    // 不需要用户手动重存引擎
    final proxyKey = (proxy != null && proxy.contains(':')) ? proxy : '-';
    final key = '${route.key}|${timeout.inSeconds}|$proxyKey';
    final cached = _cache[key];
    if (cached != null) return cached;

    final io = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = const Duration(seconds: 60)
      ..userAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) TtsReader/1.0';

    if (proxyKey != '-') {
      final v = proxyKey;
      // 本地中转引擎 / 局域网服务必须直连，否则会被送去远程代理再绕回来
      io.findProxy = (uri) {
        if (_isLoopbackOrPrivate(uri.host)) return 'DIRECT';
        return 'PROXY $v';
      };
    } else {
      io.findProxy = (uri) => 'DIRECT';
    }
    final client = IOClient(io);
    _cache[key] = client;
    return client;
  }

  /// 本机 / 内网地址不走代理
  static bool _isLoopbackOrPrivate(String host) {
    final h = host.toLowerCase();
    if (h == 'localhost' || h == '::1' || h == '[::1]') return true;
    final ip = InternetAddress.tryParse(h);
    if (ip == null) return false;
    if (ip.isLoopback) return true;
    if (ip.type == InternetAddressType.IPv4) {
      final raw = h.split('.').map(int.tryParse).whereType<int>().toList();
      if (raw.length != 4) return false;
      final a = raw[0], b = raw[1];
      if (a == 10) return true;
      if (a == 172 && b >= 16 && b <= 31) return true;
      if (a == 192 && b == 168) return true;
      if (a == 169 && b == 254) return true;
    }
    return false;
  }

  /// 路由或代理配置变化后调用，丢弃旧连接
  static void invalidate([NetworkRoute? route]) {
    if (route == null) {
      for (final c in _cache.values) {
        try {
          c.close();
        } catch (_) {}
      }
      _cache.clear();
      ProxyResolver._cached = null;
      ProxyResolver._cachedAt = DateTime.fromMillisecondsSinceEpoch(0);
      return;
    }
    final prefix = '${route.key}|';
    final keys = _cache.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in keys) {
      try {
        _cache.remove(k)?.close();
      } catch (_) {}
    }
  }
}

// ────────────────────────────── 书籍标识 / 指纹 ──────────────────────────────

class BookId {
  /// 书的主键固定用路径，改内容不会变身份（指纹只用于判断是否需要重新解析）
  static String ofPath(String path) => md5Hex('path|${path.toLowerCase()}');
  static String ofText(String text) => md5Hex('text|${text.length}|${md5.convert(utf8.encode(text))}');
}

class BookFingerprint {
  /// 文件大小 + 头尾各 4KB 的 MD5，避免整本读取；用于判断缓存是否过期
  static String ofFile(String path, int size) {
    try {
      final raf = File(path).openSync(mode: FileMode.read);
      try {
        final headLen = math.min(4096, size);
        final head = raf.readSync(headLen);
        final tailOffset = math.max(0, size - 4096);
        raf.setPositionSync(tailOffset);
        final tail = raf.readSync(math.min(4096, size));
        final mtime = File(path).lastModifiedSync().millisecondsSinceEpoch;
        return md5Hex('file|$size|$mtime|${md5.convert(head)}|${md5.convert(tail)}');
      } finally {
        raf.closeSync();
      }
    } catch (e) {
      AppLogger.error('生成文件指纹失败', e);
      return md5Hex('file|$path|$size');
    }
  }

  static String ofText(String text) => md5Hex('text|${text.length}|${md5.convert(utf8.encode(text))}');
}

// ────────────────────────────── 引擎配置模型 ──────────────────────────────

enum EngineKind { microsoft, fish, custom }

/// Fish Audio 官方示例发音人（直接可用，不必再挑模型）
const String defaultFishVoiceId = 'a688f2129bea41d1ae6042462892ecf8';

/// 旧版误把模型版本当成发音人存进 voice 字段，需要迁移
const String legacyFishModelVoice = 's3-pro-free';
const String defaultFishModel = 's2.1-pro-free';

/// 用户自建发音人（可改名、删除）
class VoiceEntry {
  String id;
  String name;
  String engineId;
  String voiceId;
  String note;

  VoiceEntry({
    required this.id,
    required this.name,
    required this.engineId,
    required this.voiceId,
    this.note = '',
  });

  factory VoiceEntry.fromJson(dynamic raw) {
    final m = asMap(raw);
    return VoiceEntry(
      id: asString(m['id'], DateTime.now().microsecondsSinceEpoch.toString()),
      name: asString(m['name'], '未命名发音人'),
      engineId: asString(m['engineId']),
      voiceId: asString(m['voiceId']),
      note: asString(m['note']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'engineId': engineId,
        'voiceId': voiceId,
        'note': note,
      };

  VoiceEntry clone() => VoiceEntry.fromJson(jsonDecode(jsonEncode(toJson())));
}

enum BodyMode { json, text, none }

enum ResponseMode { bytes, base64Json, urlJson }

class HeaderPair {
  String name;
  String value;
  HeaderPair({this.name = '', this.value = ''});

  factory HeaderPair.fromJson(dynamic raw) {
    final m = asMap(raw);
    return HeaderPair(name: asString(m['name']), value: asString(m['value']));
  }

  Map<String, dynamic> toJson() => {'name': name, 'value': value};
}

class CustomRequest {
  String method;
  String url;
  List<HeaderPair> headers;
  BodyMode bodyMode;
  String body;
  ResponseMode responseMode;
  String fieldPath;
  int timeoutSec;

  CustomRequest({
    this.method = 'POST',
    this.url = '',
    List<HeaderPair>? headers,
    this.bodyMode = BodyMode.json,
    this.body = '',
    this.responseMode = ResponseMode.bytes,
    this.fieldPath = 'data',
    this.timeoutSec = 60,
  }) : headers = headers ?? <HeaderPair>[];

  factory CustomRequest.fromJson(dynamic raw) {
    final m = asMap(raw);
    final modeStr = asString(m['bodyMode'], 'json');
    final respStr = asString(m['responseMode'], 'bytes');
    return CustomRequest(
      method: asString(m['method'], 'POST').toUpperCase(),
      url: asString(m['url']),
      headers: asList(m['headers']).map((e) => HeaderPair.fromJson(e)).toList(),
      bodyMode: modeStr == 'text'
          ? BodyMode.text
          : (modeStr == 'none' ? BodyMode.none : BodyMode.json),
      body: asString(m['body']),
      responseMode: respStr == 'base64Json'
          ? ResponseMode.base64Json
          : (respStr == 'urlJson' ? ResponseMode.urlJson : ResponseMode.bytes),
      fieldPath: asString(m['fieldPath'], 'data'),
      timeoutSec: asInt(m['timeoutSec'], 60).clamp(5, 300).toInt(),
    );
  }

  Map<String, dynamic> toJson() => {
        'method': method,
        'url': url,
        'headers': headers.map((e) => e.toJson()).toList(),
        'bodyMode': bodyMode.name,
        'body': body,
        'responseMode': responseMode.name,
        'fieldPath': fieldPath,
        'timeoutSec': timeoutSec,
      };

  CustomRequest clone() => CustomRequest.fromJson(jsonDecode(jsonEncode(toJson())));
}

class EngineConfig {
  String id;
  String name;
  EngineKind kind;
  bool enabled;
  NetworkRoute route;
  String voice;
  int bitrate;

  // Fish Audio
  String fishKey;
  String fishModel;
  String fishFormat;
  String fishLatency;

  // 自定义 REST
  CustomRequest custom;

  EngineConfig({
    required this.id,
    required this.name,
    required this.kind,
    this.enabled = true,
    NetworkRoute? route,
    this.voice = 'zh-CN-XiaoxiaoNeural',
    this.bitrate = 64,
    this.fishKey = '',
    this.fishModel = defaultFishModel,
    this.fishFormat = 'mp3',
    this.fishLatency = 'normal',
    CustomRequest? custom,
  })  : route = route ?? NetworkRoute.system(),
        custom = custom ?? CustomRequest();

  static EngineConfig microsoft() => EngineConfig(
        id: 'ms',
        name: '微软官方引擎',
        kind: EngineKind.microsoft,
        enabled: true,
        voice: 'zh-CN-XiaoxiaoNeural',
        bitrate: 64,
      );

  static EngineConfig fish() => EngineConfig(
        id: 'fish',
        name: 'Fish Audio',
        kind: EngineKind.fish,
        enabled: true,
        voice: defaultFishVoiceId,
        fishModel: defaultFishModel,
      );

  static EngineConfig customEngine() => EngineConfig(
        id: 'custom_1',
        name: '自定义引擎',
        kind: EngineKind.custom,
        enabled: false,
        voice: 'default',
        custom: CustomRequest(),
      );

  factory EngineConfig.fromJson(dynamic raw) {
    final m = asMap(raw);
    final kindStr = asString(m['kind'], 'microsoft');
    final kind = kindStr == 'fish'
        ? EngineKind.fish
        : (kindStr == 'custom' ? EngineKind.custom : EngineKind.microsoft);
    var fishModel = asString(m['fishModel'], defaultFishModel);
    if (fishModel == legacyFishModelVoice || fishModel.trim().isEmpty) fishModel = defaultFishModel;
    var voice = asString(
      m['voice'],
      kind == EngineKind.fish ? defaultFishVoiceId : 'zh-CN-XiaoxiaoNeural',
    );
    // 旧配置：Fish 的 voice 存的是模型版本号，迁移成官方示例发音人
    if (kind == EngineKind.fish && (voice.trim().isEmpty || voice == legacyFishModelVoice)) {
      voice = defaultFishVoiceId;
    }
    return EngineConfig(
      id: asString(m['id'], 'ms'),
      name: asString(m['name'], '引擎'),
      kind: kind,
      enabled: asBool(m['enabled'], true),
      route: NetworkRoute.fromJson(m['route'] ?? m['proxy'] ?? m['proxyMode']),
      voice: voice,
      bitrate: asInt(m['bitrate'], 64),
      fishKey: asString(m['fishKey']),
      fishModel: fishModel,
      fishFormat: asString(m['fishFormat'], 'mp3'),
      fishLatency: asString(m['fishLatency'], 'normal'),
      custom: CustomRequest.fromJson(m['custom']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'kind': kind.name,
        'enabled': enabled,
        'route': route.toJson(),
        'voice': voice,
        'bitrate': bitrate,
        'fishKey': fishKey,
        'fishModel': fishModel,
        'fishFormat': fishFormat,
        'fishLatency': fishLatency,
        'custom': custom.toJson(),
      };

  EngineConfig clone() => EngineConfig.fromJson(jsonDecode(jsonEncode(toJson())));
}

// ────────────────────────────── 阅读配置模型 ──────────────────────────────

class SentenceRule {
  String terminators;
  String closers;
  int minLen;
  int maxLen;
  bool mergeShort;

  SentenceRule({
    this.terminators = '。！？!?；;….',
    this.closers = '”’」』）)】》"\'',
    this.minLen = 6,
    this.maxLen = 140,
    this.mergeShort = true,
  });

  factory SentenceRule.fromJson(dynamic raw) {
    final m = asMap(raw);
    return SentenceRule(
      terminators: asString(m['terminators'], '。！？!?；;….'),
      closers: asString(m['closers'], '”’」』）)】》"\' '),
      minLen: asInt(m['minLen'], 6).clamp(2, 60).toInt(),
      maxLen: asInt(m['maxLen'], 140).clamp(20, 600).toInt(),
      mergeShort: asBool(m['mergeShort'], true),
    );
  }

  Map<String, dynamic> toJson() => {
        'terminators': terminators,
        'closers': closers,
        'minLen': minLen,
        'maxLen': maxLen,
        'mergeShort': mergeShort,
      };

  String get signature => '$terminators|$closers|$minLen|$maxLen|$mergeShort';
}

class BookEntry {
  String id;
  String title;
  String path;
  String format;
  int size;
  int totalChars;
  int charOffset;
  String addedAt;
  String lastReadAt;

  /// 打开时的文件指纹，用来判断源文件是否被改过
  String fingerprint;

  BookEntry({
    required this.id,
    required this.title,
    required this.path,
    required this.format,
    this.size = 0,
    this.totalChars = 0,
    this.charOffset = 0,
    this.addedAt = '',
    this.lastReadAt = '',
    this.fingerprint = '',
  });

  double get progress => totalChars <= 0 ? 0 : (charOffset / totalChars).clamp(0.0, 1.0).toDouble();

  factory BookEntry.fromJson(dynamic raw) {
    final m = asMap(raw);
    return BookEntry(
      id: asString(m['id']),
      title: asString(m['title'], '未命名'),
      path: asString(m['path']),
      format: asString(m['format'], 'txt'),
      size: asInt(m['size']),
      totalChars: asInt(m['totalChars']),
      charOffset: asInt(m['charOffset']),
      addedAt: asString(m['addedAt']),
      lastReadAt: asString(m['lastReadAt']),
      fingerprint: asString(m['fingerprint']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'path': path,
        'format': format,
        'size': size,
        'totalChars': totalChars,
        'charOffset': charOffset,
        'addedAt': addedAt,
        'lastReadAt': lastReadAt,
        'fingerprint': fingerprint,
      };
}

class Bookmark {
  String id;
  String bookId;
  String bookTitle;
  int charOffset;
  int sentenceIndex;
  String note;
  String createdAt;

  Bookmark({
    required this.id,
    required this.bookId,
    required this.bookTitle,
    required this.charOffset,
    this.sentenceIndex = 0,
    this.note = '',
    this.createdAt = '',
  });

  factory Bookmark.fromJson(dynamic raw) {
    final m = asMap(raw);
    return Bookmark(
      id: asString(m['id'], md5Hex('${DateTime.now().microsecondsSinceEpoch}')),
      bookId: asString(m['bookId']),
      bookTitle: asString(m['bookTitle']),
      charOffset: asInt(m['charOffset']),
      sentenceIndex: asInt(m['sentenceIndex']),
      note: asString(m['note']),
      createdAt: asString(m['createdAt']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'bookId': bookId,
        'bookTitle': bookTitle,
        'charOffset': charOffset,
        'sentenceIndex': sentenceIndex,
        'note': note,
        'createdAt': createdAt,
      };
}

class AppConfig {
  int version = 5;

  List<EngineConfig> engines = <EngineConfig>[];
  String activeEngineId = 'ms';

  double speed = 1.75;
  int poolSize = 4;

  /// 句与句之间的停顿（毫秒），默认 200
  int sentenceGapMs = 200;

  /// 并发预读句数（3–10）
  int prefetchDepth = 4;

  /// 用户自建发音人
  List<VoiceEntry> voices = <VoiceEntry>[];

  bool autoCenter = true;
  bool autoInvertText = true;
  bool keepSidebarDocked = true;

  /// 音频码率（kbps）：64 省流量/省配额，128 音质更好
  int bitrate = 64;

  double fontSize = 17;
  double lineHeight = 1.75;

  int bgColor = 0xFFF6F1E7;
  int fgColor = 0xFF262626;
  int highlightColor = 0xFFFFD54F;

  SentenceRule rule = SentenceRule();

  List<BookEntry> shelf = <BookEntry>[];
  List<Bookmark> bookmarks = <Bookmark>[];
  Map<String, int> positions = <String, int>{};

  String lastBookId = '';
  String logLevel = 'all';

  AppConfig() {
    engines = [EngineConfig.microsoft(), EngineConfig.fish(), EngineConfig.customEngine()];
    ensureDefaultVoices();
  }

  /// 新装用户先送一个可直接用的 Fish 示例发音人
  void ensureDefaultVoices() {
    final fish = engines.where((e) => e.kind == EngineKind.fish).toList();
    if (fish.isEmpty) return;
    final engineId = fish.first.id;
    if (voices.any((v) => v.voiceId == defaultFishVoiceId)) return;
    voices.add(VoiceEntry(
      id: 'fish_default',
      name: 'Fish 官方示例音色',
      engineId: engineId,
      voiceId: defaultFishVoiceId,
      note: '可直接使用，也可改成自己的模型 ID',
    ));
  }

  List<VoiceEntry> voicesOf(String engineId) =>
      voices.where((v) => v.engineId == engineId).toList();

  EngineConfig? get activeEngine {
    for (final e in engines) {
      if (e.id == activeEngineId) return e;
    }
    return engines.isEmpty ? null : engines.first;
  }

  bool get darkText => autoInvertText ? luminanceOf(bgColor) > 0.5 : false;

  factory AppConfig.fromJson(dynamic raw) {
    final m = asMap(raw);
    final cfg = AppConfig();
    final oldVersion = asInt(m['version'], 5);
    cfg.version = 6;
    final engines = asList(m['engines']).map((e) => EngineConfig.fromJson(e)).toList();
    if (engines.isNotEmpty) cfg.engines = engines;
    cfg.activeEngineId = asString(m['activeEngineId'], cfg.engines.first.id);
    if (!cfg.engines.any((e) => e.id == cfg.activeEngineId)) {
      cfg.activeEngineId = cfg.engines.first.id;
    }
    cfg.speed = asDouble(m['speed'], 1.75).clamp(0.5, 3.0).toDouble();
    cfg.poolSize = asInt(m['poolSize'], 4).clamp(1, 16).toInt();
    cfg.sentenceGapMs = asInt(m['sentenceGapMs'], 200).clamp(0, 2000).toInt();
    cfg.prefetchDepth = asInt(m['prefetchDepth'], 4).clamp(3, 10).toInt();
    cfg.autoCenter = asBool(m['autoCenter'], true);
    cfg.autoInvertText = asBool(m['autoInvertText'], true);
    cfg.keepSidebarDocked = asBool(m['keepSidebarDocked'], true);
    cfg.bitrate = asInt(m['bitrate'], 64) == 128 ? 128 : 64;
    // 音质是全局设置，旧配置里引擎各自的码率统一跟随全局
    for (final e in cfg.engines) {
      e.bitrate = cfg.bitrate;
    }
    cfg.fontSize = asDouble(m['fontSize'], 17).clamp(12, 32).toDouble();
    cfg.lineHeight = asDouble(m['lineHeight'], 1.75).clamp(1.2, 2.6).toDouble();
    cfg.bgColor = m.containsKey('bgColor') ? asInt(m['bgColor'], 0xFFF6F1E7) : 0xFFF6F1E7;
    cfg.fgColor = m.containsKey('fgColor') ? asInt(m['fgColor'], 0xFF262626) : 0xFF262626;
    cfg.highlightColor = m.containsKey('highlightColor')
        ? asInt(m['highlightColor'], 0xFFFFD54F)
        : 0xFFFFD54F;
    cfg.rule = SentenceRule.fromJson(m['rule']);
    // v5 及更早的默认规则没有英文句号，这里补上；缩写/小数在断句器里已单独放行
    if (oldVersion < 6 && !cfg.rule.terminators.contains('.')) {
      cfg.rule.terminators = '${cfg.rule.terminators}.';
    }

    cfg.shelf = asList(m['shelf']).map((e) => BookEntry.fromJson(e)).toList();
    cfg.bookmarks = asList(m['bookmarks']).map((e) => Bookmark.fromJson(e)).toList();
    final posRaw = asMap(m['positions']);
    cfg.positions = posRaw.map((k, v) => MapEntry(k, asInt(v)));
    cfg.lastBookId = asString(m['lastBookId']);
    cfg.logLevel = asString(m['logLevel'], 'all');
    final hasVoices = m.containsKey('voices');
    cfg.voices = asList(m['voices']).map((e) => VoiceEntry.fromJson(e)).toList();
    // 空数组也要补默认，否则新装用户会看到“没有发音人”
    if (!hasVoices || cfg.voices.isEmpty) cfg.ensureDefaultVoices();
    return cfg;
  }

  Map<String, dynamic> toJson() => {
        'version': version,
        'engines': engines.map((e) => e.toJson()).toList(),
        'activeEngineId': activeEngineId,
        'speed': speed,
        'poolSize': poolSize,
        'sentenceGapMs': sentenceGapMs,
        'prefetchDepth': prefetchDepth,
        'voices': voices.map((e) => e.toJson()).toList(),
        'autoCenter': autoCenter,
        'autoInvertText': autoInvertText,
        'keepSidebarDocked': keepSidebarDocked,
        'bitrate': bitrate,
        'fontSize': fontSize,
        'lineHeight': lineHeight,
        'bgColor': bgColor,
        'fgColor': fgColor,
        'highlightColor': highlightColor,
        'rule': rule.toJson(),
        'shelf': shelf.map((e) => e.toJson()).toList(),
        'bookmarks': bookmarks.map((e) => e.toJson()).toList(),
        'positions': positions,
        'lastBookId': lastBookId,
        'logLevel': logLevel,
      };
}

// ────────────────────────────── 配置存储 ──────────────────────────────

class ConfigStore {
  static final ConfigStore instance = ConfigStore._();
  ConfigStore._();

  AppConfig config = AppConfig();
  Timer? _debounce;
  bool loaded = false;

  bool _saving = false;
  bool _dirty = false;
  String? _lastWritten;

  Future<AppConfig> load() async {
    try {
      var f = AppPaths.configFile;
      var bak = File('${f.path}.bak');
      if (!f.existsSync() && bak.existsSync()) {
        // 上次写到一半被杀：用备份顶一下
        try {
          bak.copySync(f.path);
        } catch (_) {}
      }
      if (f.existsSync()) {
        final raw = jsonDecode(await f.readAsString());
        config = AppConfig.fromJson(raw);
        AppLogger.info('配置加载完成：${config.engines.length} 个引擎 / 书架 ${config.shelf.length} 本');
      } else {
        config = AppConfig();
        await saveNow();
        AppLogger.info('首次启动，生成默认配置');
      }
    } catch (e, st) {
      config = AppConfig();
      AppLogger.error('配置损坏，已回退默认', e, st);
      try {
        final bad = AppPaths.configFile;
        if (bad.existsSync()) bad.renameSync('${bad.path}.broken');
      } catch (_) {}
    }
    loaded = true;
    return config;
  }

  void scheduleSave() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 500), () => unawaited(saveNow()));
  }

  /// 原子写：写 tmp → 旧文件转 bak → tmp 转正 → 删 bak；并发调用合并成一次
  Future<void> saveNow() async {
    _debounce?.cancel();
    _debounce = null;
    if (_saving) {
      _dirty = true;
      return;
    }
    _saving = true;
    try {
      do {
        _dirty = false;
        await _writeOnce();
      } while (_dirty);
    } finally {
      _saving = false;
    }
  }

  Future<void> _writeOnce() async {
    try {
      final f = AppPaths.configFile;
      final json = const JsonEncoder.withIndent('  ').convert(config.toJson());
      // 没有变化就不写盘：10s 兜底定时器不再无条件重写整份配置
      if (json == _lastWritten && f.existsSync()) return;
      if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(json, flush: true);
      final bak = File('${f.path}.bak');
      if (bak.existsSync()) {
        try {
          bak.deleteSync();
        } catch (_) {}
      }
      if (f.existsSync()) {
        try {
          f.renameSync(bak.path);
        } catch (_) {}
      }
      await tmp.rename(f.path);
      _lastWritten = json;
      if (bak.existsSync()) {
        try {
          bak.deleteSync();
        } catch (_) {}
      }
    } catch (e, st) {
      AppLogger.error('配置保存失败', e, st);
    }
  }
}

// ────────────────────────────── 备份 / 恢复 ──────────────────────────────

class BackupService {
  static String export(AppConfig config) {
    final data = config.toJson();
    data['exportedAt'] = DateTime.now().toIso8601String();
    data['app'] = 'TtsReader';
    return const JsonEncoder.withIndent('  ').convert(data);
  }

  /// 强容错导入；兼容旧版代理字段与旧字段名
  static AppConfig import(String jsonText) {
    final raw = jsonDecode(jsonText);
    final m = asMap(raw);
    // 旧版可能把整个配置放在 config 字段里
    final payload = m.containsKey('engines') || m.containsKey('shelf') ? m : asMap(m['config']);
    final cfg = AppConfig.fromJson(payload);
    // 旧版 shelf 字段可能叫 books
    if (cfg.shelf.isEmpty && payload['books'] is List) {
      cfg.shelf = asList(payload['books']).map((e) => BookEntry.fromJson(e)).toList();
    }
    return cfg;
  }
}
