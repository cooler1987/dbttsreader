// ============================================================================
// player.dart —— 播放控制：音频管道（内存直出 + 文件降级）+ 起播竞态收敛
// 缓存 LRU、全局并发闸门、预读、MP3 分段拼接导出、搜索定位
// ============================================================================

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'core.dart';
import 'engine.dart';
import 'parser.dart';

// ────────────────────────────── 音频管道 ──────────────────────────────

class AudioSink {
  AudioSink(this.label) : _id = '${label}_${_seq++}';

  final String label;
  AudioPlayer? _player;
  StreamSubscription<PlayerState>? _stateSub;
  bool _initialized = false;
  bool _started = false;
  bool _useFileFallback = false;
  PlayerState _state = PlayerState.stopped;
  int _gen = 0;

  /// 每个 Sink 独占一个管道文件：正文 / 试听 / 弹窗试听互不覆盖
  static int _seq = 0;
  final String _id;
  String get _pipePath => p.join(AppPaths.runTemp.path, 'pipe_$_id');
  String _ownFile = '';

  bool get started => _started;
  bool get usingFallback => _useFileFallback;

  Future<void> _ensureInit() async {
    if (_initialized) return;
    _initialized = true;
    final player = AudioPlayer(playerId: 'tts_${label}_${_seq++}');
    _player = player;
    _stateSub = player.onPlayerStateChanged.listen(
      (state) {
        _state = state;
        if (state == PlayerState.playing) _started = true;
      },
      onError: (Object e, StackTrace st) {
        AppLogger.error('音频状态流出错[$label]', e, st);
      },
    );
    try {
      await player.setReleaseMode(ReleaseMode.stop);
      await player.setPlayerMode(PlayerMode.mediaPlayer);
    } catch (e) {
      AppLogger.error('音频后端初始化失败[$label]', e);
    }
  }

  Future<void> _removeOwnFile() async {
    if (_ownFile.isEmpty) return;
    try {
      final f = File(_ownFile);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
    _ownFile = '';
  }

  /// 播放一段字节，返回本次播放的代号（用于等待起播/结束）
  Future<int> playBytes(Uint8List bytes, {bool forceFile = false}) async {
    await _ensureInit();
    final player = _player!;
    final gen = ++_gen;
    _started = false;
    _state = PlayerState.stopped;
    try {
      // Windows 的 Media Foundation 对内存流偶发不稳（起播事件丢失/双起播），
      // 目标平台只有 Windows，直接走带 .mp3 扩展名的文件管道，省掉 240ms 探测
      if (forceFile || _useFileFallback || Platform.isWindows) {
        await _playFromFile(player, bytes, gen);
      } else {
        await player.play(BytesSource(bytes), volume: 1.0);
      }
      return gen;
    } catch (e) {
      AppLogger.error('音频播放失败[$label]', e);
      _useFileFallback = true;
      await _playFromFile(player, bytes, gen);
      return gen;
    }
  }

  Future<void> _playFromFile(AudioPlayer player, Uint8List bytes, int gen) async {
    await _removeOwnFile();
    _ownFile = '${_pipePath}_$gen.mp3';
    final dir = Directory(p.dirname(_ownFile));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final f = File(_ownFile);
    await f.writeAsBytes(bytes, flush: true);
    if (gen != _gen) return;
    await player.play(DeviceFileSource(_ownFile), volume: 1.0);
  }

  bool isPaused() => _state == PlayerState.paused;

  Future<void> stop() async {
    _gen++;
    _started = false;
    try {
      await _player?.stop();
    } catch (_) {}
    _state = PlayerState.stopped;
    await _removeOwnFile();
  }

  Future<void> pause() async {
    try {
      await _player?.pause();
    } catch (_) {}
  }

  Future<void> resume() async {
    try {
      await _player?.resume();
    } catch (_) {}
  }

  Future<bool> waitStarted(int gen, {int timeoutMs = 1200}) async {
    final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
    while (DateTime.now().isBefore(deadline)) {
      if (gen != _gen) return false;
      if (_started || _state == PlayerState.playing || _state == PlayerState.completed) return true;
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    return _started && gen == _gen;
  }

  /// 等待本句播完；句内暂停不算失败
  Future<bool> waitFinished(
    int gen, {
    required bool Function() isInterrupted,
    int timeoutMs = 600000,
  }) async {
    final watch = Stopwatch()..start();
    while (true) {
      if (gen != _gen) return false;
      if (isInterrupted()) return true;
      if (!isPaused() && (_state == PlayerState.completed || _state == PlayerState.stopped)) {
        // 给状态流一点余量，避免刚 play 就判结束
        await Future<void>.delayed(const Duration(milliseconds: 120));
        if (gen != _gen) return false;
        if (_state == PlayerState.completed || _state == PlayerState.stopped) return true;
      }
      if (watch.elapsedMilliseconds > timeoutMs) {
        AppLogger.error('音频超时未结束[$label]', 'gen=$gen state=$_state');
        return false;
      }
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }
  }

  Future<void> dispose() async {
    _gen++;
    try {
      await _stateSub?.cancel();
    } catch (_) {}
    try {
      await _player?.dispose();
    } catch (_) {}
    await _removeOwnFile();
    _state = PlayerState.stopped;
  }
}

// ────────────────────────────── 导出 ──────────────────────────────

class ExportReport {
  final String path;
  final int bytes;
  final int written;
  final int failed;
  final int total;
  final List<int> failedIndexes;
  final bool cancelled;
  final Duration elapsed;

  ExportReport({
    required this.path,
    required this.bytes,
    required this.written,
    required this.failed,
    required this.total,
    required this.failedIndexes,
    this.cancelled = false,
    this.elapsed = Duration.zero,
  });
}

class Mp3Exporter {
  /// 逐句合成 → 临时分片 → 流式合并。
  /// 相比"内存里攒完一次性写盘"，分片落盘的好处是：失败句可重试、可断点续传式跳过、
  /// 合并阶段不占内存；同时每片去掉 ID3 头尾，避免拼接后播放器读到中段标签卡顿。
  static Future<ExportReport> export({
    required ParsedBook book,
    required TtsEngine engine,
    required String voice,
    required double speed,
    required String outputPath,
    required int startIndex,
    required int endIndex,
    int concurrency = 4,
    int retries = 3,
    Semaphore? gate,
    void Function(int done, int total, double ratio)? onProgress,
    bool Function()? isCancelled,
    void Function(String message)? onLog,
  }) async {
    final from = startIndex.clamp(0, math.max(0, book.sentences.length - 1)).toInt();
    final to = endIndex.clamp(from, book.sentences.length - 1).toInt();
    final total = to - from + 1;
    final watch = Stopwatch()..start();
    final tmpDir = Directory(p.join(AppPaths.runTemp.path, 'export_${DateTime.now().microsecondsSinceEpoch}'));
    await tmpDir.create(recursive: true);
    final ok = List<bool>.filled(total, false);
    final sizes = List<int>.filled(total, 0);
    var done = 0;
    var failed = 0;
    var cursor = 0;
    var fatal = '';
    final failedIndexes = <int>[];
    final workers = math.min(concurrency.clamp(1, 16), math.max(1, total));

    Future<void> runWorker() async {
      while (true) {
        if (fatal.isNotEmpty || (isCancelled?.call() ?? false)) return;
        final slot = cursor++;
        if (slot >= total) return;
        final index = from + slot;
        Uint8List? data;
        for (var attempt = 1; attempt <= retries; attempt++) {
          if (fatal.isNotEmpty) return;
          try {
            // 与播放共用同一并发闸门：边听边导出时请求量不会翻倍
            if (gate != null) await gate.acquire();
            Uint8List raw;
            try {
              raw = await engine.synthesize(
                text: book.sentences[index].text,
                voice: voice,
                speed: speed,
              );
            } finally {
              gate?.release();
            }
            if (raw.isEmpty) throw Exception('引擎返回空音频');
            final head = raw.length >= 4 ? String.fromCharCodes(raw.take(4)) : '';
            if (head == 'RIFF' || head == 'OggS' || head.startsWith('fLaC')) {
              // 格式是确定性错误：立刻熔断，别让其他 worker 继续白烧额度
              fatal = '引擎输出的是 $head 等非 MP3 数据，无法拼成单个 MP3';
              return;
            }
            final stripped = stripId3Tags(raw);
            if (stripped.length < 4) throw Exception('音频数据异常（${stripped.length} 字节）');
            data = stripped;
            break;
          } catch (e) {
            final fatalError = !_retryableError(e);
            if (fatalError) {
              fatal = _friendlyError(e);
              onLog?.call('第 ${index + 1} 句确定性失败，已停止导出：$e');
              return;
            }
            if (attempt >= retries) {
              onLog?.call('第 ${index + 1} 句连续 $retries 次失败：$e');
            } else {
              onLog?.call('第 ${index + 1} 句第 $attempt 次失败，稍后重试：$e');
              await Future<void>.delayed(Duration(milliseconds: 350 * attempt));
            }
          }
        }
        if (data == null) {
          failed++;
          failedIndexes.add(index);
        } else {
          final chunk = File(p.join(tmpDir.path, '${(slot + 1).toString().padLeft(6, '0')}.mp3'));
          await chunk.writeAsBytes(data, flush: false);
          ok[slot] = true;
          sizes[slot] = data.length;
        }
        done++;
        onProgress?.call(done, total, done / total);
      }
    }

    try {
      await Future.wait(List<Future<void>>.generate(workers, (_) => runWorker()));

      if (fatal.isNotEmpty) {
        throw Exception(fatal);
      }
      final cancelled = isCancelled?.call() ?? false;
      if (cancelled) {
        try {
          final old = File(outputPath);
          if (await old.exists()) await old.delete();
        } catch (_) {}
        return ExportReport(
          path: outputPath,
          bytes: 0,
          written: 0,
          failed: failed,
          total: total,
          failedIndexes: failedIndexes,
          cancelled: true,
          elapsed: watch.elapsed,
        );
      }

      final target = File(outputPath);
      await target.parent.create(recursive: true);
      final sink = target.openWrite();
      var bytesWritten = 0;
      var written = 0;
      try {
        for (var slot = 0; slot < total; slot++) {
          if (!ok[slot]) continue;
          final chunk = File(p.join(tmpDir.path, '${(slot + 1).toString().padLeft(6, '0')}.mp3'));
          if (!await chunk.exists()) continue;
          await sink.addStream(chunk.openRead());
          bytesWritten += sizes[slot];
          written++;
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      if (written == 0) {
        try {
          if (await target.exists()) await target.delete();
        } catch (_) {}
        throw Exception('没有成功合成任何句子，已删除空文件');
      }
      watch.stop();
      onLog?.call('导出完成：$written/$total 句，${formatFileSize(bytesWritten)}，耗时 ${watch.elapsed.inSeconds}s');
      return ExportReport(
        path: outputPath,
        bytes: bytesWritten,
        written: written,
        failed: failed,
        total: total,
        failedIndexes: failedIndexes,
        elapsed: watch.elapsed,
      );
    } finally {
      watch.stop();
      try {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// 去掉 ID3v2 头与 ID3v1 尾：逐句合成时几乎每片都带标签，直接拼会在文件中段插入标签块
  static Uint8List stripId3Tags(Uint8List data) {
    var start = 0;
    var end = data.length;
    if (data.length >= 10 && data[0] == 0x49 && data[1] == 0x44 && data[2] == 0x33) {
      final size = ((data[6] & 0x7F) << 21) | ((data[7] & 0x7F) << 14) | ((data[8] & 0x7F) << 7) | (data[9] & 0x7F);
      start = (10 + size).clamp(0, data.length);
    }
    if (end - 128 > start && data[end - 128] == 0x54 && data[end - 127] == 0x41 && data[end - 126] == 0x47) {
      end -= 128;
    }
    // 每片首帧若带 Xing/Info（声明时长/帧数），拼接后首片会污染总时长与 seek
    final frame = _firstFrameLength(data, start);
    if (frame > 0 && start + frame <= end) {
      final probeEnd = math.min(start + frame, end);
      for (var i = start + 4; i + 4 <= probeEnd; i++) {
        final tag = String.fromCharCodes(data.sublist(i, i + 4));
        if (tag == 'Xing' || tag == 'Info') {
          start += frame;
          break;
        }
      }
    }
    if (start == 0 && end == data.length) return data;
    return Uint8List.sublistView(data, start, end);
  }

  /// 解析 Layer III 首帧长度；解析失败返回 0
  static int _firstFrameLength(Uint8List d, int at) {
    if (at + 4 > d.length) return 0;
    if (d[at] != 0xFF || (d[at + 1] & 0xE0) != 0xE0) return 0;
    final version = (d[at + 1] >> 3) & 0x03; // 3=MPEG1, 2=MPEG2, 0=MPEG2.5
    final layer = (d[at + 1] >> 1) & 0x03; // 1=Layer III
    if (layer != 1) return 0;
    final bitrateIdx = (d[at + 2] >> 4) & 0x0F;
    final rateIdx = (d[at + 2] >> 2) & 0x03;
    if (bitrateIdx == 0 || bitrateIdx == 15 || rateIdx == 3) return 0;
    const rates = [44100, 48000, 32000];
    var sampleRate = rates[rateIdx];
    if (version == 2) sampleRate ~/= 2;
    if (version == 0) sampleRate ~/= 4;
    const br1 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320];
    const br2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160];
    final kbps = (version == 3 ? br1 : br2)[bitrateIdx];
    final padding = (d[at + 2] >> 1) & 0x01;
    final coef = version == 3 ? 144 : 72;
    return (coef * kbps * 1000 ~/ sampleRate) + padding;
  }

  /// 文件名带书名 + 章节 + 区间 + 时间，避免多次导出互相覆盖
  static String defaultFileName({
    required String bookTitle,
    required int fromIndex,
    required int toIndex,
    String? chapterLabel,
    int? totalSentences,
    DateTime? now,
  }) {
    final stamp = fileStamp(now ?? DateTime.now());
    final parts = <String>[sanitizeFileName(bookTitle)];
    if (chapterLabel != null && chapterLabel.trim().isNotEmpty) {
      parts.add(sanitizeFileName(chapterLabel.trim()));
    }
    parts.add('第${fromIndex + 1}-${toIndex + 1}句');
    if (totalSentences != null && totalSentences > 0 && fromIndex == 0 && toIndex == totalSentences - 1) {
      parts.add('全文');
    }
    parts.add(stamp);
    return '${sanitizeFileName(parts.join('_'))}.mp3';
  }
}

// ────────────────────────────── 错误分类 ──────────────────────────────

/// 格式错 / 鉴权失败 / 未配置属于确定性失败，重试只会多烧额度
bool _retryableError(Object? e) {
  if (e == null) return false;
  final msg = '$e'.toLowerCase();
  const fatal = [
    '401', '402', '403', '404', '格式', '无法合成', '未配置', '未填写', 'not configured',
    'non-mp3', 'riff', 'oggs', 'flac', 'invalid api', 'unauthorized', 'balance', '余额',
  ];
  for (final f in fatal) {
    if (msg.contains(f)) return false;
  }
  return msg.contains('timeout') ||
      msg.contains('超时') ||
      msg.contains('429') ||
      msg.contains('500') ||
      msg.contains('502') ||
      msg.contains('503') ||
      msg.contains('504') ||
      msg.contains('socket') ||
      msg.contains('connection') ||
      msg.contains('网络') ||
      msg.contains('temporarily');
}

String _friendlyError(Object? e) {
  final raw = e == null ? '未知错误' : '$e';
  final msg = raw.toLowerCase();
  if (msg.contains('401') || msg.contains('unauthorized')) return '鉴权失败（401）：请检查 API Key';
  if (msg.contains('402') || msg.contains('余额') || msg.contains('balance')) return '额度不足（402）：请检查账户余额';
  if (msg.contains('timeout') || msg.contains('超时')) return '网络超时，可点重试或换线路';
  if (msg.contains('non-mp3') || msg.contains('riff') || msg.contains('oggs')) return '引擎输出不是 MP3，请改成 mp3 格式';
  if (msg.contains('未配置') || msg.contains('未填写')) return '引擎未配置完整，请到设置里补全';
  return raw.length > 120 ? '${raw.substring(0, 120)}…' : raw;
}

// ────────────────────────────── 播放控制 ──────────────────────────────

class ReaderPlayer extends ChangeNotifier {
  ParsedBook? book;
  TtsEngine? engine;
  AudioSink _sink = AudioSink('main');
  AudioSink? _previewSink;

  bool _active = false;
  bool _paused = false;
  String _error = '';
  int index = 0;
  double speed = 1.0;
  String voice = '';

  int _session = 0;
  int _epoch = 0;

  // LRU 音频缓存（有界，不再无限堆积已播过的句子）
  final LinkedHashMap<String, Uint8List> _cache = LinkedHashMap<String, Uint8List>();
  int maxBytes = 24 * 1024 * 1024;
  int _cacheBytes = 0;

  final Set<String> _prefetching = <String>{};
  Semaphore _gate = Semaphore(4);

  int prefetchDepth = 4;
  int sentenceGapMs = 200;
  int poolSize = 4;
  bool _prefetchPaused = false;
  int bufferedAhead = 0;
  String speechState = '就绪';

  DateTime? _sleepUntil;
  bool _sleepEndOfChapter = false;
  Timer? _sleepTimer;
  Timer? _notifyTimer;
  String? _pendingError;

  int get total => book?.sentences.length ?? 0;
  String get current => index < total ? (book?.sentences[index].text ?? '') : '';
  bool get playing => _active;
  bool get paused => _paused;
  String get error => _error;
  bool get hasBook => book != null && total > 0;

  int get charOffset => book == null || total == 0 ? 0 : book!.sentences[index.clamp(0, total - 1).toInt()].start;

  int get chapterIndex {
    if (book == null) return -1;
    return book!.chapterIndexAt(charOffset);
  }

  String get chapterTitle {
    final idx = chapterIndex;
    if (book == null || idx < 0 || idx >= book!.chapters.length) return '';
    return book!.chapters[idx].title;
  }

  int get bufferedCount => _cache.length;
  int get bufferedBytes => _cacheBytes;
  int get prefetchTarget => math.min(total, prefetchDepth);
  String get sleepLabel {
    if (_sleepUntil == null && !_sleepEndOfChapter) return '关闭';
    if (_sleepEndOfChapter) return '读完本章暂停';
    final left = _sleepUntil!.difference(DateTime.now());
    if (left.isNegative) return '关闭';
    return '${left.inMinutes} 分 ${left.inSeconds % 60} 秒后暂停';
  }

  /// 变更书籍/引擎/音色时必须让旧的会话彻底退出，避免两条 _loop 争抢音频
  void _abortSession() {
    _session++;
  }

  // ── 绑定 ────────────────────────────────────────────────

  void attachBook(
    ParsedBook parsed, {
    int startIndex = 0,
    TtsEngine? newEngine,
    String? newVoice,
  }) {
    _abortSession();
    unawaited(_sink.stop());
    book = parsed;
    if (newEngine != null) engine = newEngine;
    if (newVoice != null && newVoice.trim().isNotEmpty) voice = newVoice.trim();
    if (voice.trim().isEmpty) voice = engine?.defaultVoice ?? '';
    index = total == 0 ? 0 : startIndex.clamp(0, total - 1).toInt();
    _active = false;
    _paused = false;
    _error = '';
    speechState = '就绪';
    _dropCache();
    _notify();
  }

  void setEngine(TtsEngine value, {String? preferredVoice}) {
    engine = value;
    if (preferredVoice != null && preferredVoice.trim().isNotEmpty) {
      voice = preferredVoice.trim();
    } else if (voice.trim().isEmpty) {
      voice = value.defaultVoice;
    }
    _epoch++;
    _dropCache();
    if (_active) play(from: index);
    _notify();
  }

  void setVoice(String value) {
    final v = value.trim();
    if (v.isEmpty || v == voice) return;
    voice = v;
    _epoch++;
    _dropCache();
    if (_active) play(from: index);
    _notify();
  }

  void setSpeed(double value) {
    final v = value.clamp(0.5, 3.0).toDouble();
    if ((v - speed).abs() < 0.001) return;
    speed = v;
    _epoch++;
    _dropCache();
    if (_active) play(from: index);
    _notify();
  }

  void setPrefetchDepth(int value) {
    prefetchDepth = value.clamp(3, 10).toInt();
    _notify();
  }

  /// 并发合成线程：与「预读句数」是两件事，前者决定同时在跑几个请求
  void setPoolSize(int value) {
    poolSize = value.clamp(1, 8).toInt();
    _gate = Semaphore(poolSize);
    _notify();
  }

  void setSentenceGap(int ms) {
    sentenceGapMs = ms.clamp(0, 2000).toInt();
    _notify();
  }

  void pausePrefetch() {
    _prefetchPaused = true;
  }

  void resumePrefetch() {
    _prefetchPaused = false;
  }

  // ── 播放控制 ────────────────────────────────────────────

  Future<void> _run(int sid, {int? from}) async {
    if (from != null) index = from;
    await _sink.stop();
    if (sid != _session || !_active) return;
    unawaited(_loop(sid));
  }

  void play({int? from}) {
    if (book == null || total == 0) return;
    if (engine == null) {
      _error = '尚未配置语音引擎，请到设置里选择';
      speechState = '出错';
      _notify();
      return;
    }
    if (from != null) index = from.clamp(0, total - 1).toInt();
    _active = true;
    _paused = false;
    _error = '';
    speechState = '合成中';
    final sid = ++_session;
    _notify();
    unawaited(_run(sid));
  }

  void pause({bool toggle = false}) {
    if (!_active) {
      play();
      return;
    }
    if (toggle && _paused) {
      resume();
      return;
    }
    _paused = true;
    unawaited(_sink.pause());
    speechState = '已暂停';
    _notify();
    _savePositionSoon();
  }

  void resume() {
    if (!_active) {
      play();
      return;
    }
    _paused = false;
    unawaited(_sink.resume());
    speechState = '播放中';
    _notify();
  }

  void toggle() {
    if (!_active) {
      play();
      return;
    }
    if (_paused) {
      resume();
    } else {
      pause();
    }
  }

  void stop() {
    _session++;
    _active = false;
    _paused = false;
    speechState = '已停止';
    unawaited(_sink.stop());
    _cancelSleep();
    _notify();
    _savePositionSoon();
  }

  void previous() {
    if (index > 0) jumpTo(index - 1, autoplay: _active);
  }

  void next() {
    if (index + 1 < total) jumpTo(index + 1, autoplay: _active);
  }

  /// 定位与播放解耦：正在听时搜索定位继续往下读，暂停时才只移动光标
  void jumpTo(int target, {bool autoplay = false}) {
    if (total == 0) return;
    final t = target.clamp(0, total - 1).toInt();
    final wasPlaying = _active && !_paused;
    index = t;
    _error = '';
    _notify();
    _savePositionSoon();
    if (autoplay || wasPlaying) {
      _paused = false;
      play(from: t);
    } else {
      _paused = true;
      _session++;
      unawaited(_sink.stop());
      _active = false;
      speechState = '就绪';
      _notify();
    }
  }

  Future<void> _loop(int sid) async {
    while (_active && sid == _session) {
      if (index >= total) {
        _finish();
        return;
      }
      if (_paused) {
        await Future<void>.delayed(const Duration(milliseconds: 120));
        continue;
      }

      final sentence = book!.sentences[index];
      final key = _key(sentence.text, voice, speed);
      Uint8List? bytes = _cache[key];

      if (bytes == null) {
        speechState = '合成中';
        _notifyThrottled();
        Object? lastError;
        StackTrace? lastStack;
        for (var attempt = 0; attempt < 3; attempt++) {
          try {
            await _gate.acquire();
            try {
              bytes = await engine!.synthesize(text: sentence.text, voice: voice, speed: speed);
            } finally {
              _gate.release();
            }
            if (sid != _session) return;
            _put(key, bytes);
            lastError = null;
            break;
          } catch (e, st) {
            lastError = e;
            lastStack = st;
            // 网络抖动 / 429 / 5xx 自动补两次；401/402/格式错/未配置直接停
            if (!_retryableError(e) || attempt >= 2 || sid != _session) break;
            AppLogger.debug('合成失败，自动重试 ${attempt + 1}/2', '$e');
            await Future<void>.delayed(Duration(milliseconds: 600 * (attempt + 1)));
          }
        }
        if (bytes == null) {
          if (sid != _session) return;
          _error = _friendlyError(lastError);
          AppLogger.error('合成失败：${sentence.text.substring(0, math.min(20, sentence.text.length))}', lastError, lastStack);
          speechState = '出错';
          _active = false;
          _notify();
          return;
        }
      }

      if (sid != _session || !_active) return;
      while (_paused && sid == _session) {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      if (sid != _session) return;

      speechState = '播放中';
      _notifyThrottled();
      _notify();

      var gen = await _sink.playBytes(bytes);
      var started = await _sink.waitStarted(gen, timeoutMs: 1200);
      if (!started && !Platform.isWindows) {
        // 非 Windows 才保留 BytesSource → 文件管道的双起播补丁
        AppLogger.debug('起播超时，改用文件管道重试');
        gen = await _sink.playBytes(bytes, forceFile: true);
        started = await _sink.waitStarted(gen, timeoutMs: 1800);
      }
      if (!started) {
        if (sid != _session) return;
        _error = '音频起播失败';
        AppLogger.error('音频起播失败', '句 ${index + 1}/${total}');
        speechState = '出错';
        _active = false;
        _notify();
        return;
      }

      final finished = await _sink.waitFinished(
        gen,
        isInterrupted: () => sid != _session,
      );
      if (sid != _session) return;
      if (!finished) {
        _error = '播放超时';
        speechState = '出错';
        _active = false;
        _notify();
        return;
      }
      if (_paused) continue;

      // 预读窗口：播放时就把后面几句准备好
      unawaited(_prefetchNear(index + 1));

      if (_sleepEndOfChapter && index + 1 < total) {
        final nextChapter = book!.chapterIndexAt(book!.sentences[index + 1].start);
        if (nextChapter != chapterIndex) {
          _sleepEndOfChapter = false;
          _active = false;
          speechState = '本章读完，已暂停';
          _notify();
          _savePositionSoon();
          return;
        }
      }
      if (_sleepUntil != null && DateTime.now().isAfter(_sleepUntil!)) {
        _cancelSleep();
        _active = false;
        speechState = '定时到点，已暂停';
        _notify();
        _savePositionSoon();
        return;
      }

      index++;
      _savePositionSoon();
      _notify();
      if (sentenceGapMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: sentenceGapMs));
      }
    }
  }

  void _finish() {
    _active = false;
    _paused = false;
    speechState = '播放完毕';
    _notify();
    _savePositionSoon();
  }

  /// md5 抗碰撞：同音色/同语速/同长度的句子在万句级书里也能区分
  String _key(String text, String voice, double speed) =>
      '$voice|${speed.toStringAsFixed(2)}|${md5Hex(text)}';

  void _put(String key, Uint8List bytes) {
    final old = _cache.remove(key);
    if (old != null) _cacheBytes -= old.length;
    _cache[key] = bytes;
    _cacheBytes += bytes.length;
    while (_cache.length > math.max(10, prefetchDepth + 6) || _cacheBytes > maxBytes) {
      final oldest = _cache.keys.first;
      _cacheBytes -= _cache.remove(oldest)?.length ?? 0;
    }
  }

  void _dropCache() {
    _cache.clear();
    _cacheBytes = 0;
    _prefetching.clear();
  }

  Future<void> _prefetchNear(int center) async {
    if (_prefetchPaused || book == null || engine == null) return;
    final targets = <int>[];
    for (var i = center; i < math.min(total, center + prefetchDepth); i++) {
      if (_cache.containsKey(_key(book!.sentences[i].text, voice, speed))) continue;
      if (_prefetching.contains(_key(book!.sentences[i].text, voice, speed))) continue;
      targets.add(i);
    }
    bufferedAhead = targets.length;
    for (final i in targets) {
      unawaited(_prefetchOne(i));
    }
    _notifyThrottled();
  }

  Future<void> _prefetchOne(int i) async {
    if (i < 0 || i >= total) return;
    final text = book!.sentences[i].text;
    final key = _key(text, voice, speed);
    final voiceSnapshot = voice;
    final speedSnapshot = speed;
    final epoch = _epoch;
    if (_prefetching.contains(key) || _cache.containsKey(key)) return;
    _prefetching.add(key);
    try {
      await _gate.acquire();
      try {
        final bytes = await engine!.synthesize(text: text, voice: voiceSnapshot, speed: speedSnapshot);
        if (epoch == _epoch && voiceSnapshot == voice && speedSnapshot == speed) {
          _put(key, bytes);
          AppLogger.debug('预读完成 ${i + 1}/${total} ${formatFileSize(bytes.length)}');
        }
      } finally {
        _gate.release();
      }
    } catch (e) {
      AppLogger.debug('预读失败 ${i + 1}', '$e');
    } finally {
      _prefetching.remove(key);
      _notifyThrottled();
    }
  }

  // ── 试听 ───────────────────────────────────────────────

  Future<String> previewVoice({
    required TtsEngine engine,
    required String voice,
    required double speed,
  }) async {
    _previewSink ??= AudioSink('preview');
    // 试听前先暂停主播放，避免两个声音叠着放
    if (_active && !_paused) {
      pause();
    }
    final watch = Stopwatch()..start();
    try {
      await _previewSink!.stop();
      final bytes = await engine.synthesize(text: '你好，这是当前发音人的试听效果。', voice: voice, speed: speed);
      final gen = await _previewSink!.playBytes(bytes);
      final started = await _previewSink!.waitStarted(gen, timeoutMs: 1500);
      watch.stop();
      if (!started) return '试听合成成功，但音频没能起播（${watch.elapsedMilliseconds}ms）';
      return '试听成功 ${watch.elapsedMilliseconds}ms ${formatFileSize(bytes.length)}';
    } catch (e) {
      watch.stop();
      return '试听失败：$e';
    }
  }

  // ── 睡眠定时 ───────────────────────────────────────────

  void setSleepCountdown(Duration duration) {
    _cancelSleep();
    _sleepUntil = DateTime.now().add(duration);
    _sleepTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (_sleepUntil != null && DateTime.now().isAfter(_sleepUntil!)) {
        _cancelSleep();
        if (_active) {
          _active = false;
          _paused = false;
          unawaited(_sink.stop());
          speechState = '定时到点，已暂停';
        }
        _notify();
      } else {
        _notify();
      }
    });
    _notify();
  }

  void setSleepChapterEnd() {
    _cancelSleep();
    _sleepEndOfChapter = true;
    _notify();
  }

  void _cancelSleep() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepUntil = null;
    _sleepEndOfChapter = false;
  }

  void cancelSleep() {
    _cancelSleep();
    _notify();
  }

  // ── 位置同步 ───────────────────────────────────────────

  void Function(int charOffset, int sentenceIndex)? onProgress;
  Timer? _saveTimer;

  void _savePositionSoon() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 600), () {
      onProgress?.call(charOffset, index);
    });
  }

  void flushProgress() {
    _saveTimer?.cancel();
    onProgress?.call(charOffset, index);
  }

  void _notifyThrottled() {
    if (_notifyTimer?.isActive ?? false) return;
    _notifyTimer = Timer(const Duration(milliseconds: 200), _notify);
  }

  void _notify() {
    final pending = _pendingError;
    if (pending != null && pending.isNotEmpty) {
      _error = pending;
      _pendingError = null;
    }
    super.notifyListeners();
  }

  Future<void> disposePlayer() async {
    _session++;
    _cancelSleep();
    _notifyTimer?.cancel();
    _saveTimer?.cancel();
    await _sink.dispose();
    await _previewSink?.dispose();
    _sink = AudioSink('main');
    super.dispose();
  }
}

// ────────────────────────────── 搜索 ──────────────────────────────

class SearchHit {
  final int start;
  final int end;
  final int sentence;
  final String preview;
  const SearchHit({required this.start, required this.end, required this.sentence, this.preview = ''});
}

// ────────────────────────────── 主控制器 ──────────────────────────────

T? _firstOrNull<T>(Iterable<T> items, bool Function(T item) test) {
  for (final item in items) {
    if (test(item)) return item;
  }
  return null;
}

class ReaderController extends ChangeNotifier {
  ReaderController() {
    _player = ReaderPlayer();
    config = ConfigStore.instance.config;
    player.addListener(_onPlayerChanged);
    player.onProgress = _onProgress;
    player.setSpeed(config.speed);
    player.setPrefetchDepth(config.prefetchDepth);
    player.setPoolSize(config.poolSize);
    player.setSentenceGap(config.sentenceGapMs);
    final cfg = config.activeEngine;
    if (cfg != null) {
      engine = EngineFactory.create(cfg);
      _readyForVoice(cfg);
    }
  }

  late ReaderPlayer _player;
  ReaderPlayer get player => _player;

  late AppConfig config;
  BookEntry? _active;
  TtsEngine? engine;
  ParsedBook? book;
  bool loading = false;
  String status = '就绪';
  String lastError = '';

  List<SearchHit> searchHits = const <SearchHit>[];
  int searchCursor = -1;
  String searchQuery = '';
  String? _lowerCache;
  String? _lowerBookId;

  List<BookEntry> get shelf => config.shelf;
  List<Bookmark> get bookmarks => config.bookmarks;
  List<Bookmark> get currentBookmarks => book == null ? [] : config.bookmarks.where((b) => b.bookId == book!.id).toList();

  void _onPlayerChanged() {
    notifyListeners();
  }

  void _onProgress(int offset, int index) {
    final entry = _active;
    if (entry == null) return;
    entry.charOffset = offset;
    entry.lastReadAt = DateTime.now().toIso8601String();
    config.positions[entry.id] = offset;
    config.lastBookId = entry.id;
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  // ── 打开 / 关闭 ────────────────────────────────────────

  /// 启动恢复：自动打开上次的书并回到保存的句子
  Future<void> restoreLast() async {
    if (book != null || loading) return;
    final id = config.lastBookId;
    if (id.isEmpty) return;
    final entry = _firstOrNull(config.shelf, (e) => e.id == id);
    if (entry == null || entry.path.isEmpty) return;
    if (!File(entry.path).existsSync()) {
      AppLogger.debug('上次的书已不在原路径：${entry.path}');
      return;
    }
    await openShelf(entry);
  }

  Future<void> openShelf(BookEntry entry) async {
    if (entry.path.isEmpty) {
      _loadStatus('该条目没有源文件，无法重新打开');
      return;
    }
    await openPath(entry.path, addToShelf: false);
  }

  Future<void> openPath(String path, {bool addToShelf = true}) async {
    loading = true;
    status = '解析中…';
    lastError = '';
    searchHits = const <SearchHit>[];
    searchCursor = -1;
    searchQuery = '';
    _lowerCache = null;
    _lowerBookId = null;
    notifyListeners();
    try {
      final parsed = await BookParser.parseFile(path, config.rule);
      _applyParsed(parsed, path: path, addToShelf: addToShelf);
    } catch (e, st) {
      _fail('解析失败', e, st);
    }
  }

  Future<void> openText(String text, {String title = '剪贴板内容'}) async {
    loading = true;
    status = '解析中…';
    notifyListeners();
    try {
      // 大段剪贴板文本在后台 isolate 解析，避免 UI 卡顿
      final rule = config.rule;
      final parsed = await Isolate.run(() => BookParser.parseText(text, rule, title: title));
      _applyParsed(parsed, path: '', addToShelf: false);
    } catch (e, st) {
      _fail('解析失败', e, st);
      return;
    }
    notifyListeners();
  }

  void _applyParsed(ParsedBook parsed, {required String path, required bool addToShelf}) {
    book = parsed;
    final savedOffset = config.positions[parsed.id] ?? 0;
    final start = parsed.sentenceIndexAt(savedOffset);

    BookEntry? entry = _firstOrNull(config.shelf, (e) => e.id == parsed.id);
    if (entry == null && addToShelf && !parsed.ephemeral) {
      entry = BookEntry(
        id: parsed.id,
        title: parsed.title,
        path: path,
        format: parsed.format,
        size: path.isEmpty ? parsed.totalChars : File(path).lengthSync(),
        totalChars: parsed.totalChars,
        charOffset: savedOffset,
        addedAt: DateTime.now().toIso8601String(),
        fingerprint: parsed.fingerprint,
      );
      config.shelf.insert(0, entry);
    } else if (entry != null) {
      entry.totalChars = parsed.totalChars;
      entry.fingerprint = parsed.fingerprint;
      entry.title = parsed.title;
      if (path.isNotEmpty) {
        entry.path = path;
        try {
          entry.size = File(path).lengthSync();
        } catch (_) {}
      }
    }
    _active = entry;

    final engineCfg = config.activeEngine;
    final tts = engineCfg == null ? null : EngineFactory.create(engineCfg);
    engine = tts;
    player.attachBook(
      parsed,
      startIndex: start,
      newEngine: tts,
      newVoice: engineCfg?.voice,
    );
    player.setSpeed(config.speed);
    player.setPrefetchDepth(config.prefetchDepth);
    player.setPoolSize(config.poolSize);
    player.setSentenceGap(config.sentenceGapMs);

    loading = false;
    status = '已打开 ${parsed.title}';
    lastError = '';
    config.lastBookId = parsed.id;
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void _fail(String message, Object e, StackTrace st) {
    loading = false;
    status = message;
    lastError = '$e';
    AppLogger.error(message, e, st);
    notifyListeners();
  }

  void _loadStatus(String message) {
    status = message;
    lastError = '';
    notifyListeners();
  }

  void closeBook() {
    if (_active != null) {
      flushPosition();
    }
    player.stop();
    book = null;
    _active = null;
    searchHits = const <SearchHit>[];
    searchQuery = '';
    searchCursor = -1;
    _lowerCache = null;
    _lowerBookId = null;
    status = '就绪';
    notifyListeners();
  }

  void forgetBook(String id) {
    config.shelf.removeWhere((e) => e.id == id);
    config.positions.remove(id);
    config.bookmarks.removeWhere((b) => b.bookId == id);
    if (book?.id == id) closeBook();
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void renameBook(String id, String title) {
    for (final entry in config.shelf) {
      if (entry.id == id) entry.title = title;
    }
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  // ── 引擎 / 音色 ────────────────────────────────────────

  Future<void> switchEngine(String id) async {
    config.activeEngineId = id;
    ConfigStore.instance.scheduleSave();
    final cfg = config.activeEngine;
    if (cfg == null) return;
    final tts = EngineFactory.create(cfg);
    engine = tts;
    _readyForVoice(cfg);
    player.setEngine(tts, preferredVoice: cfg.voice);
    notifyListeners();
  }

  /// 保证 Fish 引擎不会拿着"没有发音人"的空音色去请求
  void _readyForVoice(EngineConfig cfg) {
    if (cfg.voice.trim().isNotEmpty) return;
    if (cfg.kind == EngineKind.fish) {
      config.ensureDefaultVoices();
      final v = config.voicesOf(cfg.id);
      cfg.voice = v.isNotEmpty ? v.first.voiceId : defaultFishVoiceId;
    } else if (cfg.kind == EngineKind.microsoft) {
      cfg.voice = 'zh-CN-XiaoxiaoNeural';
    } else {
      cfg.voice = 'default';
    }
  }

  /// 音色提交一次到位：只重启一次播放
  void selectVoice(VoiceEntry entry) {
    final cfg = _firstOrNull(config.engines, (e) => e.id == entry.engineId);
    if (cfg == null) return;
    cfg.voice = entry.voiceId;
    ConfigStore.instance.scheduleSave();
    if (config.activeEngineId != entry.engineId) {
      config.activeEngineId = entry.engineId;
      final tts = EngineFactory.create(cfg);
      engine = tts;
      player.setEngine(tts, preferredVoice: entry.voiceId);
    } else {
      player.setVoice(entry.voiceId);
    }
    notifyListeners();
  }

  /// 直接按引擎 + 音色 ID 提交（内置音色没有 VoiceEntry）
  void selectVoiceId(String engineId, String voiceId) {
    final cfg = _firstOrNull(config.engines, (e) => e.id == engineId);
    if (cfg == null || voiceId.trim().isEmpty) return;
    cfg.voice = voiceId.trim();
    ConfigStore.instance.scheduleSave();
    if (config.activeEngineId != engineId) {
      config.activeEngineId = engineId;
      final tts = EngineFactory.create(cfg);
      engine = tts;
      player.setEngine(tts, preferredVoice: voiceId.trim());
    } else {
      player.setVoice(voiceId.trim());
    }
    notifyListeners();
  }

  void addVoice(String engineId, String name, String voiceId, {String note = ''}) {
    config.voices.add(VoiceEntry(
      id: md5Hex('${DateTime.now().microsecondsSinceEpoch}'),
      name: name.trim().isEmpty ? '未命名发音人' : name.trim(),
      engineId: engineId,
      voiceId: voiceId.trim(),
      note: note,
    ));
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void renameVoice(String voiceId, String name, {String? note}) {
    for (final v in config.voices) {
      if (v.id == voiceId) {
        v.name = name;
        if (note != null) v.note = note;
      }
    }
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void removeVoice(String voiceId) {
    config.voices.removeWhere((v) => v.id == voiceId);
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void setSpeed(double value) {
    config.speed = value;
    player.setSpeed(value);
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void setPoolSize(int value) {
    config.poolSize = value.clamp(1, 8).toInt();
    player.setPoolSize(config.poolSize);
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void setPrefetchDepth(int value) {
    config.prefetchDepth = value.clamp(3, 10).toInt();
    player.setPrefetchDepth(config.prefetchDepth);
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void setSentenceGap(int ms) {
    config.sentenceGapMs = ms.clamp(0, 2000).toInt();
    player.setSentenceGap(config.sentenceGapMs);
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void setColors({int? bg, int? fg, int? highlight}) {
    if (bg != null) config.bgColor = bg;
    if (fg != null) config.fgColor = fg;
    if (highlight != null) config.highlightColor = highlight;
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  /// 全局音质：64 kbps 省流量/省额度，128 kbps 音质更好
  void setBitrate(int value) {
    final v = value == 128 ? 128 : 64;
    config.bitrate = v;
    for (final e in config.engines) {
      e.bitrate = v;
    }
    final cfg = config.activeEngine;
    if (cfg != null) {
      engine = EngineFactory.create(cfg);
      player.setEngine(engine!, preferredVoice: cfg.voice);
    }
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void setTypography({double? fontSize, double? lineHeight, bool? autoCenter, bool? autoInvert}) {
    if (fontSize != null) config.fontSize = fontSize;
    if (lineHeight != null) config.lineHeight = lineHeight;
    if (autoCenter != null) config.autoCenter = autoCenter;
    if (autoInvert != null) config.autoInvertText = autoInvert;
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  // ── 断句规则 ───────────────────────────────────────────

  void applyRule(SentenceRule rule) {
    config.rule = rule;
    final currentOffset = player.charOffset;
    final parsed = book;
    if (parsed != null) {
      final updated = BookParser.resegment(parsed, rule);
      final start = updated.sentenceIndexAt(currentOffset);
      book = updated;
      player.attachBook(updated, startIndex: start);
      status = '断句规则已更新（${updated.totalChars} 字 / ${updated.sentences.length} 句）';
    }
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  // ── 书签 ───────────────────────────────────────────────

  void addBookmark({String note = ''}) {
    final parsed = book;
    if (parsed == null) return;
    config.bookmarks.insert(
      0,
      Bookmark(
        id: md5Hex('${DateTime.now().microsecondsSinceEpoch}'),
        bookId: parsed.id,
        bookTitle: parsed.title,
        charOffset: player.charOffset,
        sentenceIndex: player.index,
        note: note.trim().isEmpty
            ? parsed.sentences[player.index.clamp(0, parsed.sentences.length - 1).toInt()].text
            : note.trim(),
        createdAt: DateTime.now().toIso8601String(),
      ),
    );
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void removeBookmark(String id) {
    config.bookmarks.removeWhere((b) => b.id == id);
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  Future<void> openBookmark(Bookmark bookmark) async {
    if (book?.id != bookmark.bookId) {
      final entry = _firstOrNull(config.shelf, (e) => e.id == bookmark.bookId);
      if (entry == null) {
        _loadStatus('这本书已不在书架中');
        return;
      }
      await openShelf(entry);
    }
    final parsed = book;
    if (parsed == null) return;
    player.jumpTo(parsed.sentenceIndexAt(bookmark.charOffset));
  }

  // ── 搜索 ───────────────────────────────────────────────

  /// 全文小写版本按书缓存一次，避免每次按键都重建
  String _lowerOf(ParsedBook parsed) {
    if (_lowerBookId == parsed.id && _lowerCache != null) return _lowerCache!;
    _lowerBookId = parsed.id;
    _lowerCache = parsed.fullText.toLowerCase();
    return _lowerCache!;
  }

  int search(String query) {
    final parsed = book;
    searchQuery = query;
    if (parsed == null || query.trim().isEmpty) {
      searchHits = const <SearchHit>[];
      searchCursor = -1;
      notifyListeners();
      return 0;
    }
    final needle = query.toLowerCase();
    final lower = _lowerOf(parsed);
    final hits = <SearchHit>[];
    var start = 0;
    while (hits.length < 2000) {
      final idx = lower.indexOf(needle, start);
      if (idx < 0) break;
      final end = idx + needle.length;
      hits.add(SearchHit(
        start: idx,
        end: end,
        sentence: parsed.sentenceIndexAt(idx),
        preview: _previewAt(parsed, idx, end),
      ));
      start = idx + math.max(1, needle.length);
    }
    searchHits = hits;
    searchCursor = -1;
    notifyListeners();
    return hits.length;
  }

  String _previewAt(ParsedBook parsed, int start, int end) {
    final from = math.max(0, start - 12);
    final to = math.min(parsed.fullText.length, end + 12);
    return parsed.fullText.substring(from, to).replaceAll('\n', ' ');
  }

  /// 输入时只高亮不跳转；显式导航（回车/上下）才动播放位置
  bool gotoHit(int hitIndex, {bool autoplay = false}) {
    if (searchHits.isEmpty) return false;
    final i = hitIndex.clamp(0, searchHits.length - 1).toInt();
    searchCursor = i;
    final hit = searchHits[i];
    player.jumpTo(hit.sentence, autoplay: autoplay);
    notifyListeners();
    return true;
  }

  bool searchNext({bool autoplay = false}) {
    if (searchHits.isEmpty) return false;
    final next = searchCursor < 0 ? 0 : (searchCursor + 1) % searchHits.length;
    return gotoHit(next, autoplay: autoplay);
  }

  bool searchPrev({bool autoplay = false}) {
    if (searchHits.isEmpty) return false;
    final prev = searchCursor <= 0 ? searchHits.length - 1 : searchCursor - 1;
    return gotoHit(prev, autoplay: autoplay);
  }

  /// 距当前阅读位置最近的一条命中
  int nearestHitIndex() {
    if (searchHits.isEmpty) return -1;
    final offset = player.charOffset;
    var best = 0;
    var bestDelta = 1 << 62;
    for (var i = 0; i < searchHits.length; i++) {
      final delta = (searchHits[i].start - offset).abs();
      if (delta < bestDelta) {
        bestDelta = delta;
        best = i;
      }
    }
    return best;
  }

  // ── 导出 / 备份 ────────────────────────────────────────

  String exportFileName({
    required int fromIndex,
    required int toIndex,
    String? chapterLabel,
  }) {
    final parsed = book;
    if (parsed == null) return 'tts_export.mp3';
    final chapterIdx = parsed.chapterIndexAt(parsed.charOffsetOf(fromIndex));
    final label = chapterLabel ?? (chapterIdx < 0 ? null : parsed.chapters[chapterIdx].title);
    return Mp3Exporter.defaultFileName(
      bookTitle: parsed.title,
      fromIndex: fromIndex,
      toIndex: toIndex,
      chapterLabel: label,
      totalSentences: parsed.sentences.length,
    );
  }

  /// 导出可独立选择引擎 / 音色 / 语速，不劫持正在朗读的播放器
  Future<ExportReport> exportMp3({
    required String outputPath,
    required int fromIndex,
    required int toIndex,
    int concurrency = 4,
    TtsEngine? engineOverride,
    String? voiceOverride,
    double? speedOverride,
    void Function(int done, int total, double ratio)? onProgress,
    bool Function()? isCancelled,
    void Function(String message)? onLog,
  }) async {
    final parsed = book;
    final tts = engineOverride ?? engine;
    if (parsed == null || tts == null) throw Exception('还没有打开的书，或没有可用引擎');
    player.pausePrefetch();
    try {
      return await Mp3Exporter.export(
        book: parsed,
        engine: tts,
        voice: (voiceOverride ?? player.voice).trim(),
        speed: speedOverride ?? player.speed,
        outputPath: outputPath,
        startIndex: fromIndex,
        endIndex: toIndex,
        concurrency: concurrency,
        gate: player._gate,
        onProgress: onProgress,
        isCancelled: isCancelled,
        onLog: onLog,
      );
    } finally {
      player.resumePrefetch();
    }
  }

  Future<String> exportBackup() async {
    final stamp = fileStamp(DateTime.now());
    final file = File(p.join(AppPaths.configDir.path, 'backup_$stamp.json'));
    await file.writeAsString(BackupService.export(config), flush: true);
    return file.path;
  }

  Future<void> importBackup(String jsonText) async {
    final oldId = _active?.id;
    final restored = BackupService.import(jsonText);
    config = restored;
    ConfigStore.instance.config = restored;
    // 导入换了整份 shelf，必须按 id 从新书架重新绑定，否则进度写到旧对象上
    _active = oldId == null ? null : _firstOrNull(config.shelf, (e) => e.id == oldId);
    await ConfigStore.instance.saveNow();
    final cfg = config.activeEngine;
    if (cfg != null) {
      engine = EngineFactory.create(cfg);
      player.setEngine(engine!, preferredVoice: cfg.voice);
    }
    notifyListeners();
  }

  void clearBookCache() {
    final removed = BookCache.clear();
    status = '已清理 $removed 本解析缓存';
    notifyListeners();
  }

  int cacheBytes() => BookCache.totalBytes();

  void flushPosition() {
    player.flushProgress();
    unawaited(ConfigStore.instance.saveNow());
  }

  @override
  void dispose() {
    flushPosition();
    player.removeListener(_onPlayerChanged);
    unawaited(player.disposePlayer());
    ConfigStore.instance.scheduleSave();
    super.dispose();
  }
}
