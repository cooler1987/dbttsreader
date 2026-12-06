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

  /// 绿色版策略：所有数据放在 exe 同级 tts_data 目录；若不可写则退回 LOCALAPPDATA。
  /// 注意：书籍本身永远直接读原始路径，这里只存配置/日志/解析缓存，不复制图书。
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
    _sweepTemp();
    _sweepOldLogs();
  }

  /// 启动早期的保守清理：此时还没拿到单实例锁，可能真有别的实例在跑，
  /// 所以只删 24 小时前的遗留文件。
  static void _sweepTemp() {
    try {
      final cutoff = DateTime.now().subtract(const Duration(hours: 24));
      for (final e in temp.listSync()) {
        try {
          final name = p.basename(e.path);
          if (!e.statSync().modified.isBefore(cutoff)) continue;
          if (e is File &&
              (name.endsWith('.mp3') ||
                  name.startsWith('pipe_') ||
                  name.startsWith('single_play_buffer') ||
                  name.startsWith('buf_'))) {
            e.deleteSync();
          } else if (e is Directory && name.startsWith('export_')) {
            e.deleteSync(recursive: true);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 必须在拿到单实例锁之后调用：此时可以确定没有别的实例正在用这些文件，
  /// 上次崩溃遗留的音频管道 / 导出分片一次性清干净，不再等 24 小时。
  static void sweepTempAggressive() {
    try {
      for (final e in temp.listSync()) {
        try {
          final name = p.basename(e.path);
          if (e is File &&
              (name.endsWith('.mp3') ||
                  name.startsWith('pipe_') ||
                  name.startsWith('single_play_buffer') ||
                  name.startsWith('buf_'))) {
            e.deleteSync();
          } else if (e is Directory && name.startsWith('export_')) {
            e.deleteSync(recursive: true);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 日志保留 14 天，避免常年累积
  static void _sweepOldLogs() {
    try {
      final cutoff = DateTime.now().subtract(const Duration(days: 14));
      for (final f in logs.listSync().whereType<File>()) {
        try {
          if (p.basename(f.path).startsWith('app_') && f.statSync().modified.isBefore(cutoff)) {
            f.deleteSync();
          }
        } catch (_) {}
      }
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

// ────────────────────────────── 日志（5 级 + 开关 + 单点过滤） ──────────────────────────────
enum LogLevel { trace, debug, info, warn, error }

const List<String> _logLevelLabels = <String>['跟踪', '调试', '信息', '警告', '错误'];

String logLevelLabel(LogLevel v) => _logLevelLabels[v.index];

LogLevel logLevelFromName(String name) {
  switch (name.trim().toLowerCase()) {
    case 'trace':
      return LogLevel.trace;
    case 'debug':
      return LogLevel.debug;
    case 'warn':
      return LogLevel.warn;
    case 'error':
      return LogLevel.error;
    default:
      return LogLevel.info;
  }
}

class LogLine {
  final DateTime time;
  final LogLevel level;
  final String message;
  LogLine(this.time, this.level, this.message);
  String get text {
    final t =
        '${_two(time.month)}-${_two(time.day)} ${_two(time.hour)}:${_two(time.minute)}:${_two(time.second)}.${time.millisecond.toString().padLeft(3, '0')}';
    return '[$t][${_short(level)}] $message';
  }

  static String _two(int v) => v < 10 ? '0$v' : '$v';
  static String _short(LogLevel v) => const <String>['T', 'D', 'I', 'W', 'E'][v.index];
}

class AppLogger {
  /// 总开关：关闭后不再采集、不再落盘；"保留错误"可让崩溃仍能被排查
  static bool enabled = true;
  static bool keepErrorsWhenOff = true;
  static LogLevel minLevel = LogLevel.info;

  /// 界面用 ValueListenableBuilder 刷新；内部做了节流，避免每写一行就重建 UI
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);
  static final Queue<LogLine> _ring = ListQueue<LogLine>();
  static final List<String> _pending = <String>[];
  static IOSink? _sink;
  static File? _file;
  static String _dayKey = '';
  static bool _ready = false;
  static const int _maxRing = 2000;
  static const int _rotateBytes = 4 * 1024 * 1024;
  static const int _flushEveryLines = 12;
  static int _bytesSinceRotate = 0;
  static int _linesSinceFlush = 0;
  static Timer? _flushTimer;
  static bool _revPending = false;
  static bool _rotating = false;

  /// 日志里的密钥 / Token 统一脱敏，日志才敢直接发给别人排查
  static final RegExp _reBearer = RegExp(r'Bearer\s+[A-Za-z0-9\-._~+/=]{8,}', caseSensitive: false);
  static final RegExp _reSecretField = RegExp(
    r'("?(?:authorization|api[_-]?key|apikey|x-api-key|token|secret|password)"?\s*[:=]\s*"?)([^"\s,;}]{4,})',
    caseSensitive: false,
  );
  static final RegExp _reUrlSecret = RegExp(r'((?:key|token|api_key)=)[^&\s]+', caseSensitive: false);

  static void configure({required bool on, required LogLevel level, required bool keepErrors}) {
    enabled = on;
    minLevel = level;
    keepErrorsWhenOff = keepErrors;
  }

  /// 采集端唯一一次过滤：级别 / 开关不通过的日志不进环形队列、不落盘，
  /// 这样界面、内存、文件三处天然一致
  static bool _accept(LogLevel lv) {
    if (!enabled) return keepErrorsWhenOff && lv == LogLevel.error;
    return lv.index >= minLevel.index;
  }

  static String _redact(String text) {
    var s = text.replaceAllMapped(_reBearer, (m) => 'Bearer ***');
    s = s.replaceAllMapped(_reSecretField, (m) => '${m.group(1)}***');
    s = s.replaceAllMapped(_reUrlSecret, (m) => '${m.group(1)}***');
    return s;
  }

  static Future<void> init() async {
    try {
      _openToday();
      _ready = _sink != null;
      if (_pending.isNotEmpty) {
        _sink!.write(_pending.join());
        _pending.clear();
      }
      unawaited(_sink?.flush());
      _startFlushTimer();
    } catch (_) {
      _ready = false;
    }
  }

  static void _startFlushTimer() {
    _flushTimer?.cancel();
    _flushTimer = Timer.periodic(const Duration(seconds: 2), (_) => _flush());
  }

  static String _day(DateTime d) =>
      '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';

  static void _openToday() {
    final key = _day(DateTime.now());
    _file = File(p.join(AppPaths.logs.path, 'app_$key.log'));
    _sink = _file!.openWrite(mode: FileMode.append);
    _dayKey = key;
    try {
      _bytesSinceRotate = _file!.existsSync() ? _file!.lengthSync() : 0;
    } catch (_) {
      _bytesSinceRotate = 0;
    }
  }

  /// 跨天自动换文件：开着过夜也不会把后几天的日志写进启动那天的文件
  static void _ensureToday() {
    final key = _day(DateTime.now());
    if (key == _dayKey && _sink != null) return;
    try {
      unawaited(_sink?.flush());
      unawaited(_sink?.close());
    } catch (_) {}
    _openToday();
    _ready = _sink != null;
  }

  static void _flush() {
    _linesSinceFlush = 0;
    final s = _sink;
    if (s == null) return;
    try {
      unawaited(s.flush().then<void>((_) {}, onError: (Object _, StackTrace __) {}));
    } catch (_) {}
  }

  /// 外部兜底 flush：只刷盘，不再取消内部定时器
  static Future<void> flushNow() async {
    try {
      await _sink?.flush();
    } catch (_) {}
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
      _bytesSinceRotate = 0;
    } catch (_) {
      try {
        _sink = File(f.path).openWrite(mode: FileMode.append);
      } catch (_) {}
      _bytesSinceRotate = 0;
    } finally {
      _rotating = false;
    }
  }

  static void _emit(LogLevel lv, String message, [String? detail]) {
    if (!_accept(lv)) return;
    final raw = detail == null || detail.isEmpty ? message : '$message | $detail';
    final line = LogLine(DateTime.now(), lv, _redact(raw));
    _ring.addLast(line);
    while (_ring.length > _maxRing) {
      _ring.removeFirst();
    }
    _signalRevision();
    final text = '${line.text}\n';
    if (!_ready || _sink == null) {
      _pending.add(text);
      if (_pending.length > 500) _pending.removeAt(0);
      return;
    }
    try {
      _ensureToday();
      _sink!.write(text);
      _bytesSinceRotate += utf8.encode(text).length;
      _linesSinceFlush++;
      if (_linesSinceFlush >= _flushEveryLines) _flush();
      if (_bytesSinceRotate >= _rotateBytes) {
        _bytesSinceRotate = 0;
        _rotateIfNeeded();
      }
    } catch (_) {}
  }

  static void error(String message, [Object? err, StackTrace? st]) {
    var detail = '';
    if (err != null) detail = '$err';
    if (st != null) detail = detail.isEmpty ? '$st' : '$detail | $st';
    _emit(LogLevel.error, message, detail);
  }

  static void warn(String message, [String? detail]) => _emit(LogLevel.warn, message, detail);
  static void info(String message, [String? detail]) => _emit(LogLevel.info, message, detail);
  static void debug(String message, [String? detail]) => _emit(LogLevel.debug, message, detail);
  static void trace(String message, [String? detail]) => _emit(LogLevel.trace, message, detail);

  /// 关键字过滤只影响「读」这一步，不丢已采集的数据
  static List<LogLine> tail(int count, {String keyword = ''}) {
    final kw = keyword.trim().toLowerCase();
    final list = kw.isEmpty
        ? _ring.toList()
        : _ring.where((e) => e.message.toLowerCase().contains(kw)).toList();
    if (count >= list.length) return list;
    return list.sublist(list.length - count);
  }

  static List<LogLine> get all => _ring.toList();

  static String textOf({int limit = 2000, String keyword = ''}) =>
      tail(limit, keyword: keyword).map((e) => e.text).join('\n');

  static void setLevel(LogLevel value) => minLevel = value;
  static LogLevel get level => minLevel;
  static String levelName(LogLevel value) => value.name;

  /// 清空内存与当天日志文件
  static Future<void> clearAll() async {
    _ring.clear();
    revision.value = revision.value + 1;
    try {
      await _sink?.flush();
      await _sink?.close();
      final f = _file;
      if (f != null && f.existsSync()) await f.writeAsString('', flush: true);
    } catch (_) {}
    _sink = null;
    _ready = false;
    try {
      _openToday();
      _ready = _sink != null;
    } catch (_) {
      _ready = false;
    }
  }

  /// 导出全部历史日志（异步读，别在 UI 线程同步扫目录）
  static Future<String> dumpFile() async {
    try {
      final dir = AppPaths.logs;
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).startsWith('app_'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      final buf = StringBuffer();
      for (final f in files) {
        buf.writeln('===== ${p.basename(f.path)} =====');
        try {
          buf.writeln(await f.readAsString());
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
class _GateWaiter {
  final Completer<bool> completer = Completer<bool>();
  Timer? timer;
}

/// 限制同时进行的合成请求数（正文 1 句 + 预读 + 导出共用同一个闸门）。
/// acquire 返回 false = 没拿到名额（已取消），调用方必须立刻退出且不要 release。
class Semaphore {
  Semaphore(this.max);
  final int max;
  int _running = 0;
  final List<_GateWaiter> _waiters = <_GateWaiter>[];
  int get running => _running;
  int get waiting => _waiters.length;

  Future<bool> acquire({bool Function()? isCancelled}) async {
    if (isCancelled?.call() ?? false) return false;
    if (_running < max) {
      _running++;
      return true;
    }
    final w = _GateWaiter();
    _waiters.add(w);
    if (isCancelled != null) {
      w.timer = Timer.periodic(const Duration(milliseconds: 100), (t) {
        if (w.completer.isCompleted) {
          t.cancel();
          return;
        }
        if (isCancelled()) {
          _waiters.remove(w);
          t.cancel();
          w.completer.complete(false);
        }
      });
    }
    final ok = await w.completer.future;
    w.timer?.cancel();
    w.timer = null;
    return ok;
  }

  void release() {
    while (_waiters.isNotEmpty) {
      final w = _waiters.removeAt(0);
      w.timer?.cancel();
      w.timer = null;
      if (!w.completer.isCompleted) {
        w.completer.complete(true);
        return;
      }
    }
    if (_running > 0) _running--;
  }

  /// 会话结束 / 销毁时唤醒所有等待者，避免 Future 永远挂着
  void abortWaiting() {
    final list = List<_GateWaiter>.from(_waiters);
    _waiters.clear();
    for (final w in list) {
      w.timer?.cancel();
      w.timer = null;
      if (!w.completer.isCompleted) w.completer.complete(false);
    }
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
      // 按 "名称 + 类型 + 值" 正则取值，不再依赖系统语言 / 空格宽度
      final enableMatch = RegExp(
        r'ProxyEnable\s+REG_DWORD\s+0x([0-9a-fA-F]+)',
        caseSensitive: false,
      ).firstMatch(out);
      final serverMatch = RegExp(
        r'ProxyServer\s+REG_SZ\s+([^\r\n]+)',
        caseSensitive: false,
      ).firstMatch(out);
      final enable = enableMatch != null &&
          (int.tryParse(enableMatch.group(1) ?? '0', radix: 16) ?? 0) != 0;
      final server = serverMatch?.group(1)?.trim();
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

class _RetiredClient {
  final http.Client client;
  final DateTime at;
  _RetiredClient(this.client, this.at);
}

class HttpClientFactory {
  static final Map<String, http.Client> _cache = <String, http.Client>{};
  static final List<_RetiredClient> _retired = <_RetiredClient>[];

  /// 退休宽限期：旧 client 不再接新请求，但让进行中的请求自然跑完，
  /// 覆盖自定义引擎最长 300s 超时，避免"保存设置把正在合成的一句打断"。
  static const Duration _grace = Duration(seconds: 300);

  /// 同一个路由复用同一个 client（长连接）。
  /// 缓存键包含"实际解析出的代理"：系统代理中途开/关时自然换新连接。
  static Future<http.Client> create(
    NetworkRoute route, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    _sweepRetired();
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
    if (proxy != null && (proxy.isEmpty || !proxy.contains(':'))) proxy = null;
    final key = '${route.key}|${timeout.inSeconds}|${proxy ?? 'direct'}';
    final cached = _cache[key];
    if (cached != null) return cached;
    final io = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = const Duration(seconds: 60)
      ..userAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) TtsReader/1.2';
    final v = proxy;
    io.findProxy = (uri) {
      // 本地中转 / 内网服务必须绕过代理，否则开了系统代理就连不上 127.0.0.1 的引擎
      if (v == null || _isLocalHost(uri.host)) return 'DIRECT';
      return 'PROXY $v';
    };
    final client = IOClient(io);
    _cache[key] = client;
    // 系统代理反复切换时避免池子无限增长；淘汰也走退休，不硬关
    while (_cache.length > 12) {
      final oldest = _cache.keys.first;
      final c = _cache.remove(oldest);
      if (c != null) _retire(c);
    }
    return client;
  }

  static bool _isLocalHost(String host) {
    final h = host.toLowerCase();
    if (h == 'localhost' || h == '::1' || h == '0.0.0.0' || h.startsWith('127.')) return true;
    if (!h.contains('.')) return true; // 内网短主机名
    if (h.startsWith('10.') || h.startsWith('192.168.')) return true;
    if (h.startsWith('172.')) {
      final parts = h.split('.');
      if (parts.length == 4) {
        final second = int.tryParse(parts[1]) ?? -1;
        if (second >= 16 && second <= 31) return true;
      }
    }
    return false;
  }

  /// 路由或代理配置变化后调用：旧连接立刻停用，但不强行 close，
  /// 正在朗读 / 导出的请求继续用旧连接跑完。
  static void invalidate([NetworkRoute? route]) {
    if (route == null) {
      for (final c in _cache.values) {
        _retire(c);
      }
      _cache.clear();
      ProxyResolver._cached = null;
      ProxyResolver._cachedAt = DateTime.fromMillisecondsSinceEpoch(0);
    } else {
      final prefix = '${route.key}|';
      final keys = _cache.keys.where((k) => k.startsWith(prefix)).toList();
      for (final k in keys) {
        final c = _cache.remove(k);
        if (c != null) _retire(c);
      }
    }
    _sweepRetired();
  }

  static void _retire(http.Client c) => _retired.add(_RetiredClient(c, DateTime.now()));

  static void _sweepRetired() {
    if (_retired.isEmpty) return;
    final now = DateTime.now();
    _retired.removeWhere((e) {
      if (now.difference(e.at) < _grace) return false;
      try {
        e.client.close();
      } catch (_) {}
      return true;
    });
  }

  /// 进程退出前统一收尾
  static void shutdown() {
    for (final c in _cache.values) {
      try {
        c.close();
      } catch (_) {}
    }
    _cache.clear();
    for (final e in _retired) {
      try {
        e.client.close();
      } catch (_) {}
    }
    _retired.clear();
  }
}

// ────────────────────────────── 书籍标识 / 指纹 ──────────────────────────────
class BookId {
  /// 书的主键固定用路径，改内容不会变身份（指纹只用于判断是否需要重新解析）
  static String ofPath(String path) => md5Hex('path|${path.toLowerCase()}');
  static String ofText(String text) => md5Hex('text|${text.length}|${md5.convert(utf8.encode(text))}');
}

class BookFingerprint {
  /// 文件大小 + 修改时间 + 头尾各 4KB 的 MD5。
  /// 加入 mtime 后，文件中段被改动也能正确失效缓存。
  static String ofFile(String path, int size) {
    try {
      final mtime = File(path).lastModifiedSync().millisecondsSinceEpoch;
      final raf = File(path).openSync(mode: FileMode.read);
      try {
        final headLen = math.min(4096, size);
        final head = raf.readSync(headLen);
        final tailOffset = math.max(0, size - 4096);
        raf.setPositionSync(tailOffset);
        final tail = raf.readSync(math.min(4096, size));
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

/// 音质档位：默认 64kbps，可选 128kbps
const List<int> audioBitrateChoices = <int>[64, 128];

int normalizeBitrate(int v) => v >= 128 ? 128 : 64;

/// 发音人类型：内置（来自引擎自带音色表）/ 自建
enum VoiceKind { builtin, custom }

/// 发音人：与具体引擎解耦。
/// scope='*' 表示「通用」，任何引擎都能用；scope=engineId 表示只属于该引擎。
class VoiceEntry {
  String id;
  String name;
  String scope;
  String voiceId;
  String note;
  List<String> tags;
  VoiceKind kind;
  bool favorite;
  int order;
  String createdAt;
  String updatedAt;
  VoiceEntry({
    required this.id,
    required this.name,
    required this.scope,
    required this.voiceId,
    this.note = '',
    List<String>? tags,
    this.kind = VoiceKind.custom,
    this.favorite = false,
    this.order = 0,
    this.createdAt = '',
    this.updatedAt = '',
  }) : tags = tags ?? <String>[];
  bool get universal => scope == '*' || scope.trim().isEmpty;
  bool matches(String engineId) => universal || scope == engineId;
  String get displayName => name.trim().isEmpty ? voiceId : name;
  factory VoiceEntry.fromJson(dynamic raw) {
    final m = asMap(raw);
    final scopeRaw = asString(m['scope']);
    final legacyEngine = asString(m['engineId']);
    return VoiceEntry(
      id: asString(m['id'], md5Hex('voice|${DateTime.now().microsecondsSinceEpoch}')),
      name: asString(m['name'], ''),
      scope: scopeRaw.trim().isEmpty ? (legacyEngine.trim().isEmpty ? '*' : legacyEngine) : scopeRaw,
      voiceId: asString(m['voiceId']),
      note: asString(m['note']),
      tags: asList(m['tags']).map((e) => asString(e)).where((e) => e.isNotEmpty).toList(),
      kind: asString(m['kind']) == 'builtin' ? VoiceKind.builtin : VoiceKind.custom,
      favorite: asBool(m['favorite']),
      order: asInt(m['order']),
      createdAt: asString(m['createdAt']),
      updatedAt: asString(m['updatedAt']),
    );
  }
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'scope': scope,
        'voiceId': voiceId,
        'note': note,
        'tags': tags,
        'kind': kind.name,
        'favorite': favorite,
        'order': order,
        'createdAt': createdAt,
        'updatedAt': updatedAt,
      };
  VoiceEntry clone() => VoiceEntry.fromJson(jsonDecode(jsonEncode(toJson())));
}

/// 发音人库：所有增删改都必须走这里，UI 不再直接改 config.voices
class VoiceStore {
  static String newId() =>
      md5Hex('voice|${DateTime.now().microsecondsSinceEpoch}|${math.Random().nextInt(1 << 31)}');

  /// 某个引擎可见的发音人 = 通用 + 该引擎专属；收藏置顶，再按 order/名称
  static List<VoiceEntry> list(AppConfig cfg, String engineId, {bool onlyFavorite = false}) {
    final items = cfg.voices.where((v) => v.matches(engineId)).toList();
    if (onlyFavorite) items.retainWhere((v) => v.favorite);
    items.sort((a, b) {
      if (a.favorite != b.favorite) return a.favorite ? -1 : 1;
      if (a.order != b.order) return a.order.compareTo(b.order);
      return a.displayName.compareTo(b.displayName);
    });
    return items;
  }

  static String _norm(String v) => v.trim().toLowerCase();

  /// 校验：空值、同一作用域下重复 ID
  static String? validate(
    AppConfig cfg, {
    required String scope,
    required String voiceId,
    String? ignoreId,
  }) {
    if (voiceId.trim().isEmpty) return '音色值不能为空';
    final sc = scope.trim().isEmpty ? '*' : scope.trim();
    final dup = cfg.voices.any(
      (v) => v.id != ignoreId && v.scope == sc && _norm(v.voiceId) == _norm(voiceId),
    );
    if (dup) return '该作用域下已经有相同音色 ID';
    return null;
  }

  /// 返回 null 表示成功，否则是错误提示
  static String? add(
    AppConfig cfg, {
    required String scope,
    required String name,
    required String voiceId,
    String note = '',
    List<String> tags = const <String>[],
    VoiceKind kind = VoiceKind.custom,
  }) {
    final err = validate(cfg, scope: scope, voiceId: voiceId);
    if (err != null) return err;
    final now = DateTime.now().toIso8601String();
    cfg.voices.add(VoiceEntry(
      id: newId(),
      name: name.trim(),
      scope: scope.trim().isEmpty ? '*' : scope.trim(),
      voiceId: voiceId.trim(),
      note: note.trim(),
      tags: tags,
      kind: kind,
      order: cfg.voices.length,
      createdAt: now,
      updatedAt: now,
    ));
    return null;
  }

  static String? update(
    AppConfig cfg,
    String id, {
    String? name,
    String? voiceId,
    String? scope,
    String? note,
    List<String>? tags,
    bool? favorite,
    int? order,
  }) {
    final idx = cfg.voices.indexWhere((v) => v.id == id);
    if (idx < 0) return '发音人不存在';
    final v = cfg.voices[idx];
    final nextScope = scope == null || scope.trim().isEmpty ? v.scope : scope.trim();
    final nextVoice = voiceId == null ? v.voiceId : voiceId.trim();
    final err = validate(cfg, scope: nextScope, voiceId: nextVoice, ignoreId: id);
    if (err != null) return err;
    v.scope = nextScope;
    v.voiceId = nextVoice;
    if (name != null) v.name = name.trim();
    if (note != null) v.note = note.trim();
    if (tags != null) v.tags = tags.where((e) => e.trim().isNotEmpty).toList();
    if (favorite != null) v.favorite = favorite;
    if (order != null) v.order = order;
    v.updatedAt = DateTime.now().toIso8601String();
    return null;
  }

  static VoiceEntry? remove(AppConfig cfg, String id) {
    final idx = cfg.voices.indexWhere((v) => v.id == id);
    if (idx < 0) return null;
    return cfg.voices.removeAt(idx);
  }

  /// 删除引擎时级联：专属发音人转成通用（不丢用户数据），同名冲突则删除
  static int pruneEngine(AppConfig cfg, String engineId) {
    var changed = 0;
    final scoped = cfg.voices.where((v) => v.scope == engineId).toList();
    for (final v in scoped) {
      final conflict = cfg.voices.any(
        (other) => other.id != v.id && other.scope == '*' && _norm(other.voiceId) == _norm(v.voiceId),
      );
      if (conflict) {
        cfg.voices.remove(v);
      } else {
        v.scope = '*';
        v.updatedAt = DateTime.now().toIso8601String();
      }
      changed++;
    }
    return changed;
  }

  /// 新装用户先送一个可直接用的 Fish 示例音色（通用作用域）
  static void ensureDefaults(AppConfig cfg) {
    final hasFish = cfg.engines.any((e) => e.kind == EngineKind.fish);
    if (!hasFish) return;
    if (cfg.voices.any((v) => v.voiceId == defaultFishVoiceId)) return;
    final now = DateTime.now().toIso8601String();
    cfg.voices.add(VoiceEntry(
      id: 'fish_default',
      name: 'Fish 官方示例音色',
      scope: '*',
      voiceId: defaultFishVoiceId,
      note: '可直接使用，也可改成自己的模型 ID',
      kind: VoiceKind.builtin,
      order: 0,
      createdAt: now,
      updatedAt: now,
    ));
  }

  /// 去重 + 补默认值：读取老配置后调用一次
  static void migrate(AppConfig cfg) {
    final seen = <String>{};
    final keep = <VoiceEntry>[];
    for (final v in cfg.voices) {
      if (v.voiceId.trim().isEmpty) continue;
      if (v.scope.trim().isEmpty) v.scope = '*';
      final key = '${v.scope}|${_norm(v.voiceId)}';
      if (!seen.add(key)) continue;
      if (v.createdAt.isEmpty) v.createdAt = DateTime.now().toIso8601String();
      if (v.updatedAt.isEmpty) v.updatedAt = v.createdAt;
      keep.add(v);
    }
    for (var i = 0; i < keep.length; i++) {
      if (keep[i].order == 0) keep[i].order = i;
    }
    cfg.voices = keep;
    ensureDefaults(cfg);
  }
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
        bitrate: 64,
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
      bitrate: normalizeBitrate(asInt(m['bitrate'], 64)),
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
  /// 默认终止符含英文句号（splitSentences 内有缩写/小数/URL 保护）
  static const String defaultTerminators = '。！？!?；;….';
  static const String defaultClosers = '”’」』）)】》"\' ';
  String terminators;
  String closers;
  int minLen;
  int maxLen;
  bool mergeShort;
  SentenceRule({
    this.terminators = defaultTerminators,
    this.closers = defaultClosers,
    this.minLen = 6,
    this.maxLen = 140,
    this.mergeShort = true,
  });
  factory SentenceRule.fromJson(dynamic raw) {
    final m = asMap(raw);
    return SentenceRule(
      terminators: asString(m['terminators'], defaultTerminators),
      closers: asString(m['closers'], defaultClosers),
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

  /// 完整文件名（含后缀）；剪贴板等无路径条目退回标题
  String get fileName => path.isEmpty ? title : p.basename(path);
  String get ext => path.isEmpty ? format : p.extension(path).replaceFirst('.', '').toLowerCase();
  String get dirPath => path.isEmpty ? '' : p.dirname(path);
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

  /// 用户可改的标题；留空时显示「章节 · 时间」
  String title;

  /// 用户备注（旧版把整句塞进这里，读取时会迁移到 snippet）
  String note;

  /// 加书签时的那句话（只读展示，不参与编辑）
  String snippet;

  /// 位置唯一真值；重断句后句子号由它重算
  int charOffset;
  int sentenceIndex;
  String chapterTitle;
  int chapterIndex;
  double percent;
  String createdAt;
  String updatedAt;
  String tag;
  int color;
  bool pinned;

  /// 当时的朗读参数快照，换音色后仍知道是怎么听的
  String engineId;
  String voiceId;
  double speed;
  Bookmark({
    required this.id,
    required this.bookId,
    required this.bookTitle,
    required this.charOffset,
    this.sentenceIndex = 0,
    this.title = '',
    this.note = '',
    this.snippet = '',
    this.chapterTitle = '',
    this.chapterIndex = -1,
    this.percent = 0,
    this.createdAt = '',
    this.updatedAt = '',
    this.tag = '',
    this.color = 0,
    this.pinned = false,
    this.engineId = '',
    this.voiceId = '',
    this.speed = 1.0,
  });
  String get displayTitle {
    if (title.trim().isNotEmpty) return title.trim();
    final ch = chapterTitle.trim();
    if (ch.isNotEmpty) return ch;
    return snippet.trim().isEmpty ? '书签' : snippet.trim();
  }

  /// 列表副标题：章节 + 进度 + 备注
  String get subtitle {
    final parts = <String>[];
    if (chapterTitle.trim().isNotEmpty) parts.add(chapterTitle.trim());
    if (percent > 0) parts.add('${(percent * 100).toStringAsFixed(1)}%');
    if (note.trim().isNotEmpty) parts.add(note.trim());
    return parts.join(' · ');
  }

  factory Bookmark.fromJson(dynamic raw) {
    final m = asMap(raw);
    final oldNote = asString(m['note']);
    final hasSnippet = m.containsKey('snippet');
    return Bookmark(
      id: asString(m['id'], md5Hex('bm|${DateTime.now().microsecondsSinceEpoch}')),
      bookId: asString(m['bookId']),
      bookTitle: asString(m['bookTitle']),
      charOffset: asInt(m['charOffset']),
      sentenceIndex: asInt(m['sentenceIndex']),
      title: asString(m['title']),
      note: hasSnippet ? oldNote : '',
      snippet: hasSnippet ? asString(m['snippet']) : oldNote,
      chapterTitle: asString(m['chapterTitle']),
      chapterIndex: asInt(m['chapterIndex'], -1),
      percent: asDouble(m['percent']),
      createdAt: asString(m['createdAt']),
      updatedAt: asString(m['updatedAt']),
      tag: asString(m['tag']),
      color: asInt(m['color']),
      pinned: asBool(m['pinned']),
      engineId: asString(m['engineId']),
      voiceId: asString(m['voiceId']),
      speed: asDouble(m['speed'], 1.0),
    );
  }
  Map<String, dynamic> toJson() => {
        'id': id,
        'bookId': bookId,
        'bookTitle': bookTitle,
        'title': title,
        'note': note,
        'snippet': snippet,
        'charOffset': charOffset,
        'sentenceIndex': sentenceIndex,
        'chapterTitle': chapterTitle,
        'chapterIndex': chapterIndex,
        'percent': percent,
        'createdAt': createdAt,
        'updatedAt': updatedAt,
        'tag': tag,
        'color': color,
        'pinned': pinned,
        'engineId': engineId,
        'voiceId': voiceId,
        'speed': speed,
      };
}

class AppConfig {
  int version = 6;
  List<EngineConfig> engines = <EngineConfig>[];
  String activeEngineId = 'ms';
  double speed = 1.75;

  /// 导出并发默认值（播放并发统一由 prefetchDepth 决定，不再两个旋钮打架）
  int poolSize = 4;

  /// 句与句之间的停顿（毫秒），默认 200
  int sentenceGapMs = 200;

  /// 并发预读句数（3–10），同时就是播放合成闸门宽度
  int prefetchDepth = 4;

  /// 发音人库（通用 + 引擎专属，见 VoiceStore）
  List<VoiceEntry> voices = <VoiceEntry>[];
  bool autoCenter = true;

  /// 开：文字色随背景亮度自动反转；关：使用用户自选文字色
  bool autoInvertText = true;

  /// 侧栏展开状态（持久化）
  bool keepSidebarDocked = true;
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

  /// 日志：总开关 / 最低级别 / 关闭时仍保留错误
  bool logEnabled = true;
  String logLevel = 'info';
  bool logKeepErrors = true;
  AppConfig() {
    engines = [EngineConfig.microsoft(), EngineConfig.fish(), EngineConfig.customEngine()];
    VoiceStore.ensureDefaults(this);
  }
  List<VoiceEntry> voicesOf(String engineId) => VoiceStore.list(this, engineId);

  /// 某引擎下是否还有这个音色（删除发音人后判断是否需要回退）
  bool hasVoiceValue(String engineId, String voiceId) =>
      VoiceStore.list(this, engineId).any((v) => v.voiceId == voiceId);
  List<Bookmark> bookmarksOf(String bookId) {
    final list = bookmarks.where((b) => b.bookId == bookId).toList();
    list.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return b.createdAt.compareTo(a.createdAt);
    });
    return list;
  }

  EngineConfig? get activeEngine {
    for (final e in engines) {
      if (e.id == activeEngineId) return e;
    }
    return engines.isEmpty ? null : engines.first;
  }

  factory AppConfig.fromJson(dynamic raw) {
    final m = asMap(raw);
    final cfg = AppConfig();
    cfg.version = asInt(m['version'], 6);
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
    cfg.fontSize = asDouble(m['fontSize'], 17).clamp(12, 32).toDouble();
    cfg.lineHeight = asDouble(m['lineHeight'], 1.2).clamp(1.2, 2.6).toDouble();
    cfg.bgColor = m.containsKey('bgColor') ? asInt(m['bgColor'], 0xFFF6F1E7) : 0xFFF6F1E7;
    cfg.fgColor = m.containsKey('fgColor') ? asInt(m['fgColor'], 0xFF262626) : 0xFF262626;
    cfg.highlightColor = m.containsKey('highlightColor')
        ? asInt(m['highlightColor'], 0xFFFFD54F)
        : 0xFFFFD54F;
    cfg.rule = SentenceRule.fromJson(m['rule']);
    cfg.shelf = asList(m['shelf']).map((e) => BookEntry.fromJson(e)).toList();
    cfg.bookmarks = asList(m['bookmarks']).map((e) => Bookmark.fromJson(e)).toList();
    final posRaw = asMap(m['positions']);
    cfg.positions = posRaw.map((k, v) => MapEntry(k, asInt(v)));
    // 进度双真值兜底：positions 缺失时用书架里的 charOffset，避免"进度 60% 却从头读"
    for (final entry in cfg.shelf) {
      if (!cfg.positions.containsKey(entry.id) && entry.charOffset > 0) {
        cfg.positions[entry.id] = entry.charOffset;
      }
    }
    cfg.lastBookId = asString(m['lastBookId']);
    cfg.logEnabled = asBool(m['logEnabled'], true);
    cfg.logKeepErrors = asBool(m['logKeepErrors'], true);
    final lv = asString(m['logLevel'], 'info');
    cfg.logLevel = lv == 'all' ? 'trace' : lv;
    cfg.voices = asList(m['voices']).map((e) => VoiceEntry.fromJson(e)).toList();
    VoiceStore.migrate(cfg);
    cfg.version = 6;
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
        'logEnabled': logEnabled,
        'logLevel': logLevel,
        'logKeepErrors': logKeepErrors,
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

  /// 上次成功写盘的序列化结果：内容没变就跳过写盘
  String? _lastSaved;

  /// 最近一次写盘失败原因：数据页会显示，不再"静默丢配置"
  String lastSaveError = '';

  String _encode() => const JsonEncoder.withIndent('  ').convert(config.toJson());

  Future<AppConfig> load() async {
    final f = AppPaths.configFile;
    final bak = File('${f.path}.bak');
    try {
      if (!f.existsSync() && bak.existsSync()) {
        // 上次写到一半被杀：用备份顶一下
        try {
          bak.copySync(f.path);
        } catch (_) {}
      }
      if (f.existsSync()) {
        config = AppConfig.fromJson(jsonDecode(await f.readAsString()));
        AppLogger.info('配置加载完成：${config.engines.length} 个引擎 / 书架 ${config.shelf.length} 本');
      } else {
        config = AppConfig();
        await saveNow();
        AppLogger.info('首次启动，生成默认配置');
      }
    } catch (e, st) {
      AppLogger.error('配置损坏，尝试用备份恢复', e, st);
      var restored = false;
      if (bak.existsSync()) {
        try {
          config = AppConfig.fromJson(jsonDecode(await bak.readAsString()));
          restored = true;
          AppLogger.warn('已用 config.json.bak 恢复配置');
        } catch (_) {}
      }
      if (!restored) {
        config = AppConfig();
        AppLogger.error('备份也不可用，已回退默认配置');
      }
      try {
        if (f.existsSync()) {
          final broken = File('${f.path}.broken');
          if (broken.existsSync()) broken.deleteSync();
          f.renameSync(broken.path);
        }
      } catch (_) {}
      if (restored) {
        try {
          bak.copySync(f.path);
        } catch (_) {}
      }
    }
    _lastSaved = _encode();
    loaded = true;
    return config;
  }

  void scheduleSave() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 500), () => unawaited(saveNow()));
  }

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

  /// 安全写：写 tmp → 回读校验 → 旧文件转 bak → tmp 转正。
  /// 任何一步失败都把 bak 恢复回来，绝不留下"旧的没了、新的没上"的中间态；
  /// 成功后保留 .bak 作为灾难恢复副本。
  Future<void> _writeOnce() async {
    File? tmp;
    File? bak;
    var movedOld = false;
    try {
      final json = _encode();
      if (json == _lastSaved) return;
      final f = AppPaths.configFile;
      if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
      tmp = File('${f.path}.tmp');
      await tmp.writeAsString(json, flush: true);
      final check = await tmp.readAsString();
      if (check != json) throw Exception('临时配置回读校验失败');
      bak = File('${f.path}.bak');
      if (f.existsSync()) {
        if (bak.existsSync()) {
          try {
            bak.deleteSync();
          } catch (_) {}
        }
        try {
          f.renameSync(bak.path);
          movedOld = true;
        } catch (e) {
          throw Exception('无法备份现有配置（文件被占用或无权限）：$e');
        }
      }
      await tmp.rename(f.path);
      _lastSaved = json;
      lastSaveError = '';
    } catch (e, st) {
      lastSaveError = '$e';
      AppLogger.error('配置保存失败', e, st);
      final f = AppPaths.configFile;
      try {
        if (movedOld && bak != null && bak.existsSync() && !f.existsSync()) {
          bak.copySync(f.path);
          AppLogger.warn('写盘失败，已把备份恢复为当前配置');
        }
      } catch (_) {}
      try {
        if (tmp != null && tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
    }
  }
}

// ────────────────────────────── 备份 / 恢复 ──────────────────────────────
class BackupService {
  /// includeSecrets=false：抹掉 API Key 与明文鉴权头，方便安全分享备份
  static String export(AppConfig config, {bool includeSecrets = true}) {
    final data = config.toJson();
    if (!includeSecrets) {
      const sensitive = <String>[
        'authorization', 'x-api-key', 'api-key', 'apikey', 'token', 'x-auth-token',
      ];
      final engines = data['engines'];
      if (engines is List) {
        for (final e in engines) {
          if (e is! Map) continue;
          e['fishKey'] = '';
          final custom = e['custom'];
          if (custom is! Map) continue;
          final headers = custom['headers'];
          if (headers is! List) continue;
          for (final h in headers) {
            if (h is! Map) continue;
            final name = '${h['name'] ?? ''}'.toLowerCase().trim();
            final value = '${h['value'] ?? ''}';
            // 模板变量 {{api_key}} 本身不含密钥，保留；只抹明文
            if (sensitive.contains(name) && !value.contains('{{')) h['value'] = '';
          }
        }
      }
      data['secretsStripped'] = true;
    }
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
