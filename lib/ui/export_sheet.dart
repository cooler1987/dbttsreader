part of '../ui.dart';

// ────────────────────────────── 导出对话框 ──────────────────────────────
class ExportDialog extends StatefulWidget {
  final ReaderController controller;
  const ExportDialog({super.key, required this.controller});
  @override
  State<ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<ExportDialog> {
  int _mode = 0; // 0=按章节  1=自定义范围
  int _chapter = 0;
  int _from = 0;
  int _to = 0;
  bool _running = false;
  bool _cancel = false;
  double _ratio = 0;
  String _message = '';
  String _engineId = '';
  String _voice = '';
  double _speed = 1.0;
  int _threads = 4;
  int _bitrate = 64;
  int _elapsed = 0;

  /// 某句最终失败时：false=跳过继续（缺句会在报告里列出），true=立即中止整次导出
  bool _stopOnFailure = false;
  Timer? _ticker;
  final TextEditingController _fromCtrl = TextEditingController();
  final TextEditingController _toCtrl = TextEditingController();
  final TextEditingController _voiceCtrl = TextEditingController();
  ReaderController get c => widget.controller;
  int get _total => c.book?.sentences.length ?? 0;
  EngineConfig? get _cfg =>
      _firstOrNullOf(c.config.engines, (e) => e.id == _engineId) ??
      (c.config.engines.isEmpty ? null : c.config.engines.first);

  @override
  void initState() {
    super.initState();
    final book = c.book;
    _from = c.player.index.clamp(0, math.max(0, _total - 1)).toInt();
    _to = math.max(_from, _total - 1);
    _chapter = book == null ? 0 : math.max(0, book.chapterIndexAt(book.charOffsetOf(_from)));
    final active = c.config.activeEngine ?? (c.config.engines.isEmpty ? null : c.config.engines.first);
    _engineId = active?.id ?? '';
    _voice = c.player.voice.trim().isNotEmpty ? c.player.voice : (active?.voice ?? '');
    _speed = c.player.speed.clamp(0.75, 2.0).toDouble();
    _threads = c.config.poolSize.clamp(1, 8).toInt();
    _bitrate = normalizeBitrate(active?.bitrate ?? 64);
    _voiceCtrl.text = _voice;
    _applyChapter();
  }

  @override
  void dispose() {
    // 万一被上层强制关闭，也要让后台任务停下来，不再偷跑额度
    if (_running) _cancel = true;
    _ticker?.cancel();
    _fromCtrl.dispose();
    _toCtrl.dispose();
    _voiceCtrl.dispose();
    super.dispose();
  }

  void _syncCtrls() {
    _fromCtrl.text = '${_from + 1}';
    _toCtrl.text = '${_to + 1}';
  }

  void _applyChapter() {
    final book = c.book;
    if (book == null || book.chapters.isEmpty) {
      _syncCtrls();
      return;
    }
    final idx = _chapter.clamp(0, book.chapters.length - 1).toInt();
    final range = book.chapterSentenceRange(idx);
    _from = range.$1;
    _to = range.$2;
    _syncCtrls();
  }

  void _readCtrls() {
    final a = int.tryParse(_fromCtrl.text.trim());
    final b = int.tryParse(_toCtrl.text.trim());
    if (a != null) _from = (a - 1).clamp(0, math.max(0, _total - 1)).toInt();
    if (b != null) _to = (b - 1).clamp(0, math.max(0, _total - 1)).toInt();
    if (_to < _from) _to = _from;
  }

  int get _chars {
    final book = c.book;
    if (book == null) return 0;
    var sum = 0;
    for (var i = _from; i <= _to && i < book.sentences.length; i++) {
      sum += book.sentences[i].text.length;
    }
    return sum;
  }

  String? get _chapterLabel {
    final book = c.book;
    if (book == null || book.chapters.isEmpty) return null;
    final idx = book.chapterIndexAt(book.charOffsetOf(_from));
    if (idx < 0) return null;
    return book.chapters[idx].title;
  }

  String get _fileName => c.exportFileName(
        fromIndex: _from,
        toIndex: _to,
        chapterLabel: _mode == 0 ? _chapterLabel : null,
      );

  Future<void> _start() async {
    final book = c.book;
    if (book == null || book.sentences.isEmpty) return;
    _readCtrls();
    if (_from > _to) {
      setState(() => _message = '起始句不能大于结束句');
      return;
    }
    final cfg = _cfg;
    if (cfg == null) {
      setState(() => _message = '还没有配置引擎');
      return;
    }
    final path = await FilePicker.platform.saveFile(
      dialogTitle: '保存 MP3',
      fileName: _fileName,
      type: FileType.custom,
      allowedExtensions: const ['mp3'],
    );
    if (path == null) return;
    final target = path.toLowerCase().endsWith('.mp3') ? path : '$path.mp3';
    setState(() {
      _running = true;
      _cancel = false;
      _ratio = 0;
      _elapsed = 0;
      _message = '正在导出…';
    });
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted || !_running) return;
      setState(() => _elapsed += 500);
    });
    try {
      // 导出用独立克隆的引擎配置：音质在这里单独指定，不影响正在朗读的播放器
      final exportCfg = cfg.clone()..bitrate = normalizeBitrate(_bitrate);
      final report = await c.exportMp3(
        outputPath: target,
        fromIndex: _from,
        toIndex: _to,
        concurrency: _threads,
        stopOnFailure: _stopOnFailure,
        engineOverride: EngineFactory.create(exportCfg),
        voiceOverride: _voice.trim().isEmpty ? cfg.voice : _voice.trim(),
        speedOverride: _speed,
        onProgress: (done, total, ratio) {
          if (!mounted) return;
          setState(() {
            _ratio = ratio;
            _message = '已合成 $done/$total 句';
          });
        },
        isCancelled: () => _cancel,
        onLog: (m) => AppLogger.info('导出：$m'),
      );
      if (!mounted) return;
      setState(() {
        _running = false;
        if (report.cancelled) {
          _message = '已取消，未生成文件';
        } else if (report.failed > 0) {
          _message = '完成 ${report.written}/${report.total} 句，失败 ${report.failed} 句'
              '（第 ${report.failedIndexes.take(5).map((e) => e + 1).join('、')}'
              '${report.failedIndexes.length > 5 ? '…' : ''} 句缺内容）';
        } else {
          _message = '导出成功：${report.written} 句 / ${formatFileSize(report.bytes)}'
              '，耗时 ${(report.elapsed.inMilliseconds / 1000).toStringAsFixed(1)} 秒';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _running = false;
        _message = '导出失败：$e';
      });
    } finally {
      _ticker?.cancel();
    }
  }

  @override
  Widget build(BuildContext context) {
    final fg = Color(contrastTextOn(c.config.bgColor));
    final book = c.book;
    final chapters = book?.chapters ?? const <ChapterRef>[];
    final engines = c.config.engines;
    final elapsedText = '${(_elapsed / 1000).toStringAsFixed(1)} 秒';
    return IosSheet(
      title: '导出 MP3',
      subtitle: '按章节或自定义区间逐句合成，最后合并成一个 MP3',
      width: 640,
      // 导出进行中禁用关闭按钮：不让任务被丢到后台继续烧额度
      canClose: !_running,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SegmentedButton<int>(
                segments: const [
                  ButtonSegment<int>(value: 0, label: Text('按章节导出'), icon: Icon(Icons.menu_book, size: 16)),
                  ButtonSegment<int>(value: 1, label: Text('自定义范围'), icon: Icon(Icons.tune, size: 16)),
                ],
                selected: <int>{_mode},
                onSelectionChanged: _running
                    ? null
                    : (v) => setState(() {
                          _mode = v.first;
                          if (_mode == 0) _applyChapter();
                        }),
              ),
              const SizedBox(height: 12),
              if (_mode == 0)
                DropdownButtonFormField<int>(
                  value: chapters.isEmpty ? null : _chapter.clamp(0, chapters.length - 1).toInt(),
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: '章节（共 ${chapters.length} 项）',
                    border: const OutlineInputBorder(),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                  items: [
                    for (var i = 0; i < chapters.length; i++)
                      DropdownMenuItem<int>(
                        value: i,
                        child: Text('${chapters[i].title} · ${_chapterCount(i)} 句',
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
                      ),
                  ],
                  onChanged: _running
                      ? null
                      : (v) => setState(() {
                            _chapter = v ?? 0;
                            _applyChapter();
                          }),
                )
              else
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _fromCtrl,
                        enabled: !_running,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: '起始句（1 起）',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        onChanged: (_) => setState(_readCtrls),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _toCtrl,
                        enabled: !_running,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: '结束句（含）',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        onChanged: (_) => setState(_readCtrls),
                      ),
                    ),
                  ],
                ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: DropdownButtonFormField<String>(
                      value: engines.any((e) => e.id == _engineId) ? _engineId : null,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: '合成引擎',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      items: [
                        for (final e in engines)
                          DropdownMenuItem<String>(
                            value: e.id,
                            child: Text(
                              e.enabled ? e.name : '${e.name}（已停用）',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                      ],
                      onChanged: _running
                          ? null
                          : (v) => setState(() {
                                _engineId = v ?? _engineId;
                                final cfg = _cfg;
                                if (cfg != null) {
                                  _bitrate = normalizeBitrate(cfg.bitrate);
                                  if (_voiceCtrl.text.trim().isEmpty) {
                                    _voice = cfg.voice;
                                    _voiceCtrl.text = _voice;
                                  }
                                }
                              }),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 4,
                    child: TextField(
                      controller: _voiceCtrl,
                      enabled: !_running,
                      decoration: InputDecoration(
                        labelText: '音色 / 发音人',
                        border: const OutlineInputBorder(),
                        isDense: true,
                        suffixIcon: IconButton(
                          tooltip: '用播放器当前音色',
                          icon: const Icon(Icons.content_paste_search, size: 16),
                          onPressed: _running
                              ? null
                              : () => setState(() {
                                    _voice = c.player.voice;
                                    _voiceCtrl.text = _voice;
                                  }),
                        ),
                      ),
                      style: const TextStyle(fontSize: 12),
                      onChanged: (v) => _voice = v,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  SizedBox(
                    width: 132,
                    child: DropdownButtonFormField<int>(
                      value: normalizeBitrate(_bitrate),
                      decoration: const InputDecoration(
                        labelText: '音质',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      items: [
                        for (final b in audioBitrateChoices)
                          DropdownMenuItem<int>(
                            value: b,
                            child: Text('$b kbps${b == 64 ? '（默认）' : ''}',
                                style: const TextStyle(fontSize: 12)),
                          ),
                      ],
                      onChanged: _running ? null : (v) => setState(() => _bitrate = v ?? 64),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text('语速 ${_speed.toStringAsFixed(2)}×',
                      style: TextStyle(fontSize: 11.5, color: fg.withAlpha(170))),
                  Expanded(
                    child: Slider(
                      value: _speed.clamp(0.75, 2.0).toDouble(),
                      min: 0.75,
                      max: 2.0,
                      divisions: 25,
                      onChanged: _running ? null : (v) => setState(() => _speed = v),
                    ),
                  ),
                  Text('并发 $_threads', style: TextStyle(fontSize: 11.5, color: fg.withAlpha(170))),
                  SizedBox(
                    width: 100,
                    child: Slider(
                      value: _threads.toDouble(),
                      min: 1,
                      max: 8,
                      divisions: 7,
                      onChanged: _running ? null : (v) => setState(() => _threads = v.round()),
                    ),
                  ),
                ],
              ),
              Text(
                '第 ${_from + 1} → ${_to + 1} 句，共 ${math.max(0, _to - _from + 1)} 句 / 约 $_chars 字',
                style: TextStyle(fontSize: 11.5, color: fg.withAlpha(170)),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Text('某句失败时', style: TextStyle(fontSize: 11.5, color: fg.withAlpha(170))),
                  const SizedBox(width: 8),
                  IosSegmented<bool>(
                    items: const <bool, String>{false: '跳过继续', true: '立即停止'},
                    value: _stopOnFailure,
                    onChanged: _running ? (_) {} : (v) => setState(() => _stopOnFailure = v),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '导出与朗读共用并发闸门；欠费 / 格式不对属于确定性失败。'
                '选「跳过继续」时，缺哪几句会在完成后列出句号，音频里这几句是缺失的。',
                style: TextStyle(fontSize: 10.5, color: fg.withAlpha(120)),
              ),
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: fg.withAlpha(10),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  children: [
                    Icon(Icons.insert_drive_file_outlined, size: 16, color: fg.withAlpha(150)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(_fileName,
                          maxLines: 2, style: TextStyle(fontSize: 11.5, color: fg.withAlpha(190))),
                    ),
                  ],
                ),
              ),
              if (_running) ...[
                const SizedBox(height: 10),
                LinearProgressIndicator(value: _ratio == 0 ? null : _ratio, minHeight: 3),
                const SizedBox(height: 4),
                Text('已用时 $elapsedText', style: TextStyle(fontSize: 11, color: fg.withAlpha(150))),
              ],
              if (_message.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(_message, style: TextStyle(fontSize: 11.5, color: fg.withAlpha(180))),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (_running)
          TextButton(onPressed: () => setState(() => _cancel = true), child: const Text('取消'))
        else
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
        FilledButton(
          onPressed: _running || _total == 0 ? null : _start,
          child: Text(_running ? '导出中…' : '选择位置并导出'),
        ),
      ],
    );
  }

  int _chapterCount(int index) {
    final book = c.book;
    if (book == null) return 0;
    final r = book.chapterSentenceRange(index);
    return math.max(0, r.$2 - r.$1 + 1);
  }
}
