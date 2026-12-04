// ============================================================================
// player.dart —— 播控层：代际隔离播放循环 / 预读去重 / 双缓冲降级 / 批量导出
// ============================================================================

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'core.dart';
import 'engine.dart';
import 'parser.dart';

// ────────────────────────────── 音频出口 ──────────────────────────────

class AudioSink {
  final AudioPlayer _player = AudioPlayer();
  bool _memoryOk = true;
  bool _initialized = false;
  int _slot = 0;
  PlayerState _state = PlayerState.stopped;
  StreamSubscription<PlayerState>? _sub;

  Future<void> _ensureInit() async {
    if (_initialized) return;
    _initialized = true;
    await _player.setReleaseMode(ReleaseMode.stop);
    _sub = _player.onPlayerStateChanged.listen((s) => _state = s);
  }

  PlayerState get state => _state;

  /// 优先内存播放（MemoryAudioSource 语义），失败后永久降级到双缓冲临时文件
  Future<void> playBytes(Uint8List bytes) async {
    await _ensureInit();
    if (Platform.isWindows) _memoryOk = false;
    if (_memoryOk) {
      try {
        await _player.play(BytesSource(bytes));
        if (await _waitStarted(const Duration(milliseconds: 1500))) return;
        // 播放器接受了字节流却没有真正起播（部分 Windows 解码后端会静默失败）：降级到文件
        _memoryOk = false;
        AppLogger.info('内存播放未起播，降级为临时文件双缓冲', '');
      } catch (e) {
        _memoryOk = false;
        AppLogger.info('内存播放不可用，降级为临时文件双缓冲', '$e');
      }
    }
    final slot = _slot;
    _slot = _slot == 0 ? 1 : 0;
    final file = File(p.join(AppPaths.temp.path, 'single_play_buffer_$slot.mp3'));
    await file.writeAsBytes(bytes, flush: true);
    await _player.play(DeviceFileSource(file.path));
  }

  Future<bool> _waitStarted(Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final s = _state;
      if (s == PlayerState.playing || s == PlayerState.completed) return true;
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    return false;
  }

  Future<void> pause() async {
    try {
      await _player.pause();
    } catch (e) {
      AppLogger.debug('暂停失败', '$e');
    }
  }

  Future<void> resume() async {
    try {
      await _player.resume();
    } catch (e) {
      AppLogger.debug('恢复失败', '$e');
    }
  }

  Future<void> stop() async {
    try {
      await _player.stop();
      _state = PlayerState.stopped;
    } catch (e) {
      AppLogger.debug('停止失败', '$e');
    }
  }

  /// 等待播放结束：以 completed 事件为准，轮询仅 35ms，避免人为拉长句间空档
  Future<void> waitFinished(Duration timeout, bool Function() aborted) async {
    var deadline = DateTime.now().add(timeout);
    var started = false;
    var silenceSince = DateTime.now();
    while (true) {
      if (aborted()) return;
      final s = _state;
      if (s == PlayerState.playing) {
        started = true;
        silenceSince = DateTime.now();
      } else if (s == PlayerState.completed) {
        return;
      } else if (s == PlayerState.stopped) {
        // 起播前/结束后都会是 stopped；起播后连续 120ms 未恢复才视为播完
        if (started && DateTime.now().difference(silenceSince).inMilliseconds > 120) return;
      } else if (s == PlayerState.paused) {
        deadline = deadline.add(const Duration(milliseconds: 60));
      }
      if (DateTime.now().isAfter(deadline)) return;
      await Future<void>.delayed(const Duration(milliseconds: 35));
    }
  }

  Future<void> dispose() async {
    try {
      await _sub?.cancel();
      await _player.dispose();
    } catch (_) {}
  }
}

// ────────────────────────────── 睡眠定时 ──────────────────────────────

enum SleepMode { off, countdown, chapterEnd }

// ────────────────────────────── 播放器 ──────────────────────────────

class ReaderPlayer extends ChangeNotifier {
  final AppConfig config;

  ReaderPlayer(this.config) : speed = config.speed;

  ParsedBook? book;
  List<Sentence> sentences = const <Sentence>[];

  int index = 0;
  bool playing = false;
  bool paused = false;
  String? error;
  String speechState = '';

  double speed;
  String voice = '';
  TtsEngine? engine;

  int _session = 0;
  int _epoch = 0;
  bool _active = false;
  bool _disposed = false;

  final AudioSink _sink = AudioSink();
  final Map<String, Uint8List> _cache = <String, Uint8List>{};
  final Set<String> _inFlightPrefetch = <String>{};
  int _cacheBytes = 0;
  static const int _maxCacheBytes = 36 * 1024 * 1024;

  SleepMode sleepMode = SleepMode.off;
  Duration? sleepRemaining;
  int? _stopAtChapter;
  Timer? _sleepTicker;

  void Function(int charOffset)? onProgress;

  // ── 基础状态 ──

  bool get hasBook => book != null && sentences.isNotEmpty;
  int get total => sentences.length;
  Sentence? get current => hasBook ? sentences[index.clamp(0, sentences.length - 1).toInt()] : null;
  int get charOffset => current?.start ?? 0;
  int get chapterIndex => book?.chapterIndexAt(charOffset) ?? 0;
  String get chapterTitle => (book != null && book!.chapters.isNotEmpty)
      ? book!.chapters[chapterIndex.clamp(0, book!.chapters.length - 1).toInt()].title
      : '';

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  void attachBook(ParsedBook value, int startIndex, {TtsEngine? newEngine, String? newVoice}) {
    _session++;
    _active = false;
    playing = false;
    paused = false;
    error = null;
    speechState = '';
    unawaited(_sink.stop());
    book = value;
    sentences = value.sentences;
    index = startIndex.clamp(0, math.max(0, sentences.length - 1)).toInt();
    if (newEngine != null) engine = newEngine;
    if (newVoice != null && newVoice.isNotEmpty) voice = newVoice;
    if (voice.isEmpty) voice = engine?.defaultVoice ?? '';
    _dropCache();
    _notify();
    onProgress?.call(charOffset);
  }

  void setEngine(TtsEngine? value, {String? voice}) {
    engine = value;
    _epoch++;
    _dropCache();
    if (voice != null && voice.isNotEmpty) this.voice = voice;
    if (_active) {
      play(from: index);
    } else {
      _notify();
    }
  }

  void setSpeed(double value) {
    if ((speed - value).abs() < 0.001) return;
    speed = value;
    config.speed = value;
    _epoch++;
    _dropCache();
    if (_active) {
      play(from: index);
    } else {
      _notify();
    }
  }

  void setVoice(String value) {
    if (voice == value) return;
    voice = value;
    _epoch++;
    _dropCache();
    if (_active) {
      play(from: index);
    } else {
      _notify();
    }
  }

  void _dropCache() {
    _cache.clear();
    _cacheBytes = 0;
    _inFlightPrefetch.clear();
  }

  // ── 播放控制 ──

  void play({int? from}) {
    if (!hasBook || engine == null) {
      error = hasBook ? '未选择引擎' : '请先打开一本书';
      _notify();
      return;
    }
    if (from != null) {
      index = from.clamp(0, sentences.length - 1).toInt();
    } else if (speechState == '播放完毕' && index >= sentences.length - 1) {
      index = 0; // 已读到末尾时再次点播放，从头开始
    }
    _active = true;
    paused = false;
    playing = true;
    error = null;
    final sid = ++_session;
    _notify();
    unawaited(_loop(sid));
  }

  void pause() {
    if (!_active) return;
    paused = true;
    playing = false;
    unawaited(_sink.pause());
    _notify();
  }

  void resume() {
    if (!_active) {
      play();
      return;
    }
    paused = false;
    playing = true;
    unawaited(_sink.resume());
    _notify();
  }

  void toggle() {
    if (!hasBook) return;
    if (playing) {
      pause();
    } else if (_active && paused) {
      resume();
    } else {
      play();
    }
  }

  void stop() {
    _session++;
    _active = false;
    playing = false;
    paused = false;
    speechState = '';
    unawaited(_sink.stop());
    _notify();
  }

  void jumpTo(int value, {bool autoplay = true}) {
    if (!hasBook) return;
    final target = value.clamp(0, sentences.length - 1).toInt();
    _session++;
    _active = false;
    playing = false;
    paused = false;
    unawaited(_sink.stop());
    index = target;
    _notify();
    onProgress?.call(charOffset);
    if (autoplay) play(from: target);
  }

  void next() {
    if (!hasBook) return;
    final target = math.min(sentences.length - 1, index + 1);
    jumpTo(target, autoplay: playing || paused);
  }

  void previous() {
    if (!hasBook) return;
    final target = math.max(0, index - 1);
    jumpTo(target, autoplay: playing || paused);
  }

  Future<void> _loop(int sid) async {
    while (_active && sid == _session) {
      if (index < 0 || index >= sentences.length) {
        _finish();
        return;
      }
      final sentence = sentences[index];

      if (_stopAtChapter != null) {
        final chapter = book?.chapterIndexAt(sentence.start) ?? 0;
        if (chapter > _stopAtChapter!) {
          _stopAtChapter = null;
          speechState = '已读完本章，自动停止';
          pause();
          _notify();
          return;
        }
      }

      final epoch = _epoch;
      final key = _key(sentence.text);
      var data = _cache[key];
      if (data == null) {
        speechState = '合成中…';
        _notify();
        try {
          data = await engine!.synthesize(text: sentence.text, voice: voice, speed: speed);
        } catch (e, st) {
          AppLogger.error('合成失败', e, st);
          error = '$e';
          _active = false;
          playing = false;
          speechState = '';
          _notify();
          return;
        }
        if (!_active || sid != _session) return;
        if (epoch == _epoch && data.isNotEmpty) _put(key, data);
      }
      if (!_active || sid != _session) return;

      // 合成期间被暂停时先挂起，避免“暂停了却突然出声”
      while (paused && _active && sid == _session) {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      if (!_active || sid != _session) return;

      speechState = playing ? '朗读中' : '已暂停';
      _notify();
      // 关键：一开播就去合成后面 N 句，利用本句播放时间填缓存，减少句间停顿
      _prefetchNear();
      try {
        await _sink.playBytes(data);
      } catch (e, st) {
        AppLogger.error('音频播放失败', e, st);
        error = '播放失败：$e';
        pause();
        return;
      }
      if (!_active || sid != _session) return;

      final estimate = Duration(
        milliseconds: ((data.length * 8 / 64000) * 1000 * 1.6 + 5000).clamp(3000, 600000).round(),
      );
      await _sink.waitFinished(estimate, () => !_active || sid != _session);
      if (!_active || sid != _session) return;

      // 暂停状态下停在原句，不推进
      while (paused && _active && sid == _session) {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      if (!_active || sid != _session) return;

      if (index + 1 >= sentences.length) {
        _finish();
        return;
      }
      index++;
      onProgress?.call(charOffset);
      _notify();
      final gap = config.sentenceGapMs.clamp(0, 2000).toInt();
      if (gap > 0) await Future<void>.delayed(Duration(milliseconds: gap));
    }
  }

  void _finish() {
    _active = false;
    playing = false;
    paused = false;
    speechState = '播放完毕';
    _notify();
  }

  // ── 预读 ──

  String _key(String text) => '$voice|${speed.toStringAsFixed(2)}|${text.hashCode}|${text.length}';

  void _put(String key, Uint8List data) {
    if (_cache.length > 240 || _cacheBytes > _maxCacheBytes) {
      final keys = _cache.keys.take(40).toList();
      for (final k in keys) {
        _cacheBytes -= _cache[k]?.length ?? 0;
        _cache.remove(k);
      }
    }
    _cache[key] = data;
    _cacheBytes += data.length;
  }

  void _prefetchNear() {
    final depth = config.prefetchDepth.clamp(3, 10).toInt();
    for (var i = index + 1; i <= index + depth && i < sentences.length; i++) {
      unawaited(_prefetchOne(i));
    }
  }

  Future<void> _prefetchOne(int i) async {
    if (engine == null || i < 0 || i >= sentences.length) return;
    final sentence = sentences[i];
    final key = _key(sentence.text);
    if (_cache.containsKey(key) || _inFlightPrefetch.contains(key)) return;
    _inFlightPrefetch.add(key);
    final epoch = _epoch;
    try {
      final data = await engine!.synthesize(text: sentence.text, voice: voice, speed: speed);
      if (epoch == _epoch && data.isNotEmpty) _put(key, data);
    } catch (e) {
      AppLogger.debug('预读失败（已忽略）', '$e');
    } finally {
      _inFlightPrefetch.remove(key);
    }
  }

  // ── 睡眠定时 ──

  void setSleepCountdown(Duration duration) {
    _sleepTicker?.cancel();
    sleepMode = SleepMode.countdown;
    sleepRemaining = duration;
    _sleepTicker = Timer.periodic(const Duration(seconds: 1), (t) {
      final left = sleepRemaining;
      if (left == null) return;
      final next = left - const Duration(seconds: 1);
      if (next <= Duration.zero) {
        t.cancel();
        sleepMode = SleepMode.off;
        sleepRemaining = null;
        speechState = '睡眠定时到，已暂停';
        pause();
        _notify();
        return;
      }
      sleepRemaining = next;
      _notify();
    });
    _notify();
  }

  void setSleepChapterEnd() {
    _sleepTicker?.cancel();
    sleepMode = SleepMode.chapterEnd;
    sleepRemaining = null;
    _stopAtChapter = chapterIndex;
    _notify();
  }

  void cancelSleep() {
    _sleepTicker?.cancel();
    sleepMode = SleepMode.off;
    sleepRemaining = null;
    _stopAtChapter = null;
    _notify();
  }

  String get sleepLabel {
    switch (sleepMode) {
      case SleepMode.off:
        return '定时';
      case SleepMode.chapterEnd:
        return '本章后停';
      case SleepMode.countdown:
        final r = sleepRemaining;
        if (r == null) return '定时';
        final m = r.inMinutes;
        final s = r.inSeconds % 60;
        return '$m:${s.toString().padLeft(2, '0')}';
    }
  }

  // ── 试听 ──

  final AudioSink _previewSink = AudioSink();

  /// 试听：可用 voiceOverride 临时换音色试听，不改变当前朗读音色
  Future<void> previewVoice(String previewText, {String? voiceOverride}) async {
    if (engine == null) return;
    try {
      final data = await engine!.synthesize(text: previewText, voice: voiceOverride ?? voice, speed: speed);
      await _previewSink.playBytes(data);
    } catch (e) {
      AppLogger.error('试听失败', e);
      error = '试听失败：$e';
      _notify();
    }
  }

  Future<void> disposePlayer() async {
    _disposed = true;
    _sleepTicker?.cancel();
    await _sink.dispose();
    await _previewSink.dispose();
    super.dispose();
  }
}

// ────────────────────────────── 批量导出 MP3 ──────────────────────────────

class Mp3Exporter {
  static Future<int> export({
    required List<Sentence> sentences,
    required TtsEngine engine,
    required String voice,
    required double speed,
    required int poolSize,
    required String outPath,
    required void Function(int done, int total) onProgress,
    bool Function()? cancelled,
  }) async {
    final pool = poolSize.clamp(1, 16).toInt();
    final file = File(outPath);
    if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
    final sink = file.openWrite();
    var done = 0;
    final total = sentences.length;
    final watch = Stopwatch()..start();
    try {
      for (var base = 0; base < total; base += pool) {
        if (cancelled?.call() == true) break;
        final end = math.min(base + pool, total);
        final futures = <Future<Uint8List?>>[];
        for (var i = base; i < end; i++) {
          futures.add(_synthWithRetry(engine, sentences[i].text, voice, speed));
        }
        final results = await Future.wait(futures);
        for (final data in results) {
          if (data != null && data.isNotEmpty) {
            sink.add(data);
            done++;
          }
        }
        onProgress(done, total);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    watch.stop();
    AppLogger.info('导出完成：$done/$total 句，${watch.elapsedMilliseconds}ms → $outPath');
    return done;
  }

  static Future<Uint8List?> _synthWithRetry(
    TtsEngine engine,
    String text,
    String voice,
    double speed,
  ) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        return await engine.synthesize(text: text, voice: voice, speed: speed);
      } catch (e) {
        if (attempt == 1) {
          AppLogger.error('导出句失败（已跳过）', '$e');
          return null;
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    }
    return null;
  }
}

// ────────────────────────────── 搜索结果（字符级） ──────────────────────────────

class SearchHit {
  final int sentence;
  final int start;
  final int end;
  final int chapter;
  final String snippet;

  const SearchHit({
    required this.sentence,
    required this.start,
    required this.end,
    required this.chapter,
    required this.snippet,
  });
}

// ────────────────────────────── 控制器（书 + 播放 + 配置） ──────────────────────────────

class ReaderController extends ChangeNotifier {
  final AppConfig config;
  final ReaderPlayer player;

  ParsedBook? book;
  bool loading = false;
  String status = '';
  String? lastError;

  List<SearchHit> searchHits = const <SearchHit>[];
  String searchQuery = '';
  int searchCursor = -1;

  Timer? _saveTimer;

  ReaderController(this.config) : player = ReaderPlayer(config) {
    player.addListener(_onPlayerChanged);
  }

  void _onPlayerChanged() {
    if (_disposedController) return;
    notifyListeners();
  }

  bool _disposedController = false;

  TtsEngine? get engine => player.engine;
  List<BookEntry> get shelf => config.shelf;
  List<Bookmark> get bookmarks => config.bookmarks;

  BookEntry? get currentEntry {
    final id = book?.id;
    if (id == null) return null;
    for (final e in config.shelf) {
      if (e.id == id) return e;
    }
    return null;
  }

  void _notify() {
    notifyListeners();
  }

  void _bindPlayer() {
    player.onProgress = (offset) => _schedulePositionSave();
  }

  // ── 打开 / 关闭 ──

  Future<void> openPath(String path, {bool addToShelf = true}) async {
    loading = true;
    status = '正在解析…';
    lastError = null;
    _notify();
    try {
      final parsed = await BookParser.parseFile(path, config.rule);
      await _activate(parsed, addToShelf: addToShelf);
      status = '已打开：${parsed.title}';
    } catch (e, st) {
      AppLogger.error('打开文件失败', e, st);
      lastError = '$e';
      status = '打开失败';
    } finally {
      loading = false;
      _notify();
    }
  }

  Future<void> openText(String text) async {
    loading = true;
    status = '正在导入剪贴板…';
    _notify();
    try {
      final parsed = await BookParser.parseClipboard(text, config.rule);
      await _activate(parsed, addToShelf: true);
      status = '临时阅读（关闭后不保留）';
    } catch (e, st) {
      AppLogger.error('剪贴板导入失败', e, st);
      lastError = '$e';
    } finally {
      loading = false;
      _notify();
    }
  }

  Future<void> _activate(ParsedBook parsed, {required bool addToShelf}) async {
    book = parsed;
    final engineCfg = config.activeEngine;
    TtsEngine? tts;
    if (engineCfg != null) {
      tts = EngineFactory.create(engineCfg);
    }
    final entry = parsed.ephemeral ? null : currentEntryById(parsed.id);
    final savedOffset =
        parsed.ephemeral ? 0 : (config.positions[parsed.id] ?? entry?.charOffset ?? 0);
    final startIndex = parsed.sentenceIndexAt(savedOffset);
    player.attachBook(parsed, startIndex, newEngine: tts, newVoice: engineCfg?.voice);
    _bindPlayer();

    if (!parsed.ephemeral && addToShelf) {
      final existing = currentEntryById(parsed.id);
      if (existing == null) {
        config.shelf.add(BookEntry(
          id: parsed.id,
          title: parsed.title,
          path: parsed.sourcePath,
          format: parsed.format,
          size: parsed.format == 'clip' ? parsed.totalChars : _sizeOf(parsed.sourcePath),
          totalChars: parsed.totalChars,
          charOffset: savedOffset,
          addedAt: DateTime.now().toIso8601String(),
          lastReadAt: DateTime.now().toIso8601String(),
        ));
      } else {
        existing.title = parsed.title;
        existing.totalChars = parsed.totalChars;
        existing.charOffset = savedOffset;
        existing.lastReadAt = DateTime.now().toIso8601String();
      }
    }
    // 临时阅读不记录“上次打开”，避免污染书架与断点
    if (!parsed.ephemeral) {
      config.lastBookId = parsed.id;
      ConfigStore.instance.scheduleSave();
    }
    _notify();
  }

  int _sizeOf(String path) {
    try {
      return File(path).existsSync() ? File(path).lengthSync() : 0;
    } catch (_) {
      return 0;
    }
  }

  BookEntry? currentEntryById(String id) {
    for (final e in config.shelf) {
      if (e.id == id) return e;
    }
    return null;
  }

  Future<void> openShelf(BookEntry entry) async {
    if (entry.format == 'clip') {
      lastError = '剪贴板文本为临时内容，请重新导入';
      _notify();
      return;
    }
    if (!File(entry.path).existsSync()) {
      lastError = '源文件已移动或删除：${entry.path}';
      _notify();
      return;
    }
    await openPath(entry.path, addToShelf: false);
  }

  void removeShelf(String id) {
    config.shelf.removeWhere((e) => e.id == id);
    config.positions.remove(id);
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  Future<void> closeBook() async {
    player.stop();
    book = null;
    _notify();
  }

  // ── 位置保存 ──

  void _schedulePositionSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 800), _savePositionNow);
  }

  void _savePositionNow() {
    final b = book;
    if (b == null || b.ephemeral) return;
    final offset = player.charOffset;
    config.positions[b.id] = offset;
    final entry = currentEntryById(b.id);
    if (entry != null) {
      entry.charOffset = offset;
      entry.totalChars = b.totalChars;
      entry.lastReadAt = DateTime.now().toIso8601String();
    }
    ConfigStore.instance.scheduleSave();
  }

  void flushPosition() => _savePositionNow();

  // ── 引擎 ──

  void switchEngine(String id) {
    final cfg = config.engines.firstWhere((e) => e.id == id, orElse: () => config.engines.first);
    if (!cfg.enabled) {
      if (cfg.kind == EngineKind.fish && cfg.fishKey.trim().isNotEmpty) cfg.enabled = true;
      if (cfg.kind == EngineKind.custom && cfg.custom.url.trim().isNotEmpty) cfg.enabled = true;
    }
    config.activeEngineId = cfg.id;
    final tts = EngineFactory.create(cfg);
    player.setEngine(tts, voice: cfg.voice.isEmpty ? tts.defaultVoice : cfg.voice);
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void updateEngineConfig(EngineConfig cfg) {
    final i = config.engines.indexWhere((e) => e.id == cfg.id);
    if (i >= 0) {
      config.engines[i] = cfg;
    } else {
      config.engines.add(cfg);
    }
    if (config.activeEngineId == cfg.id) {
      player.setEngine(EngineFactory.create(cfg), voice: cfg.voice);
    }
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void addEngine(EngineConfig cfg) {
    config.engines.add(cfg);
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void removeEngine(String id) {
    if (config.engines.length <= 1) return;
    config.engines.removeWhere((e) => e.id == id);
    if (config.activeEngineId == id) {
      switchEngine(config.engines.first.id);
    }
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  Future<void> previewVoice(String voice) async {
    player.setVoice(voice);
    await player.previewVoice('你好，这是当前音色的试听效果。');
  }

  // ── 断句规则 ──

  Future<void> applyRule(SentenceRule rule) async {
    config.rule = rule;
    ConfigStore.instance.scheduleSave();
    final b = book;
    if (b == null) return;
    final offset = player.charOffset;
    final wasPlaying = player.playing;
    loading = true;
    status = '正在按新规则重新断句…';
    _notify();
    try {
      final updated = await BookParser.resegment(b, rule, save: !b.ephemeral);
      final newIndex = updated.sentenceIndexAt(offset);
      player.stop();
      book = updated;
      player.attachBook(updated, newIndex);
      status = '断句规则已更新，锚定在第 ${newIndex + 1} 句';
      if (wasPlaying) player.play(from: newIndex);
    } catch (e, st) {
      AppLogger.error('重新断句失败', e, st);
      lastError = '$e';
    } finally {
      loading = false;
      _notify();
    }
  }

  // ── 搜索 ──

  void search(String query) {
    searchQuery = query;
    searchCursor = -1;
    final b = book;
    if (query.trim().isEmpty || b == null) {
      searchHits = const <SearchHit>[];
      _notify();
      return;
    }
    final needle = query.toLowerCase();
    final lower = b.fullText.toLowerCase();
    final hits = <SearchHit>[];
    var from = 0;
    while (true) {
      final pos = lower.indexOf(needle, from);
      if (pos < 0) break;
      final si = b.sentenceIndexAt(pos);
      final chapter = b.chapterIndexAt(pos);
      final s0 = math.max(0, pos - 24);
      final s1 = math.min(b.fullText.length, pos + needle.length + 24);
      final snippet = b.fullText
          .substring(s0, s1)
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      hits.add(SearchHit(
        sentence: si,
        start: pos,
        end: pos + needle.length,
        chapter: chapter,
        snippet: snippet,
      ));
      from = pos + math.max(1, needle.length);
      if (hits.length >= 2000) break;
    }
    searchHits = hits;
    AppLogger.info('搜索「$query」命中 ${hits.length} 处');
    _notify();
  }

  SearchHit? get currentHit =>
      searchCursor >= 0 && searchCursor < searchHits.length ? searchHits[searchCursor] : null;

  void searchNext({bool backwards = false}) {
    if (searchHits.isEmpty) return;
    if (searchCursor < 0) {
      searchCursor = backwards ? searchHits.length - 1 : 0;
    } else {
      searchCursor = backwards
          ? (searchCursor - 1 + searchHits.length) % searchHits.length
          : (searchCursor + 1) % searchHits.length;
    }
    player.jumpTo(searchHits[searchCursor].sentence, autoplay: false);
    _notify();
  }

  void gotoHit(int index) {
    if (searchHits.isEmpty) return;
    searchCursor = index.clamp(0, searchHits.length - 1).toInt();
    player.jumpTo(searchHits[searchCursor].sentence, autoplay: false);
    _notify();
  }

  // ── 书签 ──

  void addBookmark(String note) {
    final b = book;
    if (b == null) return;
    final s = player.current;
    if (s == null) return;
    config.bookmarks.add(Bookmark(
      id: md5Hex('${b.id}|${s.start}|${DateTime.now().microsecondsSinceEpoch}'),
      bookId: b.id,
      bookTitle: b.title,
      charOffset: s.start,
      sentenceIndex: player.index,
      note: note,
      createdAt: DateTime.now().toIso8601String(),
    ));
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void removeBookmark(String id) {
    config.bookmarks.removeWhere((e) => e.id == id);
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  Future<void> openBookmark(Bookmark mark) async {
    if (book?.id != mark.bookId) {
      final entry = currentEntryById(mark.bookId);
      if (entry == null) {
        lastError = '书签所属书籍已不在书架中';
        _notify();
        return;
      }
      await openShelf(entry);
    }
    final b = book;
    if (b == null) return;
    player.jumpTo(b.sentenceIndexAt(mark.charOffset), autoplay: false);
  }

  // ── 设置项 ──

  void setColors({int? bg, int? fg, int? highlight}) {
    if (bg != null) config.bgColor = bg;
    if (fg != null) config.fgColor = fg;
    if (highlight != null) config.highlightColor = highlight;
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void setTypography({double? fontSize, double? lineHeight, bool? autoCenter, bool? autoInvert}) {
    if (fontSize != null) config.fontSize = fontSize;
    if (lineHeight != null) config.lineHeight = lineHeight;
    if (autoCenter != null) config.autoCenter = autoCenter;
    if (autoInvert != null) config.autoInvertText = autoInvert;
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void setPoolSize(int size) {
    config.poolSize = size.clamp(1, 16).toInt();
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void setSentenceGap(int ms) {
    config.sentenceGapMs = ms.clamp(0, 2000).toInt();
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void setPrefetchDepth(int depth) {
    config.prefetchDepth = depth.clamp(3, 10).toInt();
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  // ── 发音人管理 ──

  void addVoice(String name, String voiceId, {String? note, String? engineId}) {
    final eid = engineId ?? config.activeEngineId;
    final vid = voiceId.trim();
    if (vid.isEmpty) return;
    for (final v in config.voices) {
      if (v.engineId == eid && v.voiceId == vid) {
        if (name.trim().isNotEmpty) v.name = name.trim();
        if (note != null) v.note = note;
        ConfigStore.instance.scheduleSave();
        _notify();
        return;
      }
    }
    config.voices.add(VoiceEntry(
      id: md5Hex('$eid|$vid|${DateTime.now().microsecondsSinceEpoch}'),
      name: name.trim().isEmpty ? vid : name.trim(),
      engineId: eid,
      voiceId: vid,
      note: note ?? '',
    ));
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void renameVoice(String id, String name) {
    for (final v in config.voices) {
      if (v.id == id) {
        v.name = name.trim().isEmpty ? v.name : name.trim();
      }
    }
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void removeVoice(String id) {
    config.voices.removeWhere((v) => v.id == id);
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  void selectVoice(String engineId, String voiceId) {
    final i = config.engines.indexWhere((e) => e.id == engineId);
    if (i < 0) return;
    config.engines[i].voice = voiceId;
    if (config.activeEngineId == engineId) {
      player.setVoice(voiceId);
    }
    ConfigStore.instance.scheduleSave();
    _notify();
  }

  // ── 备份 / 恢复 ──

  String exportBackup() => BackupService.export(config);

  Future<void> importBackup(String jsonText) async {
    final cfg = BackupService.import(jsonText);
    config.version = cfg.version;
    config.engines = cfg.engines;
    config.activeEngineId = cfg.activeEngineId;
    config.speed = cfg.speed;
    config.poolSize = cfg.poolSize;
    config.autoCenter = cfg.autoCenter;
    config.autoInvertText = cfg.autoInvertText;
    config.fontSize = cfg.fontSize;
    config.lineHeight = cfg.lineHeight;
    config.bgColor = cfg.bgColor;
    config.fgColor = cfg.fgColor;
    config.highlightColor = cfg.highlightColor;
    config.rule = cfg.rule;
    config.shelf = cfg.shelf;
    config.bookmarks = cfg.bookmarks;
    config.positions = cfg.positions;
    config.logLevel = cfg.logLevel;
    config.voices = cfg.voices;
    config.sentenceGapMs = cfg.sentenceGapMs;
    config.prefetchDepth = cfg.prefetchDepth;
    AppLogger.setLevel(AppLogger.levelFromName(cfg.logLevel));
    player.speed = cfg.speed;
    player.voice = cfg.activeEngine?.voice ?? '';
    switchEngine(cfg.activeEngineId);
    await ConfigStore.instance.saveNow();
    _notify();
    AppLogger.info('配置恢复完成：${config.engines.length} 引擎 / ${config.shelf.length} 本 / ${config.bookmarks.length} 书签');
  }

  Future<void> clearBookCache() async {
    await BookCache.clear();
    status = '缓存已清空';
    _notify();
  }

  @override
  void dispose() {
    _disposedController = true;
    player.removeListener(_onPlayerChanged);
    _saveTimer?.cancel();
    _savePositionNow();
    unawaited(player.disposePlayer());
    super.dispose();
  }
}
