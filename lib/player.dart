// ============================================================================
// player.dart —— 播放控制：音频管道（Windows 文件直出 / 其他平台内存+降级）
// 缓存 LRU、全局并发闸门、预读（仅播放时）、MP3 分段拼接导出、搜索定位
// 错误分类：TtsFailure.retryable=false 的确定性失败不重试、导出立即熔断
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
  String get _pipeBase => p.join(AppPaths.temp.path, 'pipe_$_id');
  String _ownFile = '';
  bool get started => _started;
  bool get usingFallback => _useFileFallback;

  Future<void> _ensureInit() async {
    if (_initialized) return;
    _initialized = true;
    final player = AudioPlayer(playerId: 'tts_$_id');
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

  /// Windows 上文件可能仍被播放器占用：删不掉的记下来，下次播放/停止时重试，
  /// 不再"删失败就永久残留在 temp 里"。
  static final List<String> _pendingDelete = <String>[];

  static void _retryPending() {
    if (_pendingDelete.isEmpty) return;
    final keep = <String>[];
    for (final path in _pendingDelete) {
      try {
        final f = File(path);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {
        keep.add(path);
      }
    }
    _pendingDelete
      ..clear()
      ..addAll(keep.length > 40 ? keep.sublist(keep.length - 40) : keep);
  }

  Future<void> _removeOwnFile() async {
    _retryPending();
    if (_ownFile.isEmpty) return;
    try {
      final f = File(_ownFile);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {
      if (!_pendingDelete.contains(_ownFile)) _pendingDelete.add(_ownFile);
    }
    _ownFile = '';
  }

  /// 播放一段字节，返回本次播放的代号（用于等待起播/结束）。
  /// Windows 上 BytesSource 的 playing 事件不稳，直接走文件管道（带 .mp3 后缀），
  /// 省掉 240ms 探测和偶发双起播；其他平台保留内存直出 + 文件降级。
  Future<int> playBytes(Uint8List bytes, {bool forceFile = false}) async {
    await _ensureInit();
    final player = _player!;
    final gen = ++_gen;
    _started = false;
    _state = PlayerState.stopped;
    try {
      if (Platform.isWindows || forceFile || _useFileFallback) {
        await _playFromFile(player, bytes, gen);
      } else {
        await player.play(BytesSource(bytes), volume: 1.0);
        await Future<void>.delayed(const Duration(milliseconds: 240));
        if (_state != PlayerState.playing && gen == _gen && !_started) {
          AppLogger.debug('BytesSource 未起播，切换文件管道[$label]');
          _useFileFallback = true;
          await _playFromFile(player, bytes, gen);
        }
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
    _ownFile = '${_pipeBase}_$gen.mp3';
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
  /// 确定性失败（非 MP3 / 欠费 / 配置错）立即熔断，不再把整章合成完白烧额度；
  /// 可重试错误（网络 / 429 / 5xx）才重试。导出与播放共享同一个并发闸门。
  /// stopOnFailure=true 时任何一句最终失败都中止整次导出，不产出缺句音频。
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
    bool stopOnFailure = false,
    Semaphore? gate,
    void Function(int done, int total, double ratio)? onProgress,
    bool Function()? isCancelled,
    void Function(String message)? onLog,
  }) async {
    final from = startIndex.clamp(0, math.max(0, book.sentences.length - 1)).toInt();
    final to = endIndex.clamp(from, book.sentences.length - 1).toInt();
    final total = to - from + 1;
    final watch = Stopwatch()..start();
    final tmpDir = Directory(p.join(AppPaths.temp.path, 'export_${DateTime.now().microsecondsSinceEpoch}'));
    await tmpDir.create(recursive: true);
    final ok = List<bool>.filled(total, false);
    final sizes = List<int>.filled(total, 0);
    var done = 0;
    var failed = 0;
    var cursor = 0;
    var abort = false;
    var abortMessage = '';
    final failedIndexes = <int>[];
    final workers = math.min(concurrency.clamp(1, 16), math.max(1, total));
    bool cancelledNow() => isCancelled?.call() ?? false;

    Future<void> runWorker() async {
      while (true) {
        if (abort || cancelledNow()) return;
        final slot = cursor++;
        if (slot >= total) return;
        final index = from + slot;
        Uint8List? data;
        for (var attempt = 1; attempt <= retries; attempt++) {
          if (abort || cancelledNow()) return;
          try {
            // 闸门可取消：排队中点取消能立刻退出，不再卡在 acquire 上
            if (gate != null) {
              final got = await gate.acquire(isCancelled: () => abort || cancelledNow());
              if (!got) return;
            }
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
            if (raw.isEmpty) throw TtsFailure('引擎返回空音频');
            final head = raw.length >= 4 ? String.fromCharCodes(raw.take(4)) : '';
            if (head == 'RIFF' || head == 'OggS' || head.startsWith('fLaC')) {
              // 格式错是确定性的：立即熔断，后续句子一句都不再合成
              abort = true;
              abortMessage = '当前引擎输出的是 $head 等非 MP3 数据，无法合并成单个 MP3。请把引擎输出格式改为 mp3。';
              onLog?.call(abortMessage);
              return;
            }
            final stripped = stripXingInfo(stripId3Tags(raw));
            if (stripped.length < 4) throw TtsFailure('音频数据异常（${stripped.length} 字节）');
            data = stripped;
            break;
          } catch (e) {
            final fatal = e is TtsFailure && !e.retryable;
            if (fatal) {
              onLog?.call('第 ${index + 1} 句失败（不可重试）：$e');
              if (stopOnFailure) {
                abort = true;
                abortMessage = '第 ${index + 1} 句合成失败，已按「立即停止」中止：$e';
                return;
              }
              break;
            }
            if (attempt >= retries) {
              onLog?.call('第 ${index + 1} 句连续 $retries 次失败：$e');
              if (stopOnFailure) {
                abort = true;
                abortMessage = '第 ${index + 1} 句连续 $retries 次失败，已按「立即停止」中止：$e';
                return;
              }
            } else {
              onLog?.call('第 ${index + 1} 句第 $attempt 次失败，稍后重试：$e');
              await Future<void>.delayed(Duration(milliseconds: 350 * attempt));
            }
          }
        }
        if (abort || cancelledNow()) return;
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
      failedIndexes.sort();
      if (abort) throw Exception(abortMessage);
      if (cancelledNow()) {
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
      final okCount = ok.where((e) => e).length;
      if (okCount == 0) {
        throw Exception('全部 $total 句合成失败，未生成文件');
      }
      final target = File(outputPath);
      await target.parent.create(recursive: true);
      var bytesWritten = 0;
      var written = 0;
      var mergeCancelled = false;
      final sink = target.openWrite();
      try {
        for (var slot = 0; slot < total; slot++) {
          // 合并阶段也能取消：长书合并要几十秒，不能点了取消还继续写盘
          if (cancelledNow()) {
            mergeCancelled = true;
            break;
          }
          if (!ok[slot]) continue;
          final chunk = File(p.join(tmpDir.path, '${(slot + 1).toString().padLeft(6, '0')}.mp3'));
          if (!await chunk.exists()) continue;
          await sink.addStream(chunk.openRead());
          bytesWritten += sizes[slot];
          written++;
        }
        await sink.flush();
        await sink.close();
      } catch (e) {
        // 合并中途失败必须删掉半成品，否则用户拿到的是"看起来成功、实际截断"的 MP3
        try {
          await sink.close();
        } catch (_) {}
        try {
          if (await target.exists()) await target.delete();
        } catch (_) {}
        onLog?.call('合并失败，已删除半成品文件：$e');
        rethrow;
      }
      if (mergeCancelled) {
        try {
          if (await target.exists()) await target.delete();
        } catch (_) {}
        onLog?.call('合并阶段被取消，已删除半成品文件');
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
      if (written == 0) {
        try {
          if (await target.exists()) await target.delete();
        } catch (_) {}
        throw Exception('没有可合并的音频，未生成文件');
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
    if (start == 0 && end == data.length) return data;
    return Uint8List.sublistView(data, start, end);
  }

  /// 去掉首帧 Xing/Info（LAME 标签帧）：逐片拼接时首片头声明的时长只是一句的，
  /// 会让播放器总时长 / seek 错乱。解析失败就原样返回，绝不冒险截断音频。
  static Uint8List stripXingInfo(Uint8List data) {
    if (data.length < 8) return data;
    var i = 0;
    while (i + 4 <= data.length) {
      if (data[i] == 0xFF && (data[i + 1] & 0xE0) == 0xE0) break;
      i++;
    }
    if (i + 4 > data.length) return data;
    final b1 = data[i + 1];
    final b2 = data[i + 2];
    final versionBits = (b1 >> 3) & 0x03; // 00=MPEG2.5 10=MPEG2 11=MPEG1
    final layerBits = (b1 >> 1) & 0x03; // 01=Layer3
    if (layerBits != 0x01 || versionBits == 0x01) return data;
    final bitrateIndex = (b2 >> 4) & 0x0F;
    final sampleIndex = (b2 >> 2) & 0x03;
    final padding = (b2 >> 1) & 0x01;
    if (bitrateIndex == 0 || bitrateIndex == 0x0F || sampleIndex == 0x03) return data;
    const v1Bitrates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320];
    const v2Bitrates = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160];
    const v1Samples = [44100, 48000, 32000];
    const v2Samples = [22050, 24000, 16000];
    final isV1 = versionBits == 0x03;
    final bitrate = (isV1 ? v1Bitrates : v2Bitrates)[bitrateIndex] * 1000;
    var sampleRate = (isV1 ? v1Samples : v2Samples)[sampleIndex];
    if (versionBits == 0x00) sampleRate ~/= 2;
    if (bitrate <= 0 || sampleRate <= 0) return data;
    final mono = ((data[i + 3] >> 6) & 0x03) == 0x03;
    final sideInfo = isV1 ? (mono ? 17 : 32) : (mono ? 9 : 17);
    final tagOffset = i + 4 + sideInfo;
    if (tagOffset + 4 > data.length) return data;
    final tag = String.fromCharCodes(data.sublist(tagOffset, tagOffset + 4));
    if (tag != 'Xing' && tag != 'Info') return data;
    final frameLen = isV1 ? (144 * bitrate ~/ sampleRate) + padding : (72 * bitrate ~/ sampleRate) + padding;
    if (frameLen <= 0 || i + frameLen > data.length) return data;
    return Uint8List.sublistView(data, i + frameLen);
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
  bool _prefetchBlocked = false;
  Semaphore _gate = Semaphore(4);
  int prefetchDepth = 4;
  int sentenceGapMs = 200;
  int bufferedAhead = 0;
  String speechState = '就绪';
  DateTime? _sleepUntil;
  bool _sleepEndOfChapter = false;
  Timer? _sleepTimer;
  Timer? _notifyTimer;
  Timer? _jumpTimer;
  String? _pendingError;

  /// 导出与播放共享同一个并发闸门，避免边听边导出时请求量翻倍触发限流
  Semaphore get gate => _gate;
  int get total => book?.sentences.length ?? 0;
  String get current => index < total ? (book?.sentences[index].text ?? '') : '';
  bool get playing => _active;
  bool get paused => _paused;
  String get error => _error;
  bool get hasBook => book != null && total > 0;
  bool get usingFileFallback => _sink.usingFallback;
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
    _jumpTimer?.cancel();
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
    // 不再开书即预读：付费引擎下"只是翻翻"也会烧额度，改为播放时才预读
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
    // 旧闸门不强行销毁：仍在跑的请求会把名额还回旧闸门（调用处已用局部变量捕获），
    // 旧闸门自然排空后被回收，新请求走新闸门。
    _gate = Semaphore(math.max(2, prefetchDepth));
    _notify();
  }

  void setSentenceGap(int ms) {
    sentenceGapMs = ms.clamp(0, 2000).toInt();
    _notify();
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
    _jumpTimer?.cancel();
    _active = true;
    _paused = false;
    _error = '';
    // 用户修好配置 / 充值后点重试，必须解除上一次确定性失败造成的预读阻塞
    _prefetchBlocked = false;
    speechState = '合成中';
    final sid = ++_session;
    _notify();
    unawaited(_prefetchNear(index + 1));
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
    _jumpTimer?.cancel();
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
    _jumpTimer?.cancel();
    _gate.abortWaiting();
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

  /// 跳转不再粗暴停播：正在朗读时从目标句继续播；没在播才只移动位置。
  /// 连续点大纲 / 搜索结果 / 拖进度条时做 160ms 防抖：位置立刻更新，
  /// 但只让最后一次真正发起合成，避免一路点过去每句都计费。
  void jumpTo(int target, {bool autoplay = true}) {
    if (total == 0) return;
    final t = target.clamp(0, total - 1).toInt();
    index = t;
    _paused = false;
    _error = '';
    _notify();
    _savePositionSoon();
    _jumpTimer?.cancel();
    if (autoplay || _active) {
      speechState = '定位中';
      _notify();
      _jumpTimer = Timer(const Duration(milliseconds: 160), () {
        if (total == 0) return;
        play(from: index);
      });
    } else {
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
      if (bytes == null && _prefetching.contains(key)) {
        // 预读已经在合成同一句：等它落地，别重复请求（重复请求就是重复计费）
        for (var waited = 0; waited < 60; waited++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (sid != _session) return;
          bytes = _cache[key];
          if (bytes != null || !_prefetching.contains(key)) break;
        }
      }
      if (bytes == null) {
        speechState = '合成中';
        _notifyThrottled();
        var synthAttempt = 0;
        while (true) {
          try {
            // 局部捕获闸门：中途改预读句数会换闸门对象，名额必须还回同一个
            final gate = _gate;
            final got = await gate.acquire(isCancelled: () => sid != _session || !_active);
            if (!got) return;
            try {
              bytes = await engine!.synthesize(text: sentence.text, voice: voice, speed: speed);
            } finally {
              gate.release();
            }
            if (sid != _session) return;
            _put(key, bytes);
            break;
          } catch (e, st) {
            if (sid != _session) return;
            final retryable = e is TtsFailure ? e.retryable : true;
            if (retryable && synthAttempt == 0) {
              // 网络 / 限流：自动重试一次再停
              synthAttempt++;
              AppLogger.debug('合成失败，自动重试一次', '$e');
              await Future<void>.delayed(const Duration(milliseconds: 600));
              if (sid != _session) return;
              continue;
            }
            _error = '$e';
            // 隐私：日志只记句号与长度，不落任何正文内容
            AppLogger.error('合成失败（第 ${index + 1}/$total 句，${sentence.text.length} 字）', e, st);
            speechState = '出错';
            _active = false;
            _notify();
            return;
          }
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
      if (!started) {
        AppLogger.debug('起播超时，改用文件管道重试');
        gen = await _sink.playBytes(bytes, forceFile: true);
        started = await _sink.waitStarted(gen, timeoutMs: 1800);
      }
      if (!started) {
        if (sid != _session) return;
        _error = '音频起播失败';
        AppLogger.error('音频起播失败', '句 ${index + 1}/$total');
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

  /// md5 抗碰撞 + 引擎配置指纹：两个同类型但 URL / 模型 / 码率不同的引擎，
  /// 绝不会命中彼此的音频（旧版只用 runtimeType）。
  String _key(String text, String voice, double speed) {
    final engineTag = engine?.signature ?? 'none';
    return md5Hex('$engineTag|$voice|${speed.toStringAsFixed(2)}|${text.length}|$text');
  }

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
    _prefetchBlocked = false;
  }

  Future<void> _prefetchNear(int center) async {
    if (book == null || engine == null || !_active || _prefetchBlocked) return;
    final targets = <int>[];
    for (var i = center; i < math.min(total, center + prefetchDepth); i++) {
      final k = _key(book!.sentences[i].text, voice, speed);
      if (_cache.containsKey(k) || _prefetching.contains(k)) continue;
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
      final gate = _gate;
      final got = await gate.acquire(isCancelled: () => epoch != _epoch || !_active);
      if (!got) return;
      try {
        final bytes = await engine!.synthesize(text: text, voice: voiceSnapshot, speed: speedSnapshot);
        if (epoch == _epoch && voiceSnapshot == voice && speedSnapshot == speed) {
          _put(key, bytes);
          AppLogger.debug('预读完成 ${i + 1}/$total ${formatFileSize(bytes.length)}');
        }
      } finally {
        gate.release();
      }
    } catch (e) {
      if (e is TtsFailure && !e.retryable) {
        // 欠费 / 配置错：继续预读只会反复失败，暂停预读等用户处理（点播放/重试会解除）
        _prefetchBlocked = true;
        AppLogger.debug('预读遇到确定性失败，暂停预读', '$e');
      } else {
        AppLogger.debug('预读失败 ${i + 1}', '$e');
      }
    } finally {
      _prefetching.remove(key);
      _notifyThrottled();
    }
  }

  // ── 试听 ───────────────────────────────────────────────
  /// 试听时暂停主播放，避免两个声音叠着放；结束后恢复
  Future<String> previewVoice({
    required TtsEngine engine,
    required String voice,
    required double speed,
  }) async {
    _previewSink ??= AudioSink('preview');
    final watch = Stopwatch()..start();
    final wasPlaying = _active && !_paused;
    if (wasPlaying) unawaited(_sink.pause());
    try {
      await _previewSink!.stop();
      final bytes = await engine.synthesize(text: '你好，这是当前发音人的试听效果。', voice: voice, speed: speed);
      final gen = await _previewSink!.playBytes(bytes);
      final started = await _previewSink!.waitStarted(gen, timeoutMs: 1500);
      if (started) {
        await _previewSink!.waitFinished(gen, isInterrupted: () => false, timeoutMs: 15000);
      }
      watch.stop();
      if (!started) return '试听合成成功，但音频没能起播（${watch.elapsedMilliseconds}ms）';
      return '试听成功 ${watch.elapsedMilliseconds}ms ${formatFileSize(bytes.length)}';
    } catch (e) {
      watch.stop();
      return '试听失败：$e';
    } finally {
      if (wasPlaying && _active && !_paused) unawaited(_sink.resume());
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
    _jumpTimer?.cancel();
    _gate.abortWaiting();
    _notifyTimer?.cancel();
    _saveTimer?.cancel();
    await _sink.dispose();
    await _previewSink?.dispose();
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
  List<Bookmark> get currentBookmarks => book == null ? <Bookmark>[] : config.bookmarksOf(book!.id);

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
  Future<void> openShelf(BookEntry entry) async {
    if (entry.path.isEmpty) {
      _loadStatus('该条目没有源文件，无法重新打开');
      return;
    }
    await openPath(entry.path, addToShelf: false);
  }

  /// 直接读取真实路径的源文件，不复制图书本体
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
      final rule = config.rule;
      // 大文本解析挪进 isolate，不卡 UI
      final parsed = await Isolate.run(() => BookParser.parseText(text, rule, title: title));
      _applyParsed(parsed, path: '', addToShelf: false);
    } catch (e, st) {
      _fail('解析失败', e, st);
      return;
    }
    notifyListeners();
  }

  /// 文件可能在解析后被移动 / 删除：读大小失败不能把整次打开搞崩
  int _fileSize(String path) {
    try {
      return File(path).lengthSync();
    } catch (_) {
      return 0;
    }
  }

  /// 多选 / 拖拽多本：只解析并加入书架，不逐本切换当前书。
  /// 避免"选了 5 本，最后只看到第 5 本"，也避免反复重建播放器与重复预读。
  Future<int> addFiles(List<String> paths) async {
    if (paths.isEmpty) return 0;
    loading = true;
    var okCount = 0;
    var failCount = 0;
    try {
      for (var i = 0; i < paths.length; i++) {
        status = '批量加入 ${i + 1}/${paths.length}…';
        notifyListeners();
        try {
          final parsed = await BookParser.parseFile(paths[i], config.rule);
          final exist = _firstOrNull(config.shelf, (e) => e.id == parsed.id);
          if (exist == null) {
            config.shelf.insert(
              0,
              BookEntry(
                id: parsed.id,
                title: parsed.title,
                path: paths[i],
                format: parsed.format,
                size: _fileSize(paths[i]),
                totalChars: parsed.totalChars,
                charOffset: config.positions[parsed.id] ?? 0,
                addedAt: DateTime.now().toIso8601String(),
                fingerprint: parsed.fingerprint,
              ),
            );
          } else {
            exist
              ..path = paths[i]
              ..title = parsed.title
              ..totalChars = parsed.totalChars
              ..fingerprint = parsed.fingerprint
              ..size = _fileSize(paths[i]);
          }
          okCount++;
        } catch (e, st) {
          failCount++;
          AppLogger.error('批量加入失败：${paths[i]}', e, st);
        }
      }
    } finally {
      loading = false;
    }
    status = failCount == 0 ? '已加入 $okCount 本到书架' : '加入 $okCount 本，失败 $failCount 本（详见日志）';
    lastError = '';
    ConfigStore.instance.scheduleSave();
    notifyListeners();
    return okCount;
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
        size: path.isEmpty ? parsed.totalChars : _fileSize(path),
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
        entry.size = _fileSize(path);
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
    player.setSentenceGap(config.sentenceGapMs);
    loading = false;
    status = '已打开 ${parsed.title}';
    lastError = '';
    config.lastBookId = parsed.id;
    // 重开/重断句后书签位置按 charOffset 重算，列表里的"第 N 句"不会错位
    reindexBookmarks(parsed);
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

  // ── 引擎 / 音色 / 音质 ────────────────────────────────────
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

  /// 音质切换：默认 64kbps，可选 128kbps；改的是当前引擎的码率
  void setAudioBitrate(int value) {
    final cfg = config.activeEngine;
    if (cfg == null) return;
    final v = normalizeBitrate(value);
    if (cfg.bitrate == v) return;
    cfg.bitrate = v;
    ConfigStore.instance.scheduleSave();
    final tts = EngineFactory.create(cfg);
    engine = tts;
    player.setEngine(tts, preferredVoice: cfg.voice);
    notifyListeners();
  }

  /// 保证 Fish 引擎不会拿着"没有发音人"的空音色去请求
  void _readyForVoice(EngineConfig cfg) {
    if (cfg.voice.trim().isNotEmpty) return;
    if (cfg.kind == EngineKind.fish) {
      VoiceStore.ensureDefaults(config);
      final v = config.voicesOf(cfg.id);
      cfg.voice = v.isNotEmpty ? v.first.voiceId : defaultFishVoiceId;
    } else if (cfg.kind == EngineKind.microsoft) {
      cfg.voice = 'zh-CN-XiaoxiaoNeural';
    } else {
      cfg.voice = 'default';
    }
  }

  /// 主界面显示发音人「名称」而不是 ID：
  /// 本引擎专属条目 → 通用条目 → 微软内置音色表 → 最后才退回原始 ID
  String voiceDisplayName(String voiceId) {
    final id = voiceId.trim();
    if (id.isEmpty) return '音色';
    final engineId = config.activeEngineId;
    VoiceEntry? scoped;
    VoiceEntry? universal;
    for (final v in config.voices) {
      if (v.voiceId != id) continue;
      if (v.scope == engineId) {
        scoped ??= v;
      } else if (v.universal) {
        universal ??= v;
      }
    }
    final hit = scoped ?? universal;
    if (hit != null && hit.name.trim().isNotEmpty) return hit.name.trim();
    for (final m in defaultMsVoices46) {
      if (m.shortName == id) return '${m.tag}·${m.gender == 'Female' ? '女' : '男'}';
    }
    return id;
  }

  /// 选发音人：通用发音人跟随当前引擎，专属发音人自动切到它所属的引擎
  void selectVoice(VoiceEntry entry) {
    final targetId = entry.universal ? config.activeEngineId : entry.scope;
    final cfg = _firstOrNull(config.engines, (e) => e.id == targetId) ?? config.activeEngine;
    if (cfg == null) return;
    cfg.voice = entry.voiceId;
    ConfigStore.instance.scheduleSave();
    if (config.activeEngineId != cfg.id) {
      config.activeEngineId = cfg.id;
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

  /// 新增发音人；返回 null 表示成功，否则是给用户看的错误提示
  String? addVoice({
    required String scope,
    required String name,
    required String voiceId,
    String note = '',
    List<String> tags = const <String>[],
    VoiceKind kind = VoiceKind.custom,
  }) {
    final err = VoiceStore.add(
      config,
      scope: scope,
      name: name,
      voiceId: voiceId,
      note: note,
      tags: tags,
      kind: kind,
    );
    if (err != null) return err;
    ConfigStore.instance.scheduleSave();
    notifyListeners();
    return null;
  }

  /// 编辑发音人（改名 / 改音色 / 改作用域 / 备注 / 收藏）
  String? updateVoice(
    String id, {
    String? name,
    String? voiceId,
    String? scope,
    String? note,
    List<String>? tags,
    bool? favorite,
  }) {
    final err = VoiceStore.update(
      config,
      id,
      name: name,
      voiceId: voiceId,
      scope: scope,
      note: note,
      tags: tags,
      favorite: favorite,
    );
    if (err != null) return err;
    ConfigStore.instance.scheduleSave();
    notifyListeners();
    return null;
  }

  void toggleVoiceFavorite(String id) {
    final v = _firstOrNull(config.voices, (e) => e.id == id);
    if (v == null) return;
    v.favorite = !v.favorite;
    v.updatedAt = DateTime.now().toIso8601String();
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  /// 删除发音人：若正被某个引擎使用，自动回退到该引擎默认音色
  void removeVoice(String id) {
    final removed = VoiceStore.remove(config, id);
    if (removed == null) return;
    for (final e in config.engines) {
      if (e.voice != removed.voiceId) continue;
      if (config.hasVoiceValue(e.id, e.voice)) continue;
      e.voice = '';
      _readyForVoice(e);
    }
    final cfg = config.activeEngine;
    if (cfg != null && cfg.voice != player.voice) player.setVoice(cfg.voice);
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  /// 删除引擎：级联处理它专属的发音人，避免留下孤儿数据
  void removeEngine(String engineId) {
    config.engines.removeWhere((e) => e.id == engineId);
    VoiceStore.pruneEngine(config, engineId);
    if (config.activeEngineId == engineId) {
      config.activeEngineId = config.engines.isEmpty ? '' : config.engines.first.id;
    }
    ConfigStore.instance.scheduleSave();
    if (config.activeEngineId.isNotEmpty) unawaited(switchEngine(config.activeEngineId));
    notifyListeners();
  }

  void setSpeed(double value) {
    config.speed = value;
    player.setSpeed(value);
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  /// poolSize 现在只作为导出并发默认值，不再和播放预读闸门打架
  void setPoolSize(int value) {
    config.poolSize = value.clamp(1, 16).toInt();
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

  void setTypography({double? fontSize, double? lineHeight, bool? autoCenter, bool? autoInvert}) {
    if (fontSize != null) config.fontSize = fontSize;
    if (lineHeight != null) config.lineHeight = lineHeight;
    if (autoCenter != null) config.autoCenter = autoCenter;
    if (autoInvert != null) config.autoInvertText = autoInvert;
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  /// 侧栏展开状态持久化
  void setSidebarOpen(bool value) {
    config.keepSidebarDocked = value;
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
      reindexBookmarks(updated);
      player.attachBook(updated, startIndex: start);
      // 新规则的断句结果落缓存：下次打开同一本书直接命中，不再重解析源文件
      if (!updated.ephemeral) unawaited(BookCache.save(updated));
      status = '断句规则已更新（${updated.totalChars} 字 / ${updated.sentences.length} 句）';
    }
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  // ── 书签 ───────────────────────────────────────────────
  /// 新建书签：自动记录章节 / 进度 / 原句 / 当时的引擎音色；
  /// 同一句且双方都没写备注时不重复插入，直接返回已有那条
  (Bookmark, bool) addBookmark({String title = '', String note = '', String tag = '', int color = 0}) {
    final parsed = book;
    if (parsed == null) return (Bookmark(id: '', bookId: '', bookTitle: '', charOffset: 0), false);
    final offset = player.charOffset;
    final idx = parsed.sentenceIndexAt(offset);
    if (note.trim().isEmpty && title.trim().isEmpty) {
      final dup = _firstOrNull(
        config.bookmarks,
        (b) => b.bookId == parsed.id && b.sentenceIndex == idx,
      );
      if (dup != null) return (dup, false);
    }
    final chIdx = parsed.chapterIndexAt(offset);
    final chTitle = chIdx >= 0 ? parsed.chapters[chIdx].title : '';
    final percent =
        parsed.totalChars == 0 ? 0.0 : (offset / parsed.totalChars).clamp(0.0, 1.0).toDouble();
    final snippet = parsed.sentences.isEmpty
        ? ''
        : parsed.sentences[idx.clamp(0, parsed.sentences.length - 1).toInt()].text;
    final now = DateTime.now().toIso8601String();
    final cfg = config.activeEngine;
    final b = Bookmark(
      id: md5Hex('bm|${DateTime.now().microsecondsSinceEpoch}'),
      bookId: parsed.id,
      bookTitle: parsed.title,
      title: title.trim(),
      note: note.trim(),
      snippet: snippet.length > 160 ? '${snippet.substring(0, 160)}…' : snippet,
      charOffset: offset,
      sentenceIndex: idx,
      chapterTitle: chTitle,
      chapterIndex: chIdx,
      percent: percent,
      createdAt: now,
      updatedAt: now,
      tag: tag.trim(),
      color: color,
      engineId: cfg?.id ?? '',
      voiceId: player.voice,
      speed: player.speed,
    );
    config.bookmarks.insert(0, b);
    ConfigStore.instance.scheduleSave();
    notifyListeners();
    return (b, true);
  }

  /// 编辑书签：标题 / 备注 / 标签 / 颜色 / 置顶。
  /// 传 null 表示"这次不改这个字段"，调用方据此避免用空值覆盖已有内容。
  void updateBookmark(
    String id, {
    String? title,
    String? note,
    String? tag,
    int? color,
    bool? pinned,
  }) {
    final b = _firstOrNull(config.bookmarks, (x) => x.id == id);
    if (b == null) return;
    if (title != null) b.title = title.trim();
    if (note != null) b.note = note.trim();
    if (tag != null) b.tag = tag.trim();
    if (color != null) b.color = color;
    if (pinned != null) b.pinned = pinned;
    b.updatedAt = DateTime.now().toIso8601String();
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  void removeBookmark(String id) {
    config.bookmarks.removeWhere((b) => b.id == id);
    ConfigStore.instance.scheduleSave();
    notifyListeners();
  }

  /// 重断句 / 重开文件后，用 charOffset 重算所有书签的句号与章节，避免列表错位
  void reindexBookmarks(ParsedBook parsed) {
    var changed = false;
    for (final b in config.bookmarks.where((b) => b.bookId == parsed.id)) {
      final idx = parsed.sentenceIndexAt(b.charOffset);
      final chIdx = parsed.chapterIndexAt(b.charOffset);
      if (b.sentenceIndex != idx) {
        b.sentenceIndex = idx;
        changed = true;
      }
      if (b.chapterIndex != chIdx) {
        b.chapterIndex = chIdx;
        b.chapterTitle = chIdx >= 0 ? parsed.chapters[chIdx].title : '';
        changed = true;
      }
      final pct = parsed.totalChars == 0
          ? 0.0
          : (b.charOffset / parsed.totalChars).clamp(0.0, 1.0).toDouble();
      if ((b.percent - pct).abs() > 0.0001) {
        b.percent = pct;
        changed = true;
      }
    }
    if (changed) ConfigStore.instance.scheduleSave();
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

  /// 全部书签（按书分组页面用）
  List<Bookmark> get allBookmarks {
    final list = List<Bookmark>.from(config.bookmarks);
    list.sort((a, b) {
      if (a.bookId != b.bookId) return a.bookTitle.compareTo(b.bookTitle);
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return b.createdAt.compareTo(a.createdAt);
    });
    return list;
  }

  // ── 搜索 ───────────────────────────────────────────────
  /// 全文小写版本按书缓存一次，避免每次按键都重建（仅中小书；超大书走分块扫描）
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
    final hits = <SearchHit>[];
    final text = parsed.fullText;
    void addHit(int gs, int ge) {
      if (ge > text.length) return;
      hits.add(SearchHit(
        start: gs,
        end: ge,
        sentence: parsed.sentenceIndexAt(gs),
        preview: _previewAt(parsed, gs, ge),
      ));
    }

    if (text.length > 1500000) {
      // 超大书不再常驻一份全文小写副本（内存直接翻倍），改分块扫描；
      // 块间重叠 needle.length-1，避免漏掉跨块命中，并按起点去重。
      const chunk = 262144;
      final overlap = math.min(chunk ~/ 2, math.max(1, needle.length - 1));
      var base = 0;
      while (base < text.length && hits.length < 2000) {
        final end = math.min(text.length, base + chunk);
        final lower = text.substring(base, end).toLowerCase();
        var start = 0;
        while (hits.length < 2000) {
          final idx = lower.indexOf(needle, start);
          if (idx < 0) break;
          final gs = base + idx;
          start = idx + math.max(1, needle.length);
          if (hits.isNotEmpty && gs <= hits.last.start) continue;
          addHit(gs, gs + needle.length);
        }
        if (end >= text.length) break;
        base = end - overlap;
      }
    } else {
      final lower = _lowerOf(parsed);
      var start = 0;
      while (hits.length < 2000) {
        final idx = lower.indexOf(needle, start);
        if (idx < 0) break;
        addHit(idx, idx + needle.length);
        start = idx + math.max(1, needle.length);
      }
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

  /// 输入时只高亮不跳转；显式导航（回车/上下）才动播放位置。
  /// 正在朗读时定位不会停播（jumpTo 内部处理）。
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

  /// 导出可独立选择引擎 / 音色 / 语速，不劫持正在朗读的播放器；
  /// 与播放共享并发闸门，避免边听边导出时限流。
  Future<ExportReport> exportMp3({
    required String outputPath,
    required int fromIndex,
    required int toIndex,
    int concurrency = 4,
    bool stopOnFailure = false,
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
    return Mp3Exporter.export(
      book: parsed,
      engine: tts,
      voice: (voiceOverride ?? player.voice).trim(),
      speed: speedOverride ?? player.speed,
      outputPath: outputPath,
      startIndex: fromIndex,
      endIndex: toIndex,
      concurrency: concurrency,
      stopOnFailure: stopOnFailure,
      gate: player.gate,
      onProgress: onProgress,
      isCancelled: isCancelled,
      onLog: onLog,
    );
  }

  /// includeSecrets=false 时导出「不含密钥」的备份，可安全分享给别人
  Future<String> exportBackup({bool includeSecrets = true}) async {
    final stamp = fileStamp(DateTime.now());
    final name = includeSecrets ? 'backup_$stamp.json' : 'backup_${stamp}_safe.json';
    final file = File(p.join(AppPaths.configDir.path, name));
    await file.writeAsString(
      BackupService.export(config, includeSecrets: includeSecrets),
      flush: true,
    );
    return file.path;
  }

  Future<void> importBackup(String jsonText) async {
    final restored = BackupService.import(jsonText);
    config = restored;
    ConfigStore.instance.config = restored;
    await ConfigStore.instance.saveNow();
    final cfg = config.activeEngine;
    if (cfg != null) {
      engine = EngineFactory.create(cfg);
      player.setEngine(engine!, preferredVoice: cfg.voice);
    }
    player.setSpeed(config.speed);
    player.setPrefetchDepth(config.prefetchDepth);
    player.setSentenceGap(config.sentenceGapMs);
    // 重新绑定当前书的书架条目：否则进度会写进旧 config 的孤儿对象，书架进度条不刷新
    final currentBook = book;
    if (currentBook != null) {
      _active = _firstOrNull(config.shelf, (e) => e.id == currentBook.id);
      final savedOffset = config.positions[currentBook.id];
      if (savedOffset != null) {
        player.jumpTo(currentBook.sentenceIndexAt(savedOffset), autoplay: false);
      }
    }
    _lowerCache = null;
    _lowerBookId = null;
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
