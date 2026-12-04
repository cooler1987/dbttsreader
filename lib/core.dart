// ============================================================================
// core.dart —— 基础设施层：路径、日志、配置模型、网络路由、指纹、备份
// 依赖：仅 Flutter / dart:io / crypto / http
// ============================================================================

import 'dart:async';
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
  /// 每次写日志自增，界面用 ValueListenableBuilder 实时刷新
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);
  static final List<LogLine> _ring = <LogLine>[];
  static final List<String> _pending = <String>[];
  static IOSink? _sink;
  static File? _file;
  static bool _ready = false;

  static Future<void> init() async {
    try {
      final f = File(p.join(AppPaths.logs.path, 'app_${_day(DateTime.now())}.log'));
      _file = f;
      _sink = f.openWrite(mode: FileMode.append);
      _ready = true;
      for (final line in _pending) {
        _sink!.write('$line\n');
      }
      _pending.clear();
      unawaited(_sink!.flush());
      _rotateIfNeeded();
    } catch (_) {
      _ready = false;
    }
  }

  static String _day(DateTime d) =>
      '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';

  static bool _rotating = false;

  static void _rotateIfNeeded() {
    final f = _file;
    if (f == null || _rotating) return;
    try {
      if (!f.existsSync() || f.lengthSync() <= 4 * 1024 * 1024) return;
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
      if (bak.existsSync()) bak.deleteSync();
      f.renameSync(bak.path);
      _sink = File(f.path).openWrite(mode: FileMode.append);
    } catch (_) {
      // 极端情况（文件句柄被占用）就放弃本次轮转，不影响继续写
      _sink = File(f.path).openWrite(mode: FileMode.append);
    } finally {
      _rotating = false;
    }
  }

  static void _emit(String lv, String message, [String? detail]) {
    final msg = detail == null || detail.isEmpty ? message : '$message | $detail';
    final line = LogLine(DateTime.now(), lv, msg);
    _ring.add(line);
    revision.value = revision.value + 1;
    if (_ring.length > 2000) _ring.removeRange(0, _ring.length - 2000);
    final lvIndex = (lv == 'E' ? 0 : (lv == 'I' ? 1 : 2));
    final filterIndex = (level == LogLevel.error ? 0 : (level == LogLevel.info ? 1 : 2));
    if (lvIndex > filterIndex) return;
    if (_ready && _sink != null) {
      try {
        _sink!.write('${line.text}\n');
        unawaited(_sink!.flush());
        if (_ring.length % 200 == 0) _rotateIfNeeded();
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
    return _ring.sublist(_ring.length - count);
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
        buf.writeln(f.readAsStringSync());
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
      if (value != null && !value.startsWith('http') && value.contains('://')) {
        // socks 等 dart:io 不支持，直接视为空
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
          enable = parts.isNotEmpty && parts.last.trim() == '0x1';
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

  static String? _normalize(String? raw) {
    if (raw == null) return null;
    var v = raw.trim();
    if (v.isEmpty) return null;
    if (v.contains(';')) v = v.split(';').firstWhere((e) => e.contains('='), orElse: () => v);
    if (v.contains('=')) v = v.split('=').last;
    v = v.replaceFirst(RegExp(r'^[a-zA-Z]+://'), '');
    v = v.split('/').first;
    if (!v.contains(':')) return null;
    return v;
  }
}

class HttpClientFactory {
  static Future<http.Client> create(
    NetworkRoute route, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final io = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = const Duration(seconds: 10)
      ..userAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) TtsReader/1.0';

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
    if (proxy != null && proxy.contains(':') && proxy.isNotEmpty) {
      final v = proxy;
      io.findProxy = (uri) => 'PROXY $v';
    } else {
      io.findProxy = (uri) => 'DIRECT';
    }
    return IOClient(io);
  }
}

// ────────────────────────────── 书籍指纹 ──────────────────────────────

class BookFingerprint {
  /// 文件大小 + 头尾各 4KB 的 MD5，避免整本读取
  static String ofFile(String path, int size) {
    try {
      final raf = File(path).openSync(mode: FileMode.read);
      try {
        final headLen = math.min(4096, size);
        final head = raf.readSync(headLen);
        final tailOffset = math.max(0, size - 4096);
        raf.setPositionSync(tailOffset);
        final tail = raf.readSync(math.min(4096, size));
        return md5Hex('file|$size|${md5.convert(head)}|${md5.convert(tail)}');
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
    this.terminators = '。！？!?；;…',
    this.closers = '”’」』）)】》"\'',
    this.minLen = 6,
    this.maxLen = 140,
    this.mergeShort = true,
  });

  factory SentenceRule.fromJson(dynamic raw) {
    final m = asMap(raw);
    return SentenceRule(
      terminators: asString(m['terminators'], '。！？!?；;…'),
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
  int version = 4;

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
  String sentenceCacheSign = '';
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
    cfg.version = asInt(m['version'], 4);
    final engines = asList(m['engines']).map((e) => EngineConfig.fromJson(e)).toList();
    if (engines.isNotEmpty) cfg.engines = engines;
    cfg.activeEngineId = asString(m['activeEngineId'], cfg.engines.first.id);
    if (!cfg.engines.any((e) => e.id == cfg.activeEngineId)) {
      cfg.activeEngineId = cfg.engines.first.id;
    }
    cfg.speed = asDouble(m['speed'], 1.75).clamp(0.75, 2.0).toDouble();
    cfg.poolSize = asInt(m['poolSize'], 4).clamp(1, 16).toInt();
    cfg.sentenceGapMs = asInt(m['sentenceGapMs'], 200).clamp(0, 2000).toInt();
    cfg.prefetchDepth = asInt(m['prefetchDepth'], 4).clamp(3, 10).toInt();
    cfg.autoCenter = asBool(m['autoCenter'], true);
    cfg.autoInvertText = asBool(m['autoInvertText'], true);
    cfg.fontSize = asDouble(m['fontSize'], 17).clamp(12, 32).toDouble();
    cfg.lineHeight = asDouble(m['lineHeight'], 1.75).clamp(1.2, 2.6).toDouble();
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
    cfg.lastBookId = asString(m['lastBookId']);
    cfg.sentenceCacheSign = asString(m['sentenceCacheSign']);
    cfg.logLevel = asString(m['logLevel'], 'all');
    final hasVoices = m.containsKey('voices');
    cfg.voices = asList(m['voices']).map((e) => VoiceEntry.fromJson(e)).toList();
    if (!hasVoices) cfg.ensureDefaultVoices();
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
        'sentenceCacheSign': sentenceCacheSign,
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

  Future<AppConfig> load() async {
    try {
      final f = AppPaths.configFile;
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
    _debounce = Timer(const Duration(milliseconds: 500), () => saveNow());
  }

  Future<void> saveNow() async {
    try {
      final f = AppPaths.configFile;
      if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert(config.toJson()), flush: true);
      if (f.existsSync()) f.deleteSync();
      tmp.renameSync(f.path);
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
