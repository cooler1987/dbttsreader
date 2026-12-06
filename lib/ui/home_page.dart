part of '../ui.dart';

class HomePage extends StatefulWidget {
  final ReaderController controller;
  const HomePage({super.key, required this.controller});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  ReaderController get c => widget.controller;
  final ItemScrollController _itemScroll = ItemScrollController();
  final ItemPositionsListener _itemPositions = ItemPositionsListener.create();
  final ItemScrollController _outlineScroll = ItemScrollController();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  int _initialPara = 0;
  Map<int, List<int>> _byPara = <int, List<int>>{};
  String? _bookSign;
  int _lastIndex = -1;
  int _lastChapter = -1;
  bool _dragging = false;
  int _sideTab = 0;
  bool _sideOpen = true;
  bool _bmAll = false;
  final Set<int> _collapsed = <int>{};
  int _collapseEpoch = 0;
  String _outlineCacheSign = '';
  List<_OutlineRow> _outlineRows = <_OutlineRow>[];
  Timer? _searchDebounce;
  List<SearchHit>? _hitSource;
  Map<int, List<List<int>>> _hitRanges = <int, List<List<int>>>{};
  String _hitText = '';
  String _lastErrorShown = '';
  @override
  void initState() {
    super.initState();
    _sideOpen = c.config.keepSidebarDocked;
    c.addListener(_onChanged);
    _rebuildParagraphs();
  }

  @override
  void dispose() {
    c.removeListener(_onChanged);
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// 文字色：开关开 → 随背景亮度反转；关 → 用户自选色（旧版这个开关是死的）
  Color _fg() => c.config.autoInvertText
      ? Color(contrastTextOn(c.config.bgColor))
      : Color(c.config.fgColor);
  String _signOf() {
    final b = c.book;
    if (b == null) return '';
    return '${b.id}|${b.ruleSign}|${b.sentences.length}|${b.fullText.length}';
  }

  void _onChanged() {
    final sign = _signOf();
    if (sign != _bookSign) {
      _bookSign = sign;
      _rebuildParagraphs();
      _lastChapter = c.player.chapterIndex;
      _searchCtrl.clear();
      _hitText = '';
    }
    if (c.player.index != _lastIndex) {
      _lastIndex = c.player.index;
      if (c.config.autoCenter) _scrollToCurrent();
    }
    final chapter = c.player.chapterIndex;
    if (chapter != _lastChapter) {
      _lastChapter = chapter;
      _expandAncestors(chapter);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _locateOutline();
      });
    }
    if (!identical(_hitSource, c.searchHits)) {
      _hitSource = null;
      _hitRanges = <int, List<List<int>>>{};
    }
    if (c.lastError.isNotEmpty && c.lastError != _lastErrorShown) {
      _lastErrorShown = c.lastError;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _toast('解析失败：${c.lastError}');
      });
    }
    if (c.lastError.isEmpty) _lastErrorShown = '';
    setState(() {});
  }

  void _rebuildParagraphs() {
    _byPara = <int, List<int>>{};
    _hitRanges = <int, List<List<int>>>{};
    _hitSource = null;
    _outlineCacheSign = '';
    _outlineRows = <_OutlineRow>[];
    final book = c.book;
    if (book == null) return;
    for (var i = 0; i < book.sentences.length; i++) {
      (_byPara[book.sentences[i].para] ??= <int>[]).add(i);
    }
    _initialPara = book.paragraphOfSentence(c.player.index);
  }

  Map<int, List<List<int>>> _hitsFor() {
    final list = c.searchHits;
    if (identical(_hitSource, list)) return _hitRanges;
    _hitSource = list;
    final map = <int, List<List<int>>>{};
    final b = c.book;
    if (b != null) {
      for (final h in list) {
        if (h.sentence < 0 || h.sentence >= b.sentences.length) continue;
        final sent = b.sentences[h.sentence];
        final a = (h.start - sent.start).clamp(0, sent.text.length).toInt();
        final z = (h.end - sent.start).clamp(0, sent.text.length).toInt();
        if (z > a) (map[h.sentence] ??= <List<int>>[]).add(<int>[a, z]);
      }
    }
    _hitRanges = map;
    return map;
  }

  void _jumpToParagraph(int para, {double align = 0.3, bool animate = true}) {
    final book = c.book;
    if (book == null || book.paragraphCount == 0) return;
    final target = para.clamp(0, book.paragraphCount - 1).toInt();
    if (!_itemScroll.isAttached) return;
    if (animate) {
      _itemScroll.scrollTo(
        index: target,
        alignment: align,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    } else {
      _itemScroll.jumpTo(index: target, alignment: align);
    }
  }

  void _scrollToCurrent() {
    final book = c.book;
    if (book == null || book.sentences.isEmpty) return;
    final para = book.paragraphOfSentence(c.player.index);
    for (final pos in _itemPositions.itemPositions.value) {
      if (pos.index == para) return;
    }
    _jumpToParagraph(para, align: 0.32);
  }

  void _scrollToHit(SearchHit hit) {
    final book = c.book;
    if (book == null || book.sentences.isEmpty) return;
    _jumpToParagraph(book.paragraphOfSentence(hit.sentence), align: 0.28);
  }

  bool _isWs(String ch) {
    final u = ch.codeUnitAt(0);
    return u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0D || u == 0x3000 || u == 0xA0;
  }

  /// 句间空白按原样渲染（换行/Tab 换成空格，长度 1:1，点击映射才不会错位）
  String _gapText(String raw) =>
      raw.replaceAll('\n', ' ').replaceAll('\r', ' ').replaceAll('\t', ' ');

  /// 点击映射与渲染同源：渲染的是全文原始区间，所以直接用全局偏移找句子
  int? _sentenceAt(
    Offset local,
    double width,
    TextStyle style,
    List<TextSpan> spans,
    List<int> idxs,
    int paraStart,
  ) {
    final painter = TextPainter(
      text: TextSpan(style: style, children: spans),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: null,
    )..layout(maxWidth: width);
    final pos = painter.getPositionForOffset(local);
    painter.dispose();
    final book = c.book;
    if (book == null || idxs.isEmpty) return null;
    final global = paraStart + pos.offset;
    for (final i in idxs) {
      if (global < book.sentences[i].end) return i;
    }
    return idxs.last;
  }

  // ── 搜索 ───────────────────────────────────────────────
  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 220), () {
      final count = c.search(value);
      setState(() => _hitText = value.trim().isEmpty ? '' : '$count 处');
      if (count == 0 && value.trim().isNotEmpty) _toast('没有找到「$value」');
      if (count >= 2000) _toast('结果过多，只保留前 2000 处，请把关键词写长一点');
    });
  }

  void _searchSubmit(String value) {
    _searchDebounce?.cancel();
    final count = c.search(value);
    setState(() => _hitText = value.trim().isEmpty ? '' : '$count 处');
    if (count == 0) {
      if (value.trim().isNotEmpty) _toast('没有找到「$value」');
      return;
    }
    if (count >= 2000) _toast('结果过多，只保留前 2000 处，请把关键词写长一点');
    c.gotoHit(c.nearestHitIndex(), autoplay: false);
    _afterHit();
  }

  void _stepHit(int delta) {
    if (c.searchHits.isEmpty) return;
    if (delta < 0) {
      c.searchPrev();
    } else {
      c.searchNext();
    }
    _afterHit();
  }

  void _afterHit() {
    final hit = c.searchCursor >= 0 && c.searchCursor < c.searchHits.length ? c.searchHits[c.searchCursor] : null;
    if (hit != null) _scrollToHit(hit);
    setState(() {
      if (c.searchHits.isNotEmpty && c.searchCursor >= 0) {
        _hitText = '${c.searchCursor + 1}/${c.searchHits.length}';
      }
    });
  }

  void _showSearchResults() {
    final hits = c.searchHits;
    if (hits.isEmpty) {
      _toast('没有搜索结果');
      return;
    }
    final book = c.book;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('搜索结果（${hits.length} 处）'),
        content: SizedBox(
          width: 580,
          height: 520,
          child: ListView.builder(
            itemCount: hits.length,
            itemBuilder: (_, i) {
              final h = hits[i];
              final chapter = book == null ? -1 : book.chapterIndexAt(h.start);
              final chapterTitle = chapter >= 0 && book != null ? book.chapters[chapter].title : '未知章节';
              return ListTile(
                dense: true,
                selected: i == c.searchCursor,
                leading: Text('${i + 1}', style: const TextStyle(fontSize: 11)),
                title: Text(h.preview,
                    maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5)),
                subtitle: Text('$chapterTitle · 第 ${h.sentence + 1} 句',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10.5)),
                onTap: () {
                  c.gotoHit(i, autoplay: false);
                  Navigator.pop(ctx);
                  _afterHit();
                },
              );
            },
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭'))],
      ),
    );
  }

  // ── 复制 / 提示 ─────────────────────────────────────────
  void _toast(String message) {
    if (!mounted) return;
    IosToast.show(context, message);
  }

  Future<void> _copyPlain(String text, String label) async {
    if (text.trim().isEmpty) {
      _toast('没有可复制的内容');
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    _toast('已复制$label，共 ${text.length} 字');
  }

  /// 多选时只批量入架，不逐本切换当前书（避免"选了 5 本只看到第 5 本"）
  Future<void> _pickFile() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择 TXT / Markdown / EPUB / DOCX（直接读取原文件，不复制）',
      type: FileType.custom,
      allowedExtensions: ['txt', 'md', 'markdown', 'epub', 'docx'],
      allowMultiple: true,
    );
    if (result == null) return;
    final paths = result.files.map((f) => f.path).whereType<String>().toList();
    if (paths.isEmpty) return;
    if (paths.length == 1) {
      await c.openPath(paths.first);
      return;
    }
    final n = await c.addFiles(paths);
    if (mounted) _toast('已加入 $n 本到书架（未切换当前阅读）');
  }

  Future<void> _importClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.trim().isEmpty) {
      _toast('剪贴板没有文本');
      return;
    }
    await c.openText(text);
  }

  // ── 弹窗入口 ───────────────────────────────────────────
  Future<void> _showAddBookmark() async {
    if (c.book == null) {
      _toast('先打开一本书');
      return;
    }
    await showIosSheet<void>(
      context,
      builder: (_) => BookmarkEditSheet(controller: c),
    );
    if (mounted) setState(() => _sideTab = 2);
  }

  Future<void> _openSettings() async {
    await showDialog<void>(context: context, builder: (_) => SettingsDialog(controller: c));
    if (mounted) setState(() {});
  }

  Future<void> _showVoicePicker() async {
    await showDialog<void>(context: context, builder: (_) => VoicePickerDialog(controller: c));
    if (mounted) setState(() {});
  }

  /// 导出对话框禁止点遮罩关闭：否则任务会被丢到后台继续烧额度
  Future<void> _exportMp3() async {
    final book = c.book;
    if (book == null || book.sentences.isEmpty) {
      _toast('先打开一本书');
      return;
    }
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ExportDialog(controller: c),
    );
  }

  /// 语速：拖动只改本地显示，松手才提交（旧版每 tick 重启播放 + 清缓存 + 重新合成）
  void _showSpeedMenu() {
    showDialog<void>(
      context: context,
      builder: (ctx) {
        var value = c.player.speed;
        return StatefulBuilder(
          builder: (ctx, setLocal) => AlertDialog(
            title: Text('语速 ${value.toStringAsFixed(2)}x'),
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Slider(
                    value: value.clamp(0.5, 3.0).toDouble(),
                    min: 0.5,
                    max: 3.0,
                    divisions: 50,
                    label: '${value.toStringAsFixed(2)}x',
                    onChanged: (v) => setLocal(() => value = v),
                    onChangeEnd: (v) => c.setSpeed(v),
                  ),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final v in [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0])
                        ActionChip(
                          label: Text('${v}x', style: const TextStyle(fontSize: 11)),
                          onPressed: () {
                            setLocal(() => value = v);
                            c.setSpeed(v);
                          },
                        ),
                    ],
                  ),
                ],
              ),
            ),
            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('完成'))],
          ),
        );
      },
    );
  }

  /// 音质：默认 64kbps，可选 128kbps
  void _showBitrateMenu() {
    final current = normalizeBitrate(c.config.activeEngine?.bitrate ?? 64);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('音质（MP3 码率）'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final b in audioBitrateChoices)
                RadioListTile<int>(
                  dense: true,
                  value: b,
                  groupValue: current,
                  title: Text('$b kbps', style: const TextStyle(fontSize: 13)),
                  subtitle: Text(b == 64 ? '默认 · 体积更小，语音足够清晰' : '更高码率 · 体积约翻倍',
                      style: const TextStyle(fontSize: 11)),
                  onChanged: (v) {
                    Navigator.pop(ctx);
                    if (v != null) {
                      c.setAudioBitrate(v);
                      _toast('音质已切换为 $v kbps');
                    }
                  },
                ),
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text('对当前引擎生效；导出对话框里可单独指定。',
                    style: TextStyle(fontSize: 11, color: Colors.black45)),
              ),
            ],
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭'))],
      ),
    );
  }

  void _showSleepMenu() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('定时停止'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('当前：${c.player.sleepLabel}', style: const TextStyle(fontSize: 12.5)),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final m in [5, 10, 15, 30, 45, 60])
                  ActionChip(
                    label: Text('$m 分钟'),
                    onPressed: () {
                      c.player.setSleepCountdown(Duration(minutes: m));
                      Navigator.pop(ctx);
                    },
                  ),
                ActionChip(
                  label: const Text('读完本章'),
                  onPressed: () {
                    c.player.setSleepChapterEnd();
                    Navigator.pop(ctx);
                  },
                ),
                ActionChip(
                  label: const Text('关闭'),
                  onPressed: () {
                    c.player.cancelSleep();
                    Navigator.pop(ctx);
                  },
                ),
              ],
            ),
          ],
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭'))],
      ),
    );
  }

  // ── 快捷键 ─────────────────────────────────────────────
  bool _isTyping() {
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null) return false;
    if (focus.context?.widget is EditableText) return true;
    return focus.context?.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  void _kb(VoidCallback action) {
    if (_isTyping()) return;
    // 有对话框/弹窗在最上层时，空格与方向键交给弹窗，不再误触播放
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    action();
  }

  void _toggleSide() {
    setState(() {
      _sideOpen = !_sideOpen;
      if (!_sideOpen) _sideTab = 0;
    });
    c.setSidebarOpen(_sideOpen);
  }

  // ── 主构建 ─────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final bg = Color(c.config.bgColor);
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.space): () => _kb(() {
              if (c.book != null) c.player.toggle();
            }),
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _kb(() {
              if (c.book != null) c.player.previous();
            }),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _kb(() {
              if (c.book != null) c.player.next();
            }),
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
          if (c.book != null) _searchFocus.requestFocus();
        },
        const SingleActivator(LogicalKeyboardKey.keyO, control: true): _pickFile,
        const SingleActivator(LogicalKeyboardKey.keyB, control: true): () {
          if (c.book != null) _showAddBookmark();
        },
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: bg,
          body: DropTarget(
            onDragEntered: (_) => setState(() => _dragging = true),
            onDragExited: (_) => setState(() => _dragging = false),
            onDragDone: (detail) async {
              setState(() => _dragging = false);
              final accepted = <String>[];
              for (final file in detail.files) {
                final ext = p.extension(file.path).toLowerCase();
                if (['.txt', '.md', '.markdown', '.epub', '.docx'].contains(ext)) {
                  accepted.add(file.path);
                } else {
                  _toast('不支持的格式：$ext');
                }
              }
              if (accepted.isEmpty) return;
              if (accepted.length == 1) {
                await c.openPath(accepted.first);
              } else {
                final n = await c.addFiles(accepted);
                if (mounted) _toast('已加入 $n 本到书架（未切换当前阅读）');
              }
            },
            child: Stack(
              children: [
                Column(
                  children: [
                    _buildTopBar(),
                    if (c.loading) const LinearProgressIndicator(minHeight: 2),
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final narrow = constraints.maxWidth < 900;
                          return Row(
                            children: [
                              if (_sideOpen)
                                SizedBox(width: narrow ? 236 : 280, child: _buildSidePanel(narrow: narrow)),
                              if (!_sideOpen) _buildSideRail(),
                              Expanded(child: _buildReader()),
                            ],
                          );
                        },
                      ),
                    ),
                    if (c.book != null) _buildControlBar(),
                  ],
                ),
                if (_dragging)
                  Positioned.fill(
                    child: Container(
                      color: Color(blendColor(c.config.fgColor, c.config.bgColor, 0.25)),
                      alignment: Alignment.center,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 22),
                        decoration: BoxDecoration(
                          color: Color(c.config.bgColor),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: _fg().withAlpha(40)),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.file_download_outlined, size: 40, color: _fg()),
                            const SizedBox(height: 10),
                            Text('松手即可打开（直接读取原文件，不复制）',
                                style: TextStyle(fontSize: 14, color: _fg())),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ── 顶栏 ───────────────────────────────────────────────
  Widget _buildTopBar() {
    final fg = _fg();
    final subtle = fg.withAlpha(150);
    final book = c.book;
    final hitCount = c.searchHits.length;
    final width = MediaQuery.sizeOf(context).width;
    final narrow = width < 980;
    final tiny = width < 780;
    final ios = IosPalette.from(c.config.bgColor);
    return Container(
      height: 56,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: ios.card,
        border: Border(bottom: BorderSide(color: ios.separator, width: 0.5)),
      ),
      child: Row(
        children: [
          _iconButton(
            icon: _sideOpen ? Icons.view_sidebar_outlined : Icons.view_sidebar,
            tooltip: _sideOpen ? '收起侧栏' : '展开侧栏',
            color: subtle,
            onTap: _toggleSide,
          ),
          const SizedBox(width: 2),
          IconButton(
            icon: const Icon(Icons.menu_book_outlined, size: 20),
            tooltip: '打开文件（Ctrl+O）',
            color: subtle,
            onPressed: _pickFile,
          ),
          if (!tiny)
            IconButton(
              icon: const Icon(Icons.content_paste_go_outlined, size: 20),
              tooltip: '读取剪贴板',
              color: subtle,
              onPressed: _importClipboard,
            ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              book == null ? 'TTS 朗读器 · 阅读记录' : book.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
                color: fg.withAlpha(235),
              ),
            ),
          ),
          SizedBox(
            width: narrow ? 168 : 232,
            height: 34,
            child: TextField(
              controller: _searchCtrl,
              focusNode: _searchFocus,
              onChanged: _onSearchChanged,
              onSubmitted: _searchSubmit,
              style: TextStyle(fontSize: 12.5, color: fg),
              decoration: InputDecoration(
                isDense: true,
                hintText: narrow ? '搜索（Ctrl+F）' : '全文搜索（回车定位）',
                hintStyle: TextStyle(fontSize: 12, color: fg.withAlpha(110)),
                prefixIcon: Icon(Icons.search, size: 17, color: subtle),
                suffixIcon: hitCount == 0
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.list_alt, size: 17),
                        tooltip: '全部结果',
                        onPressed: _showSearchResults,
                      ),
                filled: true,
                fillColor: fg.withAlpha(10),
                contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: IosPalette.from(c.config.bgColor).accent.withAlpha(120)),
                ),
              ),
            ),
          ),
          if (!tiny)
            SizedBox(
              width: 74,
              child: Center(
                child: Text(
                  hitCount == 0 ? _hitText : '${c.searchCursor < 0 ? 0 : c.searchCursor + 1}/$hitCount',
                  style: TextStyle(fontSize: 11.5, color: subtle),
                ),
              ),
            ),
          _iconButton(icon: Icons.keyboard_arrow_up, tooltip: '上一处', color: subtle, onTap: () => _stepHit(-1)),
          _iconButton(icon: Icons.keyboard_arrow_down, tooltip: '下一处', color: subtle, onTap: () => _stepHit(1)),
          const SizedBox(width: 6),
          _iconButton(
            icon: Icons.bookmark_add_outlined,
            tooltip: '添加书签（Ctrl+B）',
            color: subtle,
            onTap: book == null ? null : _showAddBookmark,
          ),
          _iconButton(
            icon: Icons.audio_file_outlined,
            tooltip: '导出 MP3（可选起止 / 音质）',
            color: subtle,
            onTap: book == null ? null : _exportMp3,
          ),
          _iconButton(icon: Icons.tune, tooltip: '设置', color: subtle, onTap: _openSettings),
        ],
      ),
    );
  }

  Widget _iconButton({
    required IconData icon,
    required String tooltip,
    required Color color,
    VoidCallback? onTap,
  }) {
    return IconButton(
      icon: Icon(icon, size: 19),
      tooltip: tooltip,
      color: color,
      visualDensity: VisualDensity.compact,
      onPressed: onTap,
    );
  }

  // ── 侧栏 ───────────────────────────────────────────────
  Widget _buildSideRail() {
    final fg = _fg();
    return Container(
      width: 46,
      decoration: BoxDecoration(
        color: Color(blendColor(c.config.fgColor, c.config.bgColor, 0.04)),
        border: Border(right: BorderSide(color: fg.withAlpha(18))),
      ),
      child: Column(
        children: [
          const SizedBox(height: 8),
          _railButton(Icons.bookmarks_outlined, '书架', 0, fg),
          _railButton(Icons.format_list_bulleted, '大纲', 1, fg),
          _railButton(Icons.turned_in_not, '书签', 2, fg),
        ],
      ),
    );
  }

  Widget _railButton(IconData icon, String tooltip, int tab, Color fg) {
    final active = _sideTab == tab;
    return IconButton(
      icon: Icon(icon, size: 19),
      tooltip: tooltip,
      color: fg.withAlpha(active ? 235 : 130),
      visualDensity: VisualDensity.compact,
      onPressed: () {
        setState(() {
          _sideTab = tab;
          _sideOpen = true;
        });
        c.setSidebarOpen(true);
      },
    );
  }

  Widget _buildSidePanel({bool narrow = false}) {
    final fg = _fg();
    return Container(
      decoration: BoxDecoration(
        color: Color(blendColor(c.config.fgColor, c.config.bgColor, 0.03)),
        border: Border(right: BorderSide(color: fg.withAlpha(18))),
      ),
      child: Column(
        children: [
          SizedBox(
            height: 40,
            child: Row(
              children: [
                for (final entry in const [
                  (0, '书架', Icons.bookmarks_outlined),
                  (1, '大纲', Icons.format_list_bulleted),
                  (2, '书签', Icons.turned_in_not),
                ])
                  Expanded(child: _sideTabButton(entry.$1, entry.$2, entry.$3, fg)),
                IconButton(
                  icon: const Icon(Icons.keyboard_arrow_left, size: 18),
                  tooltip: '收起侧栏',
                  visualDensity: VisualDensity.compact,
                  color: fg.withAlpha(140),
                  onPressed: _toggleSide,
                ),
              ],
            ),
          ),
          Divider(height: 1, color: fg.withAlpha(18)),
          Expanded(
            child: IndexedStack(
              index: _sideTab,
              children: [
                _buildShelf(fg),
                _buildOutline(fg),
                _buildBookmarkList(fg),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _sideTabButton(int tab, String label, IconData icon, Color fg) {
    final active = _sideTab == tab;
    return InkWell(
      onTap: () => setState(() => _sideTab = tab),
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: active ? Color(c.config.highlightColor) : Colors.transparent,
              width: 2,
            ),
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 14, color: fg.withAlpha(active ? 230 : 130)),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: fg.withAlpha(active ? 230 : 130),
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── 书架（全名 / 后缀 / 路径 / 大小） ─────────────────────
  Widget _buildShelf(Color fg) {
    final entries = c.shelf;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
          child: Row(
            children: [
              Text('共 ${entries.length} 本', style: TextStyle(fontSize: 11.5, color: fg.withAlpha(140))),
              const Spacer(),
              TextButton.icon(
                onPressed: _pickFile,
                icon: const Icon(Icons.add, size: 15),
                label: const Text('添加', style: TextStyle(fontSize: 11.5)),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: entries.isEmpty
              ? Center(
                  child: Text('把书拖进来，或点顶部「打开文件」',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12, color: fg.withAlpha(130))),
                )
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 24),
                  itemCount: entries.length,
                  itemBuilder: (_, i) => _shelfRow(entries[i], fg),
                ),
        ),
      ],
    );
  }

  String _fmtTime(String iso) {
    if (iso.isEmpty) return '未读';
    final t = DateTime.tryParse(iso);
    if (t == null) return '未读';
    String two(int v) => v < 10 ? '0$v' : '$v';
    return '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  String _fmtSize(BookEntry e) => e.size > 0 ? formatFileSize(e.size) : '大小未知';
  Widget _shelfRow(BookEntry entry, Color fg) {
    final active = c.book?.id == entry.id;
    final percent = (entry.progress * 100).toStringAsFixed(0);
    return InkWell(
      onTap: () => c.openShelf(entry),
      onSecondaryTap: () => _shelfMenu(entry),
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
        decoration: BoxDecoration(
          color: active ? Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.30)) : null,
          border: Border(bottom: BorderSide(color: fg.withAlpha(12))),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 30,
              height: 34,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: fg.withAlpha(14),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                (entry.ext.isEmpty ? entry.format : entry.ext).toUpperCase(),
                style: TextStyle(fontSize: 8.5, fontWeight: FontWeight.w700, color: fg.withAlpha(170)),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Tooltip(
                    message: entry.path.isEmpty ? entry.title : entry.path,
                    child: Text(
                      entry.fileName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.3,
                        color: fg.withAlpha(230),
                        fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    entry.dirPath.isEmpty ? '（无路径）' : entry.dirPath,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 9.5, color: fg.withAlpha(110)),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '${_fmtSize(entry)} · $percent% · ${_fmtTime(entry.lastReadAt)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 9.5, color: fg.withAlpha(140)),
                  ),
                  const SizedBox(height: 4),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: entry.progress,
                      minHeight: 2.5,
                      backgroundColor: fg.withAlpha(20),
                      valueColor: AlwaysStoppedAnimation<Color>(Color(c.config.highlightColor)),
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.more_vert, size: 16),
              color: fg.withAlpha(130),
              visualDensity: VisualDensity.compact,
              onPressed: () => _shelfMenu(entry),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _shelfMenu(BookEntry entry) async {
    final selected = await showMenu<String>(
      context: context,
      position: const RelativeRect.fromLTRB(200, 200, 0, 0),
      items: const [
        PopupMenuItem(value: 'open', child: _MenuRow(icon: Icons.play_circle_outline, label: '打开')),
        PopupMenuItem(value: 'path', child: _MenuRow(icon: Icons.copy_all_outlined, label: '复制完整路径')),
        PopupMenuItem(value: 'folder', child: _MenuRow(icon: Icons.folder_open, label: '打开所在目录')),
        PopupMenuItem(value: 'rename', child: _MenuRow(icon: Icons.edit_outlined, label: '重命名')),
        PopupMenuItem(value: 'remove', child: _MenuRow(icon: Icons.delete_outline, label: '从书架移除')),
      ],
    );
    if (!mounted || selected == null) return;
    switch (selected) {
      case 'open':
        await c.openShelf(entry);
        break;
      case 'path':
        await _copyPlain(entry.path, '路径');
        break;
      case 'folder':
        if (entry.dirPath.isNotEmpty) {
          if (Platform.isWindows) {
            await Process.run('explorer', [entry.dirPath]);
          } else {
            await Process.run('xdg-open', [entry.dirPath]);
          }
        }
        break;
      case 'rename':
        final ctrl = TextEditingController(text: entry.title);
        final name = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('重命名'),
            content: TextField(controller: ctrl, autofocus: true),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('确定')),
            ],
          ),
        );
        if (name != null && name.trim().isNotEmpty) c.renameBook(entry.id, name.trim());
        break;
      case 'remove':
        c.forgetBook(entry.id);
        break;
    }
    setState(() {});
  }

  // ── 大纲（懒构建） ─────────────────────────────────────
  List<_OutlineNode> _outlineNodes(ParsedBook book) {
    final roots = <_OutlineNode>[];
    final stack = <_OutlineNode>[];
    for (var i = 0; i < book.chapters.length; i++) {
      final node = _OutlineNode(i, book.chapters[i].level);
      while (stack.isNotEmpty && stack.last.level >= node.level) {
        stack.removeLast();
      }
      if (stack.isEmpty) {
        roots.add(node);
      } else {
        stack.last.children.add(node);
      }
      stack.add(node);
    }
    return roots;
  }

  /// 拍平成行列表 + ListView.builder：千章书不再每读一句重建几千个 InkWell
  List<_OutlineRow> _flattenOutline(ParsedBook book) {
    final sign = '${_signOf()}|$_collapseEpoch';
    if (sign == _outlineCacheSign) return _outlineRows;
    _outlineCacheSign = sign;
    final rows = <_OutlineRow>[];
    void walk(List<_OutlineNode> nodes, int depth) {
      for (final n in nodes) {
        final hasKids = n.children.isNotEmpty;
        final collapsed = _collapsed.contains(n.index);
        rows.add(_OutlineRow(n.index, depth, hasKids, collapsed));
        if (hasKids && !collapsed) walk(n.children, depth + 1);
      }
    }

    walk(_outlineNodes(book), 0);
    _outlineRows = rows;
    return rows;
  }

  void _expandAncestors(int chapter) {
    final book = c.book;
    if (book == null || chapter < 0 || chapter >= book.chapters.length) return;
    var level = book.chapters[chapter].level;
    var changed = false;
    for (var i = chapter - 1; i >= 0 && level > 1; i--) {
      if (book.chapters[i].level < level) {
        if (_collapsed.remove(i)) changed = true;
        level = book.chapters[i].level;
      }
    }
    if (changed) _collapseEpoch++;
  }

  void _locateOutline() {
    final book = c.book;
    if (book == null || book.chapters.isEmpty) return;
    final current = c.player.chapterIndex;
    if (current < 0) return;
    final rows = _flattenOutline(book);
    var rowIndex = -1;
    for (var i = 0; i < rows.length; i++) {
      if (rows[i].index == current) {
        rowIndex = i;
        break;
      }
    }
    if (rowIndex < 0 || !_outlineScroll.isAttached) return;
    _outlineScroll.scrollTo(
      index: rowIndex,
      alignment: 0.3,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  Widget _buildOutline(Color fg) {
    final book = c.book;
    if (book == null || book.chapters.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            book == null ? '先打开一本书' : '没有识别到章节\n可在设置里调整断句与标题规则',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: fg.withAlpha(130), height: 1.5),
          ),
        ),
      );
    }
    final rows = _flattenOutline(book);
    final current = c.player.chapterIndex;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
          child: Row(
            children: [
              Text('${book.chapters.length} 个章节', style: TextStyle(fontSize: 11.5, color: fg.withAlpha(140))),
              const Spacer(),
              TextButton.icon(
                onPressed: () {
                  final ch = c.player.chapterIndex;
                  if (ch >= 0 && ch < book.chapters.length) {
                    c.player.jumpTo(book.sentenceIndexAt(book.chapterCharStart(ch)), autoplay: false);
                    _jumpToParagraph(book.chapters[ch].start, align: 0.04);
                  }
                  _expandAncestors(ch);
                  setState(() {});
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _locateOutline();
                  });
                },
                icon: const Icon(Icons.my_location, size: 13),
                label: const Text('定位', style: TextStyle(fontSize: 11)),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: fg.withAlpha(16)),
        Expanded(
          child: ScrollablePositionedList.builder(
            itemScrollController: _outlineScroll,
            padding: const EdgeInsets.only(top: 4, bottom: 32),
            itemCount: rows.length,
            itemBuilder: (_, i) => _outlineRowWidget(book, rows[i], current, fg),
          ),
        ),
      ],
    );
  }

  Widget _outlineRowWidget(ParsedBook book, _OutlineRow row, int current, Color fg) {
    final ch = book.chapters[row.index];
    final active = row.index == current;
    final fontSize = row.depth == 0 ? 12.5 : (row.depth == 1 ? 12.0 : 11.5);
    return InkWell(
      onTap: () {
        c.player.jumpTo(book.sentenceIndexAt(book.chapterCharStart(row.index)), autoplay: false);
        _jumpToParagraph(ch.start, align: 0.04);
        setState(() {});
      },
      child: Container(
        margin: const EdgeInsets.fromLTRB(6, 1, 6, 1),
        padding: EdgeInsets.fromLTRB(4 + math.min(row.depth, 4) * 11, 5, 6, 5),
        decoration: BoxDecoration(
          color: active ? Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.45)) : null,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 16,
              child: row.hasKids
                  ? InkWell(
                      onTap: () => setState(() {
                        if (!_collapsed.remove(row.index)) _collapsed.add(row.index);
                        _collapseEpoch++;
                      }),
                      child: Icon(
                        row.collapsed ? Icons.chevron_right : Icons.expand_more,
                        size: 15,
                        color: fg.withAlpha(140),
                      ),
                    )
                  : (row.depth > 0
                      ? Center(
                          child: Container(
                            width: 3,
                            height: 3,
                            decoration: BoxDecoration(color: fg.withAlpha(90), shape: BoxShape.circle),
                          ),
                        )
                      : null),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                ch.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: fontSize,
                  height: 1.32,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  color: fg.withAlpha(active ? 235 : 200),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBookmarkList(Color fg) {
    final p = IosPalette.from(c.config.bgColor);
    final items = _bmAll ? c.allBookmarks : c.currentBookmarks;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
          child: Row(
            children: [
              IosSegmented<bool>(
                items: const <bool, String>{false: '本书', true: '全部'},
                value: _bmAll,
                onChanged: (v) => setState(() => _bmAll = v),
              ),
              const Spacer(),
              IosPill(
                label: '添加',
                icon: Icons.bookmark_add_outlined,
                color: p.accent,
                onTap: c.book == null ? null : _showAddBookmark,
              ),
            ],
          ),
        ),
        Expanded(
          child: items.isEmpty
              ? Center(
                  child: Text(
                    c.book == null && !_bmAll
                        ? '先打开一本书'
                        : '还没有书签\n读到哪里按 Ctrl+B 或点顶栏书签按钮',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: fg.withAlpha(130), height: 1.6),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 24),
                  itemCount: items.length,
                  itemBuilder: (_, i) {
                    final b = items[i];
                    final color = b.color == 0 ? c.config.highlightColor : b.color;
                    return InkWell(
                      onTap: () async {
                        await c.openBookmark(b);
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted) _scrollToCurrent();
                        });
                        if (mounted) setState(() {});
                      },
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(12, 9, 4, 9),
                        decoration: BoxDecoration(
                          border: Border(bottom: BorderSide(color: fg.withAlpha(12))),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Icon(
                                b.pinned ? Icons.push_pin_rounded : Icons.bookmark_rounded,
                                size: 15,
                                color: Color(color).withAlpha(220),
                              ),
                            ),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    b.displayTitle,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      height: 1.35,
                                      fontWeight: FontWeight.w600,
                                      color: fg.withAlpha(225),
                                    ),
                                  ),
                                  if (b.subtitle.isNotEmpty) ...[
                                    const SizedBox(height: 3),
                                    Text(
                                      _bmAll ? '${b.bookTitle} · ${b.subtitle}' : b.subtitle,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 10.5, height: 1.3, color: fg.withAlpha(130)),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            CupertinoButton(
                              padding: EdgeInsets.zero,
                              minSize: 26,
                              onPressed: () async {
                                await showIosSheet<void>(
                                  context,
                                  builder: (_) => BookmarkEditSheet(controller: c, bookmark: b),
                                );
                                if (mounted) setState(() {});
                              },
                              child: Icon(Icons.more_horiz_rounded, size: 16, color: fg.withAlpha(120)),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  // ── 正文 / 阅读记录首页 ─────────────────────────────────
  Widget _buildReader() {
    final book = c.book;
    final fg = _fg();
    if (book == null) return _buildLibrary(fg);
    if (c.loading) {
      return Center(child: Text('解析中…', style: TextStyle(fontSize: 13, color: fg.withAlpha(150))));
    }
    final hits = _hitsFor();
    final sideWidth = math.max(24.0, (MediaQuery.sizeOf(context).width - 940) / 2);
    final list = ScrollablePositionedList.builder(
      key: ValueKey('reader_${book.id}_${book.ruleSign}'),
      itemCount: book.paragraphCount,
      itemScrollController: _itemScroll,
      itemPositionsListener: _itemPositions,
      initialScrollIndex: _initialPara.clamp(0, math.max(0, book.paragraphCount - 1)).toInt(),
      initialAlignment: 0.0,
      padding: EdgeInsets.fromLTRB(sideWidth, 18, sideWidth + 24, 96),
      itemBuilder: (context, i) => LayoutBuilder(
        builder: (ctx, cons) => _buildParagraph(i, fg, hits, cons.maxWidth),
      ),
    );
    return Stack(
      children: [
        Positioned.fill(child: list),
        Positioned(
          top: 10,
          bottom: 10,
          right: 3,
          child: _ProgressRail(
            controller: c,
            color: fg,
            accent: Color(c.config.highlightColor),
            onDragPreview: (offset) {
              // 拖动过程只滚动正文，不发起任何合成（拖着进度条不会疯狂计费）
              _jumpToParagraph(book.paragraphIndexAtOffset(offset), align: 0.3, animate: false);
            },
            onSeek: (offset) {
              final idx = book.sentenceIndexAt(offset);
              c.player.jumpTo(idx, autoplay: c.player.playing);
              _jumpToParagraph(book.paragraphOfSentence(idx), align: 0.3, animate: false);
              setState(() {});
            },
          ),
        ),
      ],
    );
  }

  /// 启动后主界面：看书记录列表（按最近阅读排序），直接读原路径，不复制书籍
  Widget _buildLibrary(Color fg) {
    final entries = List<BookEntry>.from(c.shelf)
      ..sort((a, b) {
        final x = a.lastReadAt.isEmpty ? '0' : a.lastReadAt;
        final y = b.lastReadAt.isEmpty ? '0' : b.lastReadAt;
        return y.compareTo(x);
      });
    final lastId = c.config.lastBookId;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 18, 24, 8),
          child: Row(
            children: [
              Icon(Icons.auto_stories_outlined, size: 22, color: fg.withAlpha(160)),
              const SizedBox(width: 10),
              Text('阅读记录',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: fg.withAlpha(230))),
              const SizedBox(width: 10),
              Text('${entries.length} 本', style: TextStyle(fontSize: 12, color: fg.withAlpha(130))),
              const Spacer(),
              OutlinedButton.icon(
                onPressed: _pickFile,
                icon: const Icon(Icons.folder_open, size: 16),
                label: const Text('打开文件', style: TextStyle(fontSize: 12)),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: _importClipboard,
                icon: const Icon(Icons.content_paste_go_outlined, size: 16),
                label: const Text('读取剪贴板', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 10),
          child: Text(
            '书籍直接读取原始路径，不复制到软件目录；本地只保存配置、日志与解析缓存。'
            '快捷键：空格 播放/暂停 · ←/→ 上/下一句 · Ctrl+F 搜索 · Ctrl+O 打开 · Ctrl+B 书签',
            style: TextStyle(fontSize: 11.5, color: fg.withAlpha(120), height: 1.5),
          ),
        ),
        Divider(height: 1, color: fg.withAlpha(16)),
        Expanded(
          child: entries.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.file_download_outlined, size: 46, color: fg.withAlpha(90)),
                      const SizedBox(height: 14),
                      Text('把 TXT / MD / EPUB / DOCX 拖进来，或点右上角打开',
                          style: TextStyle(fontSize: 13, color: fg.withAlpha(150))),
                      const SizedBox(height: 6),
                      Text('支持章回体识别 · 多引擎朗读 · 区间导出 MP3',
                          style: TextStyle(fontSize: 11.5, color: fg.withAlpha(110))),
                    ],
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
                  itemCount: entries.length,
                  itemBuilder: (_, i) => _recordCard(entries[i], fg, entries[i].id == lastId),
                ),
        ),
      ],
    );
  }

  Widget _recordCard(BookEntry entry, Color fg, bool isLast) {
    final percent = (entry.progress * 100).toStringAsFixed(1);
    final missing = entry.path.isNotEmpty && !File(entry.path).existsSync();
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: Color(blendColor(c.config.fgColor, c.config.bgColor, isLast ? 0.07 : 0.035)),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isLast ? Color(c.config.highlightColor).withAlpha(120) : fg.withAlpha(16),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: missing ? () => _toast('文件已不存在：${entry.path}') : () => c.openShelf(entry),
        onSecondaryTap: () => _shelfMenu(entry),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 44,
                height: 52,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: fg.withAlpha(14),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  (entry.ext.isEmpty ? entry.format : entry.ext).toUpperCase(),
                  style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: fg.withAlpha(180)),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        if (isLast) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: Color(c.config.highlightColor).withAlpha(70),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text('继续上次',
                                style: TextStyle(fontSize: 9.5, color: fg.withAlpha(210))),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Expanded(
                          child: Tooltip(
                            message: entry.path,
                            child: Text(
                              entry.fileName,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                height: 1.3,
                                fontWeight: FontWeight.w600,
                                color: fg.withAlpha(missing ? 130 : 235),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Icon(Icons.folder_outlined, size: 12, color: fg.withAlpha(110)),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            entry.dirPath.isEmpty ? '（无路径）' : entry.dirPath,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, color: fg.withAlpha(120)),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 10,
                      runSpacing: 3,
                      children: [
                        _metaChip(fg, Icons.sd_storage_outlined, _fmtSize(entry)),
                        _metaChip(fg, Icons.text_fields, '约 ${entry.totalChars} 字'),
                        _metaChip(fg, Icons.pie_chart_outline, '$percent%'),
                        _metaChip(fg, Icons.schedule, _fmtTime(entry.lastReadAt)),
                        if (missing) _metaChip(fg, Icons.error_outline, '文件已移动或删除'),
                      ],
                    ),
                    const SizedBox(height: 7),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(2),
                      child: LinearProgressIndicator(
                        value: entry.progress,
                        minHeight: 3,
                        backgroundColor: fg.withAlpha(20),
                        valueColor: AlwaysStoppedAnimation<Color>(Color(c.config.highlightColor)),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                children: [
                  FilledButton.tonalIcon(
                    onPressed: missing ? null : () => c.openShelf(entry),
                    icon: const Icon(Icons.play_arrow, size: 16),
                    label: Text(entry.progress > 0 ? '继续' : '开始', style: const TextStyle(fontSize: 12)),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                  const SizedBox(height: 4),
                  IconButton(
                    icon: const Icon(Icons.more_vert, size: 17),
                    color: fg.withAlpha(130),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _shelfMenu(entry),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _metaChip(Color fg, IconData icon, String text) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 11, color: fg.withAlpha(110)),
        const SizedBox(width: 3),
        Text(text, style: TextStyle(fontSize: 10.5, color: fg.withAlpha(150))),
      ],
    );
  }

  /// 正文段落：用全文原始区间渲染，句与句之间的空白/换行原样保留
  /// （旧版把各句 text 直接拼接，英文会变成 "…end.Next sentence…"）
  Widget _buildParagraph(int pIndex, Color fg, Map<int, List<List<int>>> hits, double width) {
    final book = c.book!;
    final idxs = _byPara[pIndex] ?? const <int>[];
    if (idxs.isEmpty) return const SizedBox.shrink();
    final baseStyle = TextStyle(
      fontSize: c.config.fontSize,
      height: c.config.lineHeight,
      letterSpacing: 0.2,
      color: fg.withAlpha(225),
    );
    final currentIndex = c.player.index;
    final isChapterTitle = book.isChapterTitleParagraph(pIndex);
    final paragraphStyle = isChapterTitle
        ? baseStyle.copyWith(fontWeight: FontWeight.w700, fontSize: c.config.fontSize + 2, height: 1.5)
        : baseStyle;
    final start = book.paragraphCharStart(pIndex);
    var end = book.paragraphCharEnd(pIndex);
    while (end > start && _isWs(book.fullText[end - 1])) {
      end--;
    }
    final currentBg = Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.55));
    final spans = <TextSpan>[];
    var cursor = start;
    for (final i in idxs) {
      final s = book.sentences[i];
      if (s.start > cursor) {
        spans.add(TextSpan(text: _gapText(book.fullText.substring(cursor, s.start))));
      }
      final text = s.text;
      final ranges = hits[i];
      final isCurrent = i == currentIndex && c.player.playing;
      final normalStyle = isCurrent ? TextStyle(backgroundColor: currentBg) : null;
      if (ranges == null || ranges.isEmpty) {
        spans.add(TextSpan(text: text, style: normalStyle));
      } else {
        var cur = 0;
        final sorted = List<List<int>>.from(ranges)..sort((a, b) => a[0].compareTo(b[0]));
        for (final r in sorted) {
          final a = r[0].clamp(cur, text.length).toInt();
          final z = r[1].clamp(a, text.length).toInt();
          if (a > cur) {
            spans.add(TextSpan(text: text.substring(cur, a), style: normalStyle));
          }
          final isCurrentHit = c.searchCursor >= 0 &&
              c.searchCursor < c.searchHits.length &&
              c.searchHits[c.searchCursor].start >= s.start + a &&
              c.searchHits[c.searchCursor].end <= s.start + z + 1;
          spans.add(TextSpan(
            text: text.substring(a, z),
            style: TextStyle(
              backgroundColor: isCurrentHit
                  ? Color(blendColor(c.config.fgColor, c.config.highlightColor, 0.75))
                  : Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.85)),
              fontWeight: isCurrentHit ? FontWeight.w700 : FontWeight.w500,
            ),
          ));
          cur = z;
        }
        if (cur < text.length) {
          spans.add(TextSpan(text: text.substring(cur), style: normalStyle));
        }
      }
      cursor = s.end;
    }
    if (cursor < end) {
      spans.add(TextSpan(text: _gapText(book.fullText.substring(cursor, end))));
    }
    return Padding(
      padding: EdgeInsets.symmetric(vertical: isChapterTitle ? 12 : 6, horizontal: 2),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTapUp: (details) {
          final idx = _sentenceAt(
              details.localPosition, math.max(1.0, width - 6), paragraphStyle, spans, idxs, start);
          if (idx == null) return;
          c.player.jumpTo(idx);
          _scrollToCurrent();
          setState(() {});
        },
        onSecondaryTapUp: (details) {
          final idx = _sentenceAt(
                  details.localPosition, math.max(1.0, width - 6), paragraphStyle, spans, idxs, start) ??
              idxs.first;
          _showParagraphMenu(idx, details.globalPosition);
        },
        child: Container(
          width: double.infinity,
          color: Colors.transparent,
          child: Text.rich(
            TextSpan(style: paragraphStyle, children: spans),
            textAlign: TextAlign.justify,
          ),
        ),
      ),
    );
  }

  Future<void> _showParagraphMenu(int gi, Offset globalPosition) async {
    final book = c.book;
    if (book == null) return;
    final sentence = book.sentences[gi];
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    final size = overlay?.size ?? const Size(800, 600);
    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPosition.dx.clamp(0.0, size.width - 8).toDouble(),
        globalPosition.dy.clamp(0.0, size.height - 8).toDouble(),
        size.width - globalPosition.dx,
        size.height - globalPosition.dy,
      ),
      items: const [
        PopupMenuItem(value: 'play', child: _MenuRow(icon: Icons.play_arrow, label: '从这句开始朗读')),
        PopupMenuItem(value: 'toggle', child: _MenuRow(icon: Icons.pause, label: '暂停 / 继续')),
        PopupMenuDivider(),
        PopupMenuItem(value: 'copySentence', child: _MenuRow(icon: Icons.content_copy, label: '复制本句')),
        PopupMenuItem(value: 'copyChapter', child: _MenuRow(icon: Icons.library_books_outlined, label: '复制本章')),
        PopupMenuItem(value: 'copyAll', child: _MenuRow(icon: Icons.copy_all_outlined, label: '复制全文')),
        PopupMenuDivider(),
        PopupMenuItem(value: 'bookmark', child: _MenuRow(icon: Icons.bookmark_add_outlined, label: '在此添加书签')),
      ],
    );
    if (!mounted || selected == null) return;
    switch (selected) {
      case 'play':
        c.player.jumpTo(gi);
        _scrollToCurrent();
        break;
      case 'toggle':
        c.player.toggle();
        break;
      case 'copySentence':
        await _copyPlain(sentence.text, '本句');
        break;
      case 'copyChapter':
        final chapter = book.chapterIndexAt(sentence.start);
        if (chapter < 0) {
          await _copyPlain(sentence.text, '本句');
        } else {
          final text = book.fullText.substring(
            book.chapterCharStart(chapter).clamp(0, book.fullText.length).toInt(),
            book.chapterCharEnd(chapter).clamp(0, book.fullText.length).toInt(),
          );
          await _copyPlain(text, '本章「${book.chapters[chapter].title}」');
        }
        break;
      case 'copyAll':
        await _copyPlain(book.fullText, '全文');
        break;
      case 'bookmark':
        c.player.jumpTo(gi, autoplay: false);
        await _showAddBookmark();
        break;
    }
    setState(() {});
  }

  // ── 控制条 ─────────────────────────────────────────────
  Widget _buildControlBar() {
    final fg = _fg();
    final p = c.player;
    final book = c.book!;
    final chapter = p.chapterIndex;
    final progress = book.totalChars == 0 ? 0.0 : (p.charOffset / book.totalChars).clamp(0.0, 1.0).toDouble();
    final bitrate = normalizeBitrate(c.config.activeEngine?.bitrate ?? 64);
    final ios = IosPalette.from(c.config.bgColor);
    return Container(
      margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: ios.card,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: ios.separator, width: 0.5),
        boxShadow: [BoxShadow(color: ios.shadow, blurRadius: 22, offset: const Offset(0, 8))],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (p.error.isNotEmpty) _errorBanner(fg, p),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 2.5,
              backgroundColor: fg.withAlpha(18),
              valueColor: AlwaysStoppedAnimation<Color>(Color(c.config.highlightColor)),
            ),
          ),
          const SizedBox(height: 6),
          LayoutBuilder(
            builder: (ctx, cons) {
              final compact = cons.maxWidth < 780;
              return Row(
                children: [
                  SizedBox(
                    width: 56,
                    child: Text('${p.index + 1}/${p.total}',
                        style: TextStyle(fontSize: 11, color: fg.withAlpha(150))),
                  ),
                  IconButton(
                    icon: const Icon(Icons.skip_previous, size: 21),
                    tooltip: '上一句（←）',
                    color: fg.withAlpha(190),
                    visualDensity: VisualDensity.compact,
                    onPressed: p.previous,
                  ),
                  Tooltip(
                    message: p.playing && !p.paused ? '暂停（空格）' : '播放（空格）',
                    child: CupertinoButton(
                      padding: EdgeInsets.zero,
                      minSize: 0,
                      onPressed: p.toggle,
                      child: Container(
                        width: 42,
                        height: 42,
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        decoration: BoxDecoration(
                          color: ios.accent,
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(color: ios.accent.withAlpha(70), blurRadius: 12, offset: const Offset(0, 4)),
                          ],
                        ),
                        child: Icon(
                          p.playing && !p.paused ? Icons.pause_rounded : Icons.play_arrow_rounded,
                          size: 24,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.skip_next, size: 21),
                    tooltip: '下一句（→）',
                    color: fg.withAlpha(190),
                    visualDensity: VisualDensity.compact,
                    onPressed: p.next,
                  ),
                  IconButton(
                    icon: const Icon(Icons.stop_circle_outlined, size: 21),
                    tooltip: '停止',
                    color: fg.withAlpha(160),
                    visualDensity: VisualDensity.compact,
                    onPressed: p.stop,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      chapter >= 0 ? '${book.chapters[chapter].title} · ${p.speechState}' : p.speechState,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: fg.withAlpha(150)),
                    ),
                  ),
                  _miniDrop(
                    label: '${p.speed.toStringAsFixed(2)}x',
                    icon: Icons.speed,
                    fg: fg,
                    onTap: _showSpeedMenu,
                  ),
                  _miniDrop(
                    label: '${bitrate}k',
                    icon: Icons.high_quality_outlined,
                    fg: fg,
                    onTap: _showBitrateMenu,
                  ),
                  _miniDrop(
                    label: _voiceShortName(p.voice),
                    icon: Icons.record_voice_over_outlined,
                    fg: fg,
                    onTap: _showVoicePicker,
                  ),
                  if (!compact)
                    _miniDrop(
                      label: p.sleepLabel == '关闭' ? '定时' : '定时✓',
                      icon: Icons.bedtime_outlined,
                      fg: fg,
                      onTap: _showSleepMenu,
                    ),
                  if (!compact)
                    _miniDrop(
                      label: '缓存 ${p.bufferedCount}',
                      icon: Icons.bolt_outlined,
                      fg: fg,
                      onTap: () => _toast(
                        '已缓存 ${p.bufferedCount} 句 / ${formatFileSize(p.bufferedBytes)}\n'
                        '预读目标 ${p.prefetchTarget} 句 · 播放并发 ${c.config.prefetchDepth}\n'
                        '导出默认并发 ${c.config.poolSize} · 音质 ${bitrate}kbps\n'
                        '音频管道：${p.usingFileFallback || Platform.isWindows ? '文件（Windows 直出）' : '内存'}\n'
                        '${p.error.isEmpty ? '无异常' : '最近异常：${p.error}'}',
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  /// 合成/播放失败不再只藏在 toast 里：显式错误条 + 一键重试
  Widget _errorBanner(Color fg, ReaderPlayer p) {
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
      decoration: BoxDecoration(
        color: Colors.red.withAlpha(24),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.red.withAlpha(60), width: 0.5),
      ),
      child: Row(
        children: [
          const Icon(Icons.error_outline, size: 15, color: Colors.redAccent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              p.error,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: fg.withAlpha(210)),
            ),
          ),
          TextButton(
            onPressed: () => p.play(from: p.index),
            child: const Text('重试', style: TextStyle(fontSize: 11.5)),
          ),
          TextButton(
            onPressed: _openSettings,
            child: const Text('检查引擎', style: TextStyle(fontSize: 11.5)),
          ),
        ],
      ),
    );
  }

  Widget _miniDrop({
    required String label,
    required IconData icon,
    required Color fg,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: fg.withAlpha(140)),
              const SizedBox(width: 3),
              Text(label, style: TextStyle(fontSize: 11, color: fg.withAlpha(190))),
            ],
          ),
        ),
      ),
    );
  }

  /// 控制条显示发音人「名称」：用户备注名 → 内置音色中文名 → 最后才是 ID
  String _voiceShortName(String voice) {
    final name = c.voiceDisplayName(voice);
    if (name.isEmpty) return '音色';
    if (name.length <= 14) return name;
    return '${name.substring(0, 13)}…';
  }
}

/// 全文进度导航条：显示全书进度 + 章节刻度，可单击定位、可上下拖动。
/// 拖动中只预览滚动（不发起合成），松手才真正跳转；正在朗读时从新位置继续。
class _ProgressRail extends StatefulWidget {
  final ReaderController controller;
  final Color color;
  final Color accent;
  final void Function(int charOffset) onDragPreview;
  final void Function(int charOffset) onSeek;
  const _ProgressRail({
    required this.controller,
    required this.color,
    required this.accent,
    required this.onDragPreview,
    required this.onSeek,
  });
  @override
  State<_ProgressRail> createState() => _ProgressRailState();
}

class _ProgressRailState extends State<_ProgressRail> {
  double? _drag;
  ReaderController get c => widget.controller;

  double _ratioOf(int offset) {
    final total = c.book?.totalChars ?? 0;
    if (total <= 0) return 0;
    return (offset / total).clamp(0.0, 1.0).toDouble();
  }

  int _offsetAt(double dy, double height) {
    final total = c.book?.totalChars ?? 0;
    if (total <= 0 || height <= 0) return 0;
    final r = (dy / height).clamp(0.0, 1.0);
    return (r * (total - 1)).round();
  }

  void _update(Offset local, double height, {required bool commit}) {
    final offset = _offsetAt(local.dy, height);
    if (commit) {
      // 单击：直接定位，不进入拖动态（否则气泡会一直挂着不消失）
      widget.onSeek(offset);
      return;
    }
    setState(() => _drag = _ratioOf(offset));
    widget.onDragPreview(offset);
  }

  @override
  Widget build(BuildContext context) {
    final book = c.book;
    if (book == null || book.totalChars <= 0) return const SizedBox(width: 22);
    final current = _drag ?? _ratioOf(c.player.charOffset);
    final chapters = book.chapters;
    return SizedBox(
      width: 22,
      child: LayoutBuilder(
        builder: (ctx, cons) {
          final h = cons.maxHeight;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _update(d.localPosition, h, commit: true),
            onVerticalDragStart: (d) => _update(d.localPosition, h, commit: false),
            onVerticalDragUpdate: (d) => _update(d.localPosition, h, commit: false),
            onVerticalDragEnd: (_) {
              final r = _drag;
              setState(() => _drag = null);
              if (r == null) return;
              widget.onSeek((r * (book.totalChars - 1)).round());
            },
            onVerticalDragCancel: () => setState(() => _drag = null),
            child: MouseRegion(
              cursor: SystemMouseCursors.resizeUpDown,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned(
                    left: 9,
                    right: 9,
                    top: 0,
                    bottom: 0,
                    child: Container(
                      decoration: BoxDecoration(
                        color: widget.color.withAlpha(26),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  // 章节刻度：章节太多时跳过，避免上千个 Positioned 拖慢正文
                  for (final ch in chapters.length > 400 ? const <ChapterRef>[] : chapters)
                    Positioned(
                      left: 6,
                      right: 6,
                      top: (book.paragraphCharStart(ch.start) / book.totalChars * h)
                          .clamp(0.0, math.max(0.0, h - 1))
                          .toDouble(),
                      child: Container(height: 1, color: widget.color.withAlpha(45)),
                    ),
                  Positioned(
                    left: 9,
                    right: 9,
                    top: 0,
                    height: math.max(2.0, current * h),
                    child: Container(
                      decoration: BoxDecoration(
                        color: widget.accent.withAlpha(150),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 3,
                    right: 3,
                    top: (current * h - 7).clamp(0.0, math.max(0.0, h - 14)).toDouble(),
                    child: Container(
                      height: 14,
                      decoration: BoxDecoration(
                        color: widget.accent,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(color: widget.color.withAlpha(60), width: 0.5),
                      ),
                    ),
                  ),
                  if (_drag != null)
                    Positioned(
                      right: 26,
                      top: (current * h - 22).clamp(0.0, math.max(0.0, h - 48)).toDouble(),
                      child: _bubble(book, current),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _bubble(ParsedBook book, double ratio) {
    final bg = blendColor(c.config.fgColor, c.config.bgColor, 0.92);
    final fg = Color(contrastTextOn(bg));
    final offset = (ratio * (book.totalChars - 1)).round();
    final chIdx = book.chapterIndexAt(offset);
    final title = chIdx >= 0 ? book.chapters[chIdx].title : '正文';
    final sentence = book.sentenceIndexAt(offset) + 1;
    return IgnorePointer(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 260),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: Color(bg),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: widget.color.withAlpha(40)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${(ratio * 100).toStringAsFixed(1)}% · 第 $sentence 句',
              style: TextStyle(fontSize: 11, color: fg.withAlpha(190)),
            ),
            const SizedBox(height: 2),
            Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, height: 1.3, color: fg),
            ),
          ],
        ),
      ),
    );
  }
}
