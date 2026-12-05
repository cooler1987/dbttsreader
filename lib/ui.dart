// ============================================================================
// ui.dart —— 界面层：吸附式侧栏（书架/大纲/书签）+ 沉浸式正文 + 控制条
// 搜索精确定位、按区间导出 MP3、引擎与发音人管理
// ============================================================================

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import 'core.dart';
import 'engine.dart';
import 'parser.dart';
import 'player.dart';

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
  final GlobalKey _outlineCurrentKey = GlobalKey();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final ScrollController _logScroll = ScrollController();
  int _initialPara = 0;

  Map<int, List<int>> _byPara = <int, List<int>>{};
  String? _bookSign;
  int _lastIndex = -1;
  int _lastChapter = -1;
  bool _dragging = false;
  int _sideTab = 0;
  bool _sideOpen = true;
  final Set<int> _collapsed = <int>{};

  Timer? _searchDebounce;
  List<SearchHit>? _hitSource;
  Map<int, List<List<int>>> _hitRanges = <int, List<List<int>>>{};
  String _hitText = '';

  @override
  void initState() {
    super.initState();
    _sideOpen = c.config.keepSidebarDocked;
    c.addListener(_onChanged);
    _rebuildParagraphs();
    // 启动后恢复上次阅读位置（书架里也会显示历史与进度）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) c.restoreLast();
    });
  }

  @override
  void dispose() {
    c.removeListener(_onChanged);
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _logScroll.dispose();
    super.dispose();
  }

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
    }
    if (c.player.index != _lastIndex) {
      _lastIndex = c.player.index;
      if (c.config.autoCenter) _scrollToCurrent();
    }
    if (c.player.chapterIndex != _lastChapter) {
      _lastChapter = c.player.chapterIndex;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final ctx = _outlineCurrentKey.currentContext;
        if (ctx != null) {
          Scrollable.ensureVisible(ctx, alignment: 0.35, duration: const Duration(milliseconds: 200));
        }
      });
    }
    if (!identical(_hitSource, c.searchHits)) {
      _hitSource = null;
      _hitRanges = <int, List<List<int>>>{};
    }
    setState(() {});
  }

  void _rebuildParagraphs() {
    _byPara = <int, List<int>>{};
    _hitRanges = <int, List<List<int>>>{};
    _hitSource = null;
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

  /// 章节 / 命中 / 播放位置统一走 ItemScrollController：
  /// 直接按「段落下标」定位，不再靠 GlobalKey + 估算滚动，远距离跳转也不会错行。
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
    // 当前段已经在视野里就不动，避免每读一句都重新居中导致画面抖动
    for (final p in _itemPositions.itemPositions.value) {
      if (p.index == para) return;
    }
    _jumpToParagraph(para, align: 0.32);
  }

  void _scrollToHit(SearchHit hit) {
    final book = c.book;
    if (book == null || book.sentences.isEmpty) return;
    final para = book.paragraphOfSentence(hit.sentence);
    _jumpToParagraph(para, align: 0.28);
  }

  /// 点击映射与渲染共用「段落原始文本」坐标：句间空格也占位置，英文不会错行
  int? _sentenceAt(Offset local, double width, TextStyle style, List<TextSpan> spans, List<int> idxs, int paraStart) {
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
    var nearest = idxs.first;
    for (final i in idxs) {
      final sent = book.sentences[i];
      if (global >= sent.start && global <= sent.end) return i;
      if (sent.start <= global) nearest = i;
    }
    return nearest;
  }

  // ── 搜索 ───────────────────────────────────────────────

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 220), () {
      final count = c.search(value);
      setState(() {
        _hitText = value.trim().isEmpty ? '' : '$count 处';
      });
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
    final nearest = c.nearestHitIndex();
    c.gotoHit(nearest, autoplay: false);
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
                title: Text(h.preview, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5)),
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
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2), behavior: SnackBarBehavior.floating),
    );
  }

  Future<void> _copyPlain(String text, String label) async {
    if (text.trim().isEmpty) {
      _toast('没有可复制的内容');
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    _toast('已复制$label，共 ${text.length} 字');
  }

  Future<void> _pickFile() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择 TXT / Markdown / EPUB / DOCX',
      type: FileType.custom,
      allowedExtensions: ['txt', 'md', 'markdown', 'epub', 'docx'],
      allowMultiple: true,
    );
    if (result == null) return;
    for (final f in result.files) {
      if (f.path == null) continue;
      await c.openPath(f.path!);
    }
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
    final textCtrl = TextEditingController();
    final note = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('添加书签'),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: textCtrl,
            autofocus: true,
            maxLines: 3,
            decoration: const InputDecoration(
              labelText: '备注（留空自动用当前句）',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, textCtrl.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (note == null) return;
    c.addBookmark(note: note);
    _toast('已添加书签');
    setState(() => _sideTab = 2);
  }

  Future<void> _openSettings() async {
    await showDialog<void>(
      context: context,
      builder: (_) => SettingsDialog(controller: c),
    );
    if (mounted) setState(() {});
  }

  Future<void> _showVoicePicker() async {
    await showDialog<void>(
      context: context,
      builder: (_) => VoicePickerDialog(controller: c),
    );
    if (mounted) setState(() {});
  }

  Future<void> _exportMp3() async {
    final book = c.book;
    if (book == null || book.sentences.isEmpty) {
      _toast('先打开一本书');
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) => ExportDialog(controller: c),
    );
  }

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
                    // 拖动只更新显示，松手才提交：否则一次拖动会重启几十次播放会话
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

  // ── 主构建 ─────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final bg = Color(c.config.bgColor);
    return Scaffold(
      backgroundColor: bg,
      body: CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.space): () {
            if (!_searchFocus.hasFocus) c.player.toggle();
          },
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
            if (!_searchFocus.hasFocus) c.player.previous();
          },
          const SingleActivator(LogicalKeyboardKey.arrowRight): () {
            if (!_searchFocus.hasFocus) c.player.next();
          },
          const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
            _searchFocus.requestFocus();
            _searchCtrl.selection = TextSelection(baseOffset: 0, extentOffset: _searchCtrl.text.length);
          },
        },
        child: Focus(
          autofocus: true,
          child: DropTarget(
        onDragEntered: (_) => setState(() => _dragging = true),
        onDragExited: (_) => setState(() => _dragging = false),
        onDragDone: (detail) async {
          setState(() => _dragging = false);
          for (final file in detail.files) {
            final ext = p.extension(file.path).toLowerCase();
            if (['.txt', '.md', '.markdown', '.epub', '.docx'].contains(ext)) {
              await c.openPath(file.path);
            } else {
              _toast('不支持的格式：$ext');
            }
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
                            SizedBox(width: narrow ? 232 : 268, child: _buildSidePanel(narrow: narrow)),
                          if (!_sideOpen) _buildSideRail(),
                          Expanded(
                            // 正文可框选（右键菜单仍保留复制/书签）
                            child: SelectionArea(child: Container(child: _buildReader())),
                          ),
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
                      border: Border.all(color: Color(c.config.fgColor).withAlpha(40)),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.file_download_outlined, size: 40, color: Color(c.config.fgColor)),
                        const SizedBox(height: 10),
                        Text('松手即可打开', style: TextStyle(fontSize: 15, color: Color(c.config.fgColor))),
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
    final fg = Color(contrastTextOn(c.config.bgColor));
    final subtle = fg.withAlpha(150);
    final book = c.book;
    final hitCount = c.searchHits.length;
    final narrow = MediaQuery.sizeOf(context).width < 780;
    return Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: Color(blendColor(c.config.fgColor, c.config.bgColor, 0.04)),
        border: Border(bottom: BorderSide(color: fg.withAlpha(18))),
      ),
      child: Row(
        children: [
          _iconButton(
            icon: _sideOpen ? Icons.view_sidebar_outlined : Icons.view_sidebar,
            tooltip: _sideOpen ? '收起侧栏' : '展开侧栏',
            color: subtle,
            onTap: () => _setSideOpen(!_sideOpen),
          ),
          const SizedBox(width: 2),
          IconButton(
            icon: const Icon(Icons.menu_book_outlined, size: 20),
            tooltip: '打开文件',
            color: subtle,
            onPressed: _pickFile,
          ),
          IconButton(
            icon: const Icon(Icons.content_paste_go_outlined, size: 20),
            tooltip: '读取剪贴板',
            color: subtle,
            onPressed: _importClipboard,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              book == null ? 'TTS 朗读器' : book.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: fg.withAlpha(230)),
            ),
          ),
          SizedBox(
            width: narrow ? 170 : 232,
            height: 34,
            child: TextField(
              controller: _searchCtrl,
              focusNode: _searchFocus,
              onChanged: _onSearchChanged,
              onSubmitted: _searchSubmit,
              style: TextStyle(fontSize: 12.5, color: fg),
              decoration: InputDecoration(
                isDense: true,
                hintText: '全文搜索（回车定位）',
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
                fillColor: fg.withAlpha(12),
                contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide(color: fg.withAlpha(30)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide(color: fg.withAlpha(30)),
                ),
              ),
            ),
          ),
          if (!narrow)
          SizedBox(
            width: 74,
            child: Center(
              child: Text(
                hitCount == 0
                    ? _hitText
                    : '${c.searchCursor < 0 ? 0 : c.searchCursor + 1}/$hitCount',
                style: TextStyle(fontSize: 11.5, color: subtle),
              ),
            ),
          ),
          _iconButton(icon: Icons.keyboard_arrow_up, tooltip: '上一处', color: subtle, onTap: () => _stepHit(-1)),
          _iconButton(icon: Icons.keyboard_arrow_down, tooltip: '下一处', color: subtle, onTap: () => _stepHit(1)),
          const SizedBox(width: 6),
          _iconButton(
            icon: Icons.bookmark_add_outlined,
            tooltip: '添加书签',
            color: subtle,
            onTap: book == null ? null : _showAddBookmark,
          ),
          _iconButton(
            icon: Icons.audio_file_outlined,
            tooltip: '导出 MP3（可选起止）',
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
    final fg = Color(contrastTextOn(c.config.bgColor));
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
      onPressed: () => setState(() {
        _sideTab = tab;
        _sideOpen = true;
      }),
    );
  }

  void _setSideOpen(bool value) {
    setState(() {
      _sideOpen = value;
      if (!value) _sideTab = 0;
    });
    c.config.keepSidebarDocked = value;
    ConfigStore.instance.scheduleSave();
  }

  Widget _buildSidePanel({bool narrow = false}) {
    final fg = Color(contrastTextOn(c.config.bgColor));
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
                  onPressed: () => _setSideOpen(false),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: fg.withAlpha(18)),
          Expanded(
            // 只构建当前 tab：千章大纲不再跟着书架/书签一起重建
            child: switch (_sideTab) {
              0 => _buildShelf(fg),
              1 => _buildOutline(fg),
              _ => _buildBookmarkList(fg),
            },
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

  String _displayName(BookEntry entry) {
    if (entry.path.isNotEmpty) {
      try {
        return p.basename(entry.path);
      } catch (_) {}
    }
    // 剪贴板等临时内容没有路径，直接显示标题
    return entry.title;
  }

  String _readingHistory(BookEntry entry) {
    final parts = <String>[];
    if (entry.charOffset > 0 && entry.totalChars > 0) {
      final pct = (entry.charOffset / entry.totalChars * 100).clamp(0, 100).toStringAsFixed(0);
      parts.add('读到 $pct% · 第 ${entry.charOffset} 字');
    } else {
      parts.add('尚未开始');
    }
    final t = DateTime.tryParse(entry.lastReadAt);
    if (t != null) {
      final local = t.toLocal();
      parts.add('上次 ${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')} '
          '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}');
    }
    return parts.join(' · ');
  }

  String _shortPath(String path) {
    if (path.isEmpty) return '剪贴板内容（未落盘）';
    final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
    var v = path;
    if (home.isNotEmpty && v.startsWith(home)) v = '~${v.substring(home.length)}';
    return v;
  }

  Widget _shelfRow(BookEntry entry, Color fg) {
    final active = c.book?.id == entry.id;
    final percent = (entry.progress * 100).toStringAsFixed(0);
    return InkWell(
      onTap: () => c.openShelf(entry),
      onSecondaryTap: () => _shelfMenu(entry),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
        decoration: BoxDecoration(
          color: active ? Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.30)) : null,
          border: Border(bottom: BorderSide(color: fg.withAlpha(12))),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 26,
              height: 34,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: fg.withAlpha(14),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                entry.format.toUpperCase(),
                style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: fg.withAlpha(170)),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _displayName(entry),
                    // 书名显示全名，不省略
                    softWrap: true,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.3,
                      color: fg.withAlpha(230),
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${entry.format.toUpperCase()} · ${formatFileSize(entry.size)}'
                    '${entry.totalChars > 0 ? ' · ${entry.totalChars} 字' : ''}',
                    style: TextStyle(fontSize: 9.5, color: fg.withAlpha(135)),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _shortPath(entry.path),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 9, color: fg.withAlpha(110)),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _readingHistory(entry),
                    style: TextStyle(fontSize: 9.5, color: fg.withAlpha(145)),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(2),
                          child: LinearProgressIndicator(
                            value: entry.progress,
                            minHeight: 2.5,
                            backgroundColor: fg.withAlpha(20),
                            valueColor: AlwaysStoppedAnimation<Color>(Color(c.config.highlightColor)),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text('$percent%', style: TextStyle(fontSize: 9.5, color: fg.withAlpha(130))),
                    ],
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
        PopupMenuItem(value: 'rename', child: _MenuRow(icon: Icons.edit_outlined, label: '重命名')),
        PopupMenuItem(value: 'remove', child: _MenuRow(icon: Icons.delete_outline, label: '从书架移除')),
      ],
    );
    if (!mounted || selected == null) return;
    switch (selected) {
      case 'open':
        await c.openShelf(entry);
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
    final rows = <_OutlineRow>[];
    final current = c.player.chapterIndex;

    void walk(List<_OutlineNode> nodes, int depth) {
      for (final node in nodes) {
        final collapsed = _collapsed.contains(node.index);
        rows.add(_OutlineRow(node, depth, collapsed));
        if (node.children.isNotEmpty && !collapsed) walk(node.children, depth + 1);
      }
    }

    walk(_outlineNodes(book), 0);

    // 拍平成行 + 懒构建：3000 章也只 build 屏幕内的十几行
    Widget rowAt(_OutlineRow row) {
      final node = row.node;
      final ch = book.chapters[node.index];
      final active = node.index == current;
      final hasKids = node.children.isNotEmpty;
      final fontSize = row.depth == 0 ? 12.5 : (row.depth == 1 ? 12.0 : 11.5);
      return InkWell(
        key: active ? _outlineCurrentKey : null,
        onTap: () {
          c.player.jumpTo(book.sentenceIndexAt(book.chapterCharStart(node.index)), autoplay: false);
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
                child: hasKids
                    ? InkWell(
                        onTap: () => setState(() {
                          if (!_collapsed.remove(node.index)) _collapsed.add(node.index);
                        }),
                        child: Icon(
                          row.collapsed ? Icons.chevron_right : Icons.expand_more,
                          size: 15,
                          color: fg.withAlpha(140),
                        ),
                      )
                    : (row.depth > 0
                        ? Center(child: Container(width: 3, height: 3, decoration: BoxDecoration(color: fg.withAlpha(90), shape: BoxShape.circle)))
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
                  setState(() {});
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
          child: ListView.builder(
            padding: const EdgeInsets.only(top: 4, bottom: 32),
            itemCount: rows.length,
            itemBuilder: (_, i) => rowAt(rows[i]),
          ),
        ),
      ],
    );
  }

  Widget _buildBookmarkList(Color fg) {
    final items = c.currentBookmarks;
    if (c.book == null) {
      return Center(child: Text('先打开一本书', style: TextStyle(fontSize: 12, color: fg.withAlpha(130))));
    }
    if (items.isEmpty) {
      return Center(
        child: Text('还没有书签\n读到这里时点顶部书签按钮',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: fg.withAlpha(130), height: 1.6)),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: items.length,
      itemBuilder: (_, i) {
        final b = items[i];
        return InkWell(
          onTap: () async {
            await c.openBookmark(b);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _scrollToCurrent();
            });
            setState(() {});
          },
          child: Container(
            padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: fg.withAlpha(12)))),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.bookmark, size: 14, color: Color(c.config.highlightColor).withAlpha(200)),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(b.note,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, height: 1.35, color: fg.withAlpha(220))),
                      const SizedBox(height: 3),
                      Text('第 ${b.sentenceIndex + 1} 句 · ${b.createdAt.replaceFirst('T', ' ').split('.').first}',
                          style: TextStyle(fontSize: 10, color: fg.withAlpha(120))),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 15),
                  color: fg.withAlpha(120),
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    c.removeBookmark(b.id);
                    setState(() {});
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // ── 正文 ───────────────────────────────────────────────

  Widget _buildReader() {
    final book = c.book;
    final fg = Color(contrastTextOn(c.config.bgColor));
    if (book == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.auto_stories_outlined, size: 46, color: fg.withAlpha(90)),
            const SizedBox(height: 14),
            Text('把 TXT / MD / EPUB 拖进来，或点左上角打开',
                style: TextStyle(fontSize: 13, color: fg.withAlpha(140))),
            const SizedBox(height: 6),
            Text('支持章回体识别 · 多引擎朗读 · 区间导出 MP3',
                style: TextStyle(fontSize: 11.5, color: fg.withAlpha(110))),
          ],
        ),
      );
    }
    if (c.loading) {
      return Center(child: Text('解析中…', style: TextStyle(fontSize: 13, color: fg.withAlpha(150))));
    }
    final hits = _hitsFor();
    final sideWidth = math.max(24.0, (MediaQuery.sizeOf(context).width - 900) / 2);
    return ScrollablePositionedList.builder(
      key: ValueKey('reader_${book.id}_${book.ruleSign}'),
      itemCount: book.paragraphCount,
      itemScrollController: _itemScroll,
      itemPositionsListener: _itemPositions,
      initialScrollIndex: _initialPara.clamp(0, math.max(0, book.paragraphCount - 1)).toInt(),
      initialAlignment: 0.0,
      padding: EdgeInsets.fromLTRB(sideWidth, 18, sideWidth, 96),
      itemBuilder: (context, i) => LayoutBuilder(
        builder: (ctx, cons) => _buildParagraph(i, fg, hits, cons.maxWidth),
      ),
    );
  }

  Widget _buildParagraph(int pIndex, Color fg, Map<int, List<List<int>>> hits, double width) {
    final book = c.book!;
    final idxs = _byPara[pIndex] ?? const <int>[];
    if (idxs.isEmpty) return const SizedBox.shrink();
    final paraStart = book.paragraphStarts[pIndex];
    final paraEnd = pIndex + 1 < book.paragraphStarts.length
        ? book.paragraphStarts[pIndex + 1]
        : book.fullText.length;
    final raw = book.fullText.substring(paraStart, paraEnd);
    final body = raw.endsWith('\n') ? raw.substring(0, raw.length - 1) : raw;

    final baseStyle = TextStyle(
      fontSize: c.config.fontSize,
      height: c.config.lineHeight,
      letterSpacing: 0.2,
      color: (c.config.autoInvertText ? Color(contrastTextOn(c.config.bgColor)) : Color(c.config.fgColor)).withAlpha(225),
    );
    final currentIndex = c.player.index;
    final isChapterTitle = book.titleParagraphs.contains(pIndex);
    final spans = <TextSpan>[];
    var hasHit = false;
    var lastEnd = paraStart;

    for (final i in idxs) {
      final sent = book.sentences[i];
      final gap = sent.start > lastEnd
          ? book.fullText.substring(lastEnd.clamp(paraStart, paraEnd), sent.start.clamp(paraStart, paraEnd))
          : '';
      if (gap.isNotEmpty) spans.add(TextSpan(text: gap));
      final text = sent.text;
      lastEnd = sent.end;
      final ranges = hits[i];
      final isCurrent = i == currentIndex && c.book != null && c.player.playing;
      if (ranges == null || ranges.isEmpty) {
        spans.add(TextSpan(
          text: text,
          style: isCurrent
              ? TextStyle(backgroundColor: Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.55)))
              : null,
        ));
        continue;
      }
      hasHit = true;
      var cursor = 0;
      final sorted = List<List<int>>.from(ranges)..sort((a, b) => a[0].compareTo(b[0]));
      for (final r in sorted) {
        final a = r[0].clamp(cursor, text.length).toInt();
        final z = r[1].clamp(a, text.length).toInt();
        if (a > cursor) {
          spans.add(TextSpan(
            text: text.substring(cursor, a),
            style: isCurrent
                ? TextStyle(backgroundColor: Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.55)))
                : null,
          ));
        }
        final isCurrentHit = c.searchCursor >= 0 &&
            c.searchCursor < c.searchHits.length &&
            c.searchHits[c.searchCursor].start >= book.sentences[i].start + a &&
            c.searchHits[c.searchCursor].end <= book.sentences[i].start + z + 1;
        spans.add(TextSpan(
          text: text.substring(a, z),
          style: TextStyle(
            backgroundColor: isCurrentHit
                ? Color(blendColor(c.config.fgColor, c.config.highlightColor, 0.75))
                : Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.85)),
            fontWeight: isCurrentHit ? FontWeight.w700 : FontWeight.w500,
          ),
        ));
        cursor = z;
      }
      if (cursor < text.length) {
        spans.add(TextSpan(
          text: text.substring(cursor),
          style: isCurrent
              ? TextStyle(backgroundColor: Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.55)))
              : null,
        ));
      }
    }
    if (lastEnd < paraStart + body.length) {
      spans.add(TextSpan(text: book.fullText.substring(
        lastEnd.clamp(paraStart, paraStart + body.length),
        paraStart + body.length,
      )));
    }

    final paragraphStyle = isChapterTitle
        ? baseStyle.copyWith(fontWeight: FontWeight.w700, fontSize: c.config.fontSize + 2, height: 1.5)
        : baseStyle;

    return Padding(
      padding: EdgeInsets.symmetric(vertical: isChapterTitle ? 12 : 6, horizontal: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (hasHit || isChapterTitle) const SizedBox(height: 0),
          GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTapUp: (details) {
              final idx = _sentenceAt(
                details.localPosition,
                math.max(1.0, width - 6),
                paragraphStyle,
                spans,
                idxs,
                paraStart,
              );
              if (idx == null) return;
              c.player.jumpTo(idx);
              _scrollToCurrent();
              setState(() {});
            },
            onSecondaryTapUp: (details) => _showParagraphMenu(idxs.first, details.globalPosition),
            child: Container(
              width: double.infinity,
              color: Colors.transparent,
              child: Text.rich(
                TextSpan(style: paragraphStyle, children: spans),
                textAlign: TextAlign.justify,
              ),
            ),
          ),
        ],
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
    final fg = Color(contrastTextOn(c.config.bgColor));
    final p = c.player;
    final book = c.book!;
    final chapter = p.chapterIndex;
    final progress = book.totalChars == 0 ? 0.0 : (p.charOffset / book.totalChars).clamp(0.0, 1.0).toDouble();
    final compact = MediaQuery.sizeOf(context).width < 700;
    final err = p.error.isNotEmpty ? p.error : c.lastError;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
      decoration: BoxDecoration(
        color: Color(blendColor(c.config.fgColor, c.config.bgColor, 0.05)),
        border: Border(top: BorderSide(color: fg.withAlpha(18))),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (err.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.fromLTRB(8, 5, 4, 5),
              decoration: BoxDecoration(
                color: const Color(0xFFB3261E).withAlpha(18),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: const Color(0xFFB3261E).withAlpha(70)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.error_outline, size: 15, color: Color(0xFFB3261E)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(err,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11, color: Color(0xFFB3261E))),
                  ),
                  TextButton(
                    onPressed: () => p.play(from: p.index),
                    style: TextButton.styleFrom(
                      minimumSize: Size.zero,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('重试', style: TextStyle(fontSize: 11)),
                  ),
                  TextButton(
                    onPressed: p.next,
                    style: TextButton.styleFrom(
                      minimumSize: Size.zero,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('跳句', style: TextStyle(fontSize: 11)),
                  ),
                ],
              ),
            ),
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
          Row(
            children: [
              SizedBox(
                width: 56,
                child: Text('${p.index + 1}/${p.total}',
                    style: TextStyle(fontSize: 11, color: fg.withAlpha(150))),
              ),
              IconButton(
                icon: const Icon(Icons.skip_previous, size: 21),
                tooltip: '上一句',
                color: fg.withAlpha(190),
                visualDensity: VisualDensity.compact,
                onPressed: p.previous,
              ),
              IconButton(
                icon: Icon(p.playing && !p.paused ? Icons.pause_circle_filled : Icons.play_circle_filled, size: 30),
                tooltip: p.playing && !p.paused ? '暂停' : '播放',
                color: Color(c.config.highlightColor),
                onPressed: p.toggle,
              ),
              IconButton(
                icon: const Icon(Icons.skip_next, size: 21),
                tooltip: '下一句',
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
              if (!compact)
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
              _miniDrop(
                label: '缓存 ${p.bufferedCount}',
                icon: Icons.bolt_outlined,
                fg: fg,
                onTap: () => _toast(
                  '已缓存 ${p.bufferedCount} 句 / ${formatFileSize(p.bufferedBytes)}\n'
                  '预读目标 ${p.prefetchTarget} 句 · 并发 ${c.config.poolSize}\n'
                  '${p.error.isEmpty ? '无异常' : '最近异常：${p.error}'}',
                ),
              ),
            ],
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

  String _voiceShortName(String voice) {
    if (voice.isEmpty) return '音色';
    if (voice.length > 22) return '${voice.substring(0, 20)}…';
    final parts = voice.split('-');
    if (parts.length >= 2 && parts.first.length <= 3) return parts.last.replaceAll('Neural', '');
    return voice;
  }
}

// ────────────────────────────── 侧栏 / 菜单小件 ──────────────────────────────

class _OutlineRow {
  final _OutlineNode node;
  final int depth;
  final bool collapsed;
  const _OutlineRow(this.node, this.depth, this.collapsed);
}

class _OutlineNode {
  final int index;
  final int level;
  final List<_OutlineNode> children = <_OutlineNode>[];
  _OutlineNode(this.index, this.level);
}

T? _firstOrNullOf<T>(Iterable<T> items, bool Function(T item) test) {
  for (final item in items) {
    if (test(item)) return item;
  }
  return null;
}

class _MenuRow extends StatelessWidget {
  final IconData icon;
  final String label;
  const _MenuRow({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 16),
        const SizedBox(width: 10),
        Text(label, style: const TextStyle(fontSize: 12.5)),
      ],
    );
  }
}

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
  int _elapsed = 0;
  Timer? _ticker;
  final TextEditingController _fromCtrl = TextEditingController();
  final TextEditingController _toCtrl = TextEditingController();
  final TextEditingController _voiceCtrl = TextEditingController();

  ReaderController get c => widget.controller;
  int get _total => c.book?.sentences.length ?? 0;

  EngineConfig? get _cfg => _firstOrNullOf(c.config.engines, (e) => e.id == _engineId) ??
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
    _voiceCtrl.text = _voice;
    _applyChapter();
  }

  @override
  void dispose() {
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
    if (book == null || book.chapters.isEmpty) return;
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
      final report = await c.exportMp3(
        outputPath: target,
        fromIndex: _from,
        toIndex: _to,
        concurrency: _threads,
        engineOverride: EngineFactory.create(cfg),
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
              '（第 ${report.failedIndexes.take(5).map((e) => e + 1).join('、')}${report.failedIndexes.length > 5 ? '…' : ''} 句缺内容）';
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
    return AlertDialog(
      title: const Text('导出 MP3'),
      content: SizedBox(
        width: 560,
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
                      : (v) {
                          setState(() {
                            _chapter = v ?? 0;
                            _applyChapter();
                          });
                        },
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
                          DropdownMenuItem<String>(value: e.id, child: Text(e.name, style: const TextStyle(fontSize: 12))),
                      ],
                      onChanged: _running
                          ? null
                          : (v) => setState(() {
                                _engineId = v ?? _engineId;
                                final cfg = _cfg;
                                if (cfg != null && _voiceCtrl.text.trim().isEmpty) {
                                  _voice = cfg.voice;
                                  _voiceCtrl.text = _voice;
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
                  Text('语速 ${_speed.toStringAsFixed(2)}×', style: TextStyle(fontSize: 11.5, color: fg.withAlpha(170))),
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
                    width: 110,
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
          TextButton(
            onPressed: () => setState(() => _cancel = true),
            child: const Text('取消'),
          )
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

// ────────────────────────────── 音色选择 ──────────────────────────────

class VoicePickerDialog extends StatefulWidget {
  final ReaderController controller;
  const VoicePickerDialog({super.key, required this.controller});

  @override
  State<VoicePickerDialog> createState() => _VoicePickerDialogState();
}

class _VoicePickerDialogState extends State<VoicePickerDialog> {
  late String _engineId;
  final TextEditingController _msFilter = TextEditingController();
  final TextEditingController _customVoice = TextEditingController();
  List<Map<String, dynamic>> _fishModels = const [];
  bool _loadingModels = false;

  ReaderController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    _engineId = c.config.activeEngineId;
    _customVoice.text = c.player.voice;
  }

  @override
  void dispose() {
    _msFilter.dispose();
    _customVoice.dispose();
    super.dispose();
  }

  EngineConfig? get _cfg => _firstOrNullOf(c.config.engines, (e) => e.id == _engineId);

  Future<void> _preview(String voiceId) async {
    final cfg = _cfg;
    if (cfg == null) return;
    final message = await c.player.previewVoice(
      engine: EngineFactory.create(cfg),
      voice: voiceId,
      speed: c.player.speed,
    );
    if (mounted) _toast(message);
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2), behavior: SnackBarBehavior.floating),
    );
  }

  void _use(String voiceId) {
    final cfg = _cfg;
    if (cfg == null) return;
    cfg.voice = voiceId;
    c.selectVoiceId(cfg.id, voiceId);
    Navigator.pop(context);
  }

  Future<void> _queryFish() async {
    final cfg = _cfg;
    if (cfg == null) return;
    setState(() => _loadingModels = true);
    try {
      final models = await FishEngine(cfg).fetchModels();
      setState(() {
        _fishModels = models;
        _loadingModels = false;
      });
    } catch (e) {
      setState(() => _loadingModels = false);
      _toast('拉取失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final engines = c.config.engines;
    final cfg = _cfg;
    return AlertDialog(
      title: Text('发音人 · ${cfg?.name ?? ''}'),
      content: SizedBox(
        width: 620,
        height: 560,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              children: [
                for (final e in engines)
                  ChoiceChip(
                    label: Text(e.name, style: const TextStyle(fontSize: 11.5)),
                    selected: e.id == _engineId,
                    onSelected: (_) => setState(() {
                      _engineId = e.id;
                      _fishModels = const [];
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Expanded(child: _buildEnginePane(cfg)),
          ],
        ),
      ),
      actions: [
        if (cfg != null && cfg.kind == EngineKind.custom)
          FilledButton(
            onPressed: () => _use(_customVoice.text.trim().isEmpty ? 'default' : _customVoice.text.trim()),
            child: const Text('使用'),
          )
        else
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
      ],
    );
  }

  Widget _buildEnginePane(EngineConfig? cfg) {
    if (cfg == null) return const Center(child: Text('没有可用引擎'));
    switch (cfg.kind) {
      case EngineKind.microsoft:
        final query = _msFilter.text.trim();
        final voices = defaultMsVoices46
            .where((v) => query.isEmpty || v.shortName.toLowerCase().contains(query.toLowerCase()) || v.tag.contains(query))
            .toList();
        return Column(
          children: [
            TextField(
              controller: _msFilter,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                isDense: true,
                hintText: '筛选：普通话 / 粤语 / 日语 / Xiaoxiao…',
                border: OutlineInputBorder(),
                prefixIcon: Icon(Icons.search, size: 16),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView.builder(
                itemCount: voices.length,
                itemBuilder: (_, i) {
                  final v = voices[i];
                  final active = v.shortName == c.player.voice;
                  return ListTile(
                    dense: true,
                    selected: active,
                    title: Text(v.shortName, style: const TextStyle(fontSize: 12.5)),
                    subtitle: Text(v.title, style: const TextStyle(fontSize: 10.5)),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: const Icon(Icons.play_circle_outline, size: 18),
                          tooltip: '试听',
                          onPressed: () => _preview(v.shortName),
                        ),
                        TextButton(onPressed: () => _use(v.shortName), child: const Text('使用')),
                      ],
                    ),
                    onTap: () => _use(v.shortName),
                  );
                },
              ),
            ),
          ],
        );
      case EngineKind.fish:
        final saved = c.config.voicesOf(cfg.id);
        return Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('已保存 ${saved.length} 个发音人，点模型 ID 可直接填入',
                      style: TextStyle(fontSize: 11.5, color: Colors.black45)),
                ),
                TextButton.icon(
                  onPressed: _loadingModels ? null : _queryFish,
                  icon: const Icon(Icons.cloud_download_outlined, size: 15),
                  label: Text(_loadingModels ? '拉取中…' : '拉取我的模型'),
                ),
              ],
            ),
            if (_fishModels.isNotEmpty)
              SizedBox(
                height: 110,
                child: ListView(
                  children: [
                    for (final m in _fishModels)
                      ListTile(
                        dense: true,
                        title: Text(asString(m['title']), style: const TextStyle(fontSize: 12)),
                        subtitle: Text(asString(m['id']), style: const TextStyle(fontSize: 9.5)),
                        onTap: () {
                          setState(() => _customVoice.text = asString(m['id']));
                          _use(asString(m['id']));
                        },
                      ),
                  ],
                ),
              ),
            Expanded(
              child: saved.isEmpty
                  ? const Center(child: Text('还没有保存的发音人，去设置里添加', style: TextStyle(fontSize: 12)))
                  : ListView.builder(
                      itemCount: saved.length,
                      itemBuilder: (_, i) {
                        final v = saved[i];
                        final active = v.voiceId == c.player.voice;
                        return ListTile(
                          dense: true,
                          selected: active,
                          title: Text(v.name, style: const TextStyle(fontSize: 12.5)),
                          subtitle: Text(v.voiceId, style: const TextStyle(fontSize: 9.5)),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: const Icon(Icons.play_circle_outline, size: 18),
                                onPressed: () => _preview(v.voiceId),
                              ),
                              TextButton(onPressed: () => _use(v.voiceId), child: const Text('使用')),
                            ],
                          ),
                          onTap: () => _use(v.voiceId),
                        );
                      },
                    ),
            ),
          ],
        );
      case EngineKind.custom:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('自定义引擎的音色由接口自己决定，直接填字符串即可', style: TextStyle(fontSize: 11.5)),
            const SizedBox(height: 8),
            TextField(
              controller: _customVoice,
              decoration: const InputDecoration(
                labelText: '音色值（{{voice}}）',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ],
        );
    }
  }
}

// ────────────────────────────── 设置 ──────────────────────────────

class SettingsDialog extends StatefulWidget {
  final ReaderController controller;
  const SettingsDialog({super.key, required this.controller});

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  int _tab = 0;
  final ScrollController _logScroll = ScrollController();
  late String _engineId;

  ReaderController get c => widget.controller;

  late final TextEditingController _termCtrl;
  late final TextEditingController _closeCtrl;

  @override
  void initState() {
    super.initState();
    _engineId = c.config.activeEngineId;
    _termCtrl = TextEditingController(text: c.config.rule.terminators);
    _closeCtrl = TextEditingController(text: c.config.rule.closers);
  }

  @override
  void dispose() {
    _termCtrl.dispose();
    _closeCtrl.dispose();
    _logScroll.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2), behavior: SnackBarBehavior.floating),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('设置'),
      content: SizedBox(
        width: 760,
        height: 600,
        child: Column(
          children: [
            Row(
              children: [
                for (final entry in const [(0, '引擎'), (1, '朗读'), (2, '数据'), (3, '日志')])
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: ChoiceChip(
                      label: Text(entry.$2, style: const TextStyle(fontSize: 11.5)),
                      selected: _tab == entry.$1,
                      onSelected: (_) => setState(() => _tab = entry.$1),
                    ),
                  ),
              ],
            ),
            const Divider(),
            Expanded(
              child: IndexedStack(
                index: _tab,
                children: [
                  _buildEngineTab(),
                  _buildReadingTab(),
                  _buildDataTab(),
                  _buildLogTab(),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭'))],
    );
  }

  // ── 引擎页 ──

  Widget _buildEngineTab() {
    final engines = c.config.engines;
    final selected = _firstOrNullOf(engines, (e) => e.id == _engineId);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 210,
          child: Column(
            children: [
              Expanded(
                child: ListView(
                  children: [
                    for (final e in engines)
                      ListTile(
                        dense: true,
                        selected: e.id == _engineId,
                        title: Text(e.name, style: const TextStyle(fontSize: 12.5)),
                        subtitle: Text(
                          '${_kindLabel(e.kind)} · ${e.route.label}${e.enabled ? '' : ' · 已停用'}',
                          style: const TextStyle(fontSize: 10.5),
                        ),
                        onTap: () => setState(() => _engineId = e.id),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(6),
                child: Row(
                  children: [
                    TextButton.icon(
                      onPressed: _addEngine,
                      icon: const Icon(Icons.add, size: 15),
                      label: const Text('新增'),
                    ),
                    TextButton.icon(
                      onPressed: selected == null || engines.length <= 1
                          ? null
                          : () {
                              setState(() {
                                c.config.engines.removeWhere((e) => e.id == selected.id);
                                _engineId = c.config.engines.first.id;
                              });
                              c.switchEngine(_engineId);
                            },
                      icon: const Icon(Icons.delete_outline, size: 15),
                      label: const Text('删除'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const VerticalDivider(width: 1),
        Expanded(
          child: selected == null
              ? const Center(child: Text('选择一个引擎'))
              : EngineEditor(
                  key: ValueKey('${selected.id}-${selected.kind.name}-${selected.hashCode}'),
                  controller: c,
                  config: selected,
                  onSaved: (cfg) {
                    setState(() => _engineId = cfg.id);
                    c.switchEngine(cfg.id);
                  },
                ),
        ),
      ],
    );
  }

  String _kindLabel(EngineKind kind) {
    switch (kind) {
      case EngineKind.microsoft:
        return '微软官方';
      case EngineKind.fish:
        return 'Fish Audio';
      case EngineKind.custom:
        return '自定义 REST';
    }
  }

  void _addEngine() {
    final index = c.config.engines.where((e) => e.kind == EngineKind.custom).length + 1;
    final cfg = EngineConfig(
      id: 'custom_${DateTime.now().millisecondsSinceEpoch}',
      name: '自定义引擎 $index',
      kind: EngineKind.custom,
      enabled: true,
      voice: 'default',
      custom: EngineTemplates.all.first.request.clone(),
    );
    c.config.engines.add(cfg);
    setState(() => _engineId = cfg.id);
    ConfigStore.instance.scheduleSave();
  }

  // ── 朗读页 ──

  Widget _buildReadingTab() {
    final rule = c.config.rule;
    return ListView(
      padding: const EdgeInsets.fromLTRB(4, 8, 12, 24),
      children: [
        const _SectionTitle('朗读'),
        Row(
          children: [
            const SizedBox(width: 62, child: Text('语速', style: TextStyle(fontSize: 12))),
            Expanded(
              child: Slider(
                value: c.config.speed.clamp(0.5, 3.0).toDouble(),
                min: 0.5,
                max: 3.0,
                divisions: 50,
                label: '${c.config.speed.toStringAsFixed(2)}x',
                onChanged: (v) => setState(() => c.config.speed = v),
                onChangeEnd: (v) => c.setSpeed(v),
              ),
            ),
            SizedBox(
              width: 42,
              child: Text('${c.config.speed.toStringAsFixed(2)}x', style: const TextStyle(fontSize: 11)),
            ),
          ],
        ),
        Row(
          children: [
            const SizedBox(width: 62, child: Text('音质', style: TextStyle(fontSize: 12))),
            SegmentedButton<int>(
              segments: const [
                ButtonSegment(value: 64, label: Text('64 kbps', style: TextStyle(fontSize: 11.5))),
                ButtonSegment(value: 128, label: Text('128 kbps', style: TextStyle(fontSize: 11.5))),
              ],
              selected: {c.config.bitrate == 128 ? 128 : 64},
              onSelectionChanged: (v) => c.setBitrate(v.first),
              showSelectedIcon: false,
              style: ButtonStyle(visualDensity: VisualDensity.compact),
            ),
            const SizedBox(width: 8),
            Text('默认 64', style: TextStyle(fontSize: 10.5, color: Colors.black45)),
          ],
        ),
        _slider('每句停顿', c.config.sentenceGapMs.toDouble(), 0, 1500, (v) => c.setSentenceGap(v.round()), suffix: 'ms'),
        _slider('预读句数', c.config.prefetchDepth.toDouble(), 3, 10, (v) => c.setPrefetchDepth(v.round()), suffix: '句'),
        _slider('并发合成', c.config.poolSize.toDouble(), 1, 8, (v) => c.setPoolSize(v.round()), suffix: '路'),
        const SizedBox(height: 8),
        const _SectionTitle('排版'),
        _slider('字号', c.config.fontSize, 12, 30, (v) => c.setTypography(fontSize: v), suffix: 'px'),
        _slider('行距', c.config.lineHeight, 1.2, 2.6, (v) => c.setTypography(lineHeight: v), suffix: ''),
        Row(
          children: [
            Expanded(
              child: SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('自动居中当前句', style: TextStyle(fontSize: 12.5)),
                value: c.config.autoCenter,
                onChanged: (v) {
                  c.setTypography(autoCenter: v);
                  setState(() {});
                },
              ),
            ),
            Expanded(
              child: SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('文字色随背景反转', style: TextStyle(fontSize: 12.5)),
                value: c.config.autoInvertText,
                onChanged: (v) {
                  c.setTypography(autoInvert: v);
                  setState(() {});
                },
              ),
            ),
          ],
        ),
        Row(
          children: [
            _colorField('背景', c.config.bgColor, (v) => c.setColors(bg: v)),
            _colorField('文字', c.config.fgColor, (v) => c.setColors(fg: v)),
            _colorField('高亮', c.config.highlightColor, (v) => c.setColors(highlight: v)),
          ],
        ),
        const Divider(height: 24),
        const _SectionTitle('断句规则（改完点应用，会重新断句）'),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _termCtrl,
                decoration: const InputDecoration(
                  labelText: '终止符',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _closeCtrl,
                decoration: const InputDecoration(
                  labelText: '收尾符（引号/括号）',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        _slider('最短句长', rule.minLen.toDouble(), 2, 40, (v) => rule.minLen = v.round(), suffix: '字'),
        _slider('最长句长', rule.maxLen.toDouble(), 30, 400, (v) => rule.maxLen = v.round(), suffix: '字'),
        Align(
          alignment: Alignment.centerRight,
          child: FilledButton(
            onPressed: () {
              rule.terminators = _termCtrl.text;
              rule.closers = _closeCtrl.text;
              c.applyRule(rule);
              _toast('已按新规则重新断句');
              setState(() {});
            },
            child: const Text('应用并重新断句'),
          ),
        ),
      ],
    );
  }

  Widget _slider(
    String label,
    double value,
    double min,
    double max,
    ValueChanged<double> onChange, {
    String suffix = '',
  }) {
    return Row(
      children: [
        SizedBox(width: 84, child: Text(label, style: const TextStyle(fontSize: 12))),
        Expanded(
          child: Slider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            onChanged: (v) {
              onChange(v);
              setState(() {});
            },
          ),
        ),
        SizedBox(
          width: 62,
          child: Text(
            '${value.toStringAsFixed(max <= 3.2 && min >= 0.4 ? 2 : 0)}$suffix',
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 11.5),
          ),
        ),
      ],
    );
  }

  Widget _colorField(String label, int value, ValueChanged<int> onChange) {
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.only(right: 8, top: 6),
        child: InkWell(
          onTap: () async {
            final picked = await pickColorDialog(context, value);
            if (picked != null) {
              onChange(picked);
              setState(() {});
            }
          },
          child: Row(
            children: [
              Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  color: Color(value),
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(color: Colors.black26),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text('$label ${hexOf(value)}', style: const TextStyle(fontSize: 11.5)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ── 数据页 ──

  Widget _buildDataTab() {
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        const _SectionTitle('存储'),
        _kv('数据目录', AppPaths.root.path),
        _kv('运行模式', AppPaths.portable ? '绿色版（数据在 exe 同级）' : '用户目录（exe 目录不可写）'),
        _kv('解析缓存', '内存 ${BookCache.maxBooks} 本引用 · 不写磁盘副本'),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            const Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '注意：导出的备份 JSON 含 API Key 明文，请勿随手转发或放在公共目录。',
                style: TextStyle(fontSize: 10.5, color: Colors.black54),
              ),
            ),
            OutlinedButton.icon(
              onPressed: () async {
                final path = await c.exportBackup();
                _toast('备份已保存（含 API Key，请妥善保管）：$path');
              },
              icon: const Icon(Icons.save_alt, size: 16),
              label: const Text('导出配置备份'),
            ),
            OutlinedButton.icon(
              onPressed: () async {
                final result = await FilePicker.platform.pickFiles(
                  dialogTitle: '选择备份 json',
                  type: FileType.custom,
                  allowedExtensions: const ['json'],
                );
                final path = result?.files.first.path;
                if (path == null) return;
                try {
                  await c.importBackup(File(path).readAsStringSync());
                  _toast('已恢复配置');
                  setState(() {});
                } catch (e) {
                  _toast('恢复失败：$e');
                }
              },
              icon: const Icon(Icons.restore, size: 16),
              label: const Text('导入配置备份'),
            ),
            OutlinedButton.icon(
              onPressed: () {
                c.clearBookCache();
                setState(() {});
                _toast('内存解析缓存已清理');
              },
              icon: const Icon(Icons.cleaning_services_outlined, size: 16),
              label: const Text('清理解析缓存'),
            ),
            OutlinedButton.icon(
              onPressed: () async {
                final dir = AppPaths.root;
                if (Platform.isWindows) {
                  await Process.run('explorer', [dir.path]);
                } else {
                  await Process.run('xdg-open', [dir.path]);
                }
              },
              icon: const Icon(Icons.folder_open, size: 16),
              label: const Text('打开数据目录'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _kv(String key, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 92, child: Text(key, style: const TextStyle(fontSize: 12, color: Colors.black54))),
          Expanded(child: SelectableText(value, style: const TextStyle(fontSize: 12))),
        ],
      ),
    );
  }

  // ── 日志页 ──

  Widget _buildLogTab() {
    return Column(
      children: [
        Row(
          children: [
            const Text('级别', style: TextStyle(fontSize: 12)),
            const SizedBox(width: 8),
            DropdownButton<LogLevel>(
              value: AppLogger.level,
              items: const [
                DropdownMenuItem(value: LogLevel.error, child: Text('仅错误', style: TextStyle(fontSize: 12))),
                DropdownMenuItem(value: LogLevel.info, child: Text('信息', style: TextStyle(fontSize: 12))),
                DropdownMenuItem(value: LogLevel.all, child: Text('全部', style: TextStyle(fontSize: 12))),
              ],
              onChanged: (v) {
                if (v == null) return;
                AppLogger.setLevel(v);
                c.config.logLevel = v.name;
                ConfigStore.instance.scheduleSave();
                setState(() {});
              },
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: AppLogger.all.map((e) => e.text).join('\n')));
                _toast('日志已复制');
              },
              icon: const Icon(Icons.copy_all, size: 15),
              label: const Text('复制'),
            ),
            TextButton.icon(
              onPressed: () async {
                await AppLogger.clearAll();
                setState(() {});
              },
              icon: const Icon(Icons.delete_sweep_outlined, size: 15),
              label: const Text('清空'),
            ),
            TextButton.icon(
              onPressed: () async {
                if (Platform.isWindows) {
                  await Process.run('explorer', [AppPaths.logs.path]);
                } else {
                  await Process.run('xdg-open', [AppPaths.logs.path]);
                }
              },
              icon: const Icon(Icons.folder_open, size: 15),
              label: const Text('目录'),
            ),
          ],
        ),
        const Divider(),
        Expanded(
          child: ValueListenableBuilder<int>(
            valueListenable: AppLogger.revision,
            builder: (_, __, ___) {
              final lines = AppLogger.tail(400);
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (_logScroll.hasClients &&
                    _logScroll.position.extentAfter < 40) {
                  _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
                }
              });
              return Scrollbar(
                controller: _logScroll,
                child: ListView.builder(
                  controller: _logScroll,
                  itemCount: lines.length,
                  itemBuilder: (_, i) => SelectableText(
                    lines[i].text,
                    style: const TextStyle(fontFamily: 'Consolas', fontSize: 10.5, height: 1.35),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

// ────────────────────────────── 引擎编辑器 ──────────────────────────────

class EngineEditor extends StatefulWidget {
  final ReaderController controller;
  final EngineConfig config;
  final ValueChanged<EngineConfig> onSaved;

  const EngineEditor({
    super.key,
    required this.controller,
    required this.config,
    required this.onSaved,
  });

  @override
  State<EngineEditor> createState() => _EngineEditorState();
}

class _EngineEditorState extends State<EngineEditor> {
  /// 编辑的是草稿副本：取消/直接关窗都不会污染正在使用的引擎
  late EngineConfig _draft;

  late TextEditingController _name;
  late TextEditingController _host;
  late TextEditingController _port;
  late TextEditingController _fishKey;
  late TextEditingController _fishModel;
  late TextEditingController _url;
  late TextEditingController _timeout;
  late TextEditingController _body;
  late TextEditingController _fieldPath;
  late TextEditingController _newVoiceName;
  late TextEditingController _newVoiceId;
  int _headerEpoch = 0;

  @override
  void initState() {
    super.initState();
    _draft = widget.config.clone();
    _name = TextEditingController(text: _draft.name);
    _host = TextEditingController(text: _draft.route.host);
    _port = TextEditingController(text: '${_draft.route.port}');
    _fishKey = TextEditingController(text: _draft.fishKey);
    _fishModel = TextEditingController(text: _draft.fishModel);
    _url = TextEditingController(text: _draft.custom.url);
    _timeout = TextEditingController(text: '${_draft.custom.timeoutSec}');
    _body = TextEditingController(text: _draft.custom.body);
    _fieldPath = TextEditingController(text: _draft.custom.fieldPath);
    _newVoiceName = TextEditingController();
    _newVoiceId = TextEditingController();
  }

  @override
  void dispose() {
    for (final ctrl in [_name, _host, _port, _fishKey, _fishModel, _url, _timeout, _body, _fieldPath, _newVoiceName, _newVoiceId]) {
      ctrl.dispose();
    }
    super.dispose();
  }

  void _toast(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2), behavior: SnackBarBehavior.floating),
    );
  }

  void _save() {
    final draft = _draft
      ..name = _name.text.trim().isEmpty ? _draft.name : _name.text.trim()
      ..route = NetworkRoute(
        mode: _draft.route.mode,
        host: _host.text.trim().isEmpty ? '127.0.0.1' : _host.text.trim(),
        port: int.tryParse(_port.text.trim()) ?? 7890,
      )
      ..fishKey = _fishKey.text.trim()
      ..fishModel = _fishModel.text.trim();

    draft.custom
      ..url = _url.text.trim()
      ..timeoutSec = int.tryParse(_timeout.text.trim()) ?? 60
      ..body = _body.text
      ..fieldPath = _fieldPath.text.trim();

    final engines = widget.controller.config.engines;
    final index = engines.indexWhere((e) => e.id == draft.id);
    // 只把保存后的副本替换回数组，原对象不动
    final saved = draft.clone();
    if (index >= 0) {
      engines[index] = saved;
    } else {
      engines.add(saved);
    }
    HttpClientFactory.invalidate();
    ConfigStore.instance.saveNow();
    widget.onSaved(saved);
    _toast('已保存，代理与连接池已刷新');
    setState(() {});
  }

  Future<void> _test() async {
    final result = await EngineFactory.create(_draft).test();
    if (!mounted) return;
    _toast('${result.success ? '成功' : '失败'} · ${result.latencyMs}ms · ${result.message}');
  }

  @override
  Widget build(BuildContext context) {
    final draft = _draft;
    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            children: [
              Row(
                children: [
                  Expanded(child: _field('名称', _name)),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 150,
                    child: DropdownButtonFormField<EngineKind>(
                      value: draft.kind,
                      decoration: const InputDecoration(labelText: '类型', isDense: true, border: OutlineInputBorder()),
                      items: const [
                        DropdownMenuItem(value: EngineKind.microsoft, child: Text('微软官方', style: TextStyle(fontSize: 12))),
                        DropdownMenuItem(value: EngineKind.fish, child: Text('Fish Audio', style: TextStyle(fontSize: 12))),
                        DropdownMenuItem(value: EngineKind.custom, child: Text('自定义 REST', style: TextStyle(fontSize: 12))),
                      ],
                      onChanged: (v) => setState(() => draft.kind = v ?? EngineKind.microsoft),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Switch(
                    value: draft.enabled,
                    onChanged: (v) => setState(() => draft.enabled = v),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _routeRow(draft),
              const Divider(height: 22),
              if (draft.kind == EngineKind.microsoft) _msFields(draft),
              if (draft.kind == EngineKind.fish) _fishFields(draft),
              if (draft.kind == EngineKind.custom) _customFields(draft),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
          child: Row(
            children: [
              OutlinedButton.icon(
                onPressed: _test,
                icon: const Icon(Icons.wifi_tethering, size: 16),
                label: const Text('连通性测试'),
              ),
              const Spacer(),
              FilledButton(onPressed: _save, child: const Text('保存并应用')),
            ],
          ),
        ),
      ],
    );
  }

  Widget _routeRow(EngineConfig draft) {
    return Row(
      children: [
        SizedBox(
          width: 132,
          child: DropdownButtonFormField<RouteMode>(
            value: draft.route.mode,
            decoration: const InputDecoration(labelText: '网络', isDense: true, border: OutlineInputBorder()),
            items: const [
              DropdownMenuItem(value: RouteMode.system, child: Text('系统代理', style: TextStyle(fontSize: 12))),
              DropdownMenuItem(value: RouteMode.direct, child: Text('直连', style: TextStyle(fontSize: 12))),
              DropdownMenuItem(value: RouteMode.custom, child: Text('自定义代理', style: TextStyle(fontSize: 12))),
            ],
            onChanged: (v) => setState(() => draft.route.mode = v ?? RouteMode.system),
          ),
        ),
        if (draft.route.mode == RouteMode.custom) ...[
          const SizedBox(width: 8),
          SizedBox(width: 160, child: _field('代理主机', _host)),
          const SizedBox(width: 8),
          SizedBox(width: 90, child: _field('端口', _port)),
        ],
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            '系统代理每 25 秒探测一次；连接池按路由复用',
            style: TextStyle(fontSize: 10.5, color: Colors.black45),
          ),
        ),
      ],
    );
  }

  Widget _msFields(EngineConfig draft) {
    final voices = defaultMsVoices46;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle('发音人（46 个内置）'),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<String>(
                value: voices.any((v) => v.shortName == draft.voice) ? draft.voice : voices.first.shortName,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '音色', isDense: true, border: OutlineInputBorder()),
                items: [
                  for (final v in voices)
                    DropdownMenuItem(
                      value: v.shortName,
                      child: Text('${v.tag} · ${v.gender} · ${v.shortName}', style: const TextStyle(fontSize: 11.5)),
                    ),
                ],
                onChanged: (v) => setState(() => draft.voice = v ?? draft.voice),
              ),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 130,
              child: Text('码率跟随全局音质设置', style: TextStyle(fontSize: 10.5, color: Colors.black45)),
            ),
          ],
        ),
        const SizedBox(height: 8),
        const Text(
          '免 Key：启动时自动换取 Token（HMAC-SHA256 签名），Token 与所选路由绑定。',
          style: TextStyle(fontSize: 10.5, color: Colors.black45),
        ),
      ],
    );
  }

  Widget _fishFields(EngineConfig draft) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle('Fish Audio'),
        _field('API Key', _fishKey, obscure: true),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(child: _field('模型 model（如 $defaultFishModel）', _fishModel)),
            const SizedBox(width: 8),
            SizedBox(
              width: 88,
              child: DropdownButtonFormField<String>(
                value: draft.fishFormat,
                decoration: const InputDecoration(labelText: '格式', isDense: true, border: OutlineInputBorder()),
                items: const [
                  DropdownMenuItem(value: 'mp3', child: Text('mp3', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'wav', child: Text('wav', style: TextStyle(fontSize: 12))),
                ],
                onChanged: (v) => setState(() => draft.fishFormat = v ?? 'mp3'),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 110,
              child: DropdownButtonFormField<String>(
                value: draft.fishLatency,
                decoration: const InputDecoration(labelText: '延迟', isDense: true, border: OutlineInputBorder()),
                items: const [
                  DropdownMenuItem(value: 'normal', child: Text('normal', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'balanced', child: Text('balanced', style: TextStyle(fontSize: 12))),
                ],
                onChanged: (v) => setState(() => draft.fishLatency = v ?? 'normal'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            const _SectionTitle('发音人（reference_id）'),
            const Spacer(),
            TextButton.icon(
              onPressed: () {
                draft.voice = _newVoiceId.text.trim();
                widget.controller.addVoice(
                  draft.id,
                  _newVoiceName.text.trim(),
                  _newVoiceId.text.trim(),
                );
                _newVoiceName.clear();
                _newVoiceId.clear();
                setState(() {});
              },
              icon: const Icon(Icons.add, size: 15),
              label: const Text('添加'),
            ),
          ],
        ),
        for (final v in widget.controller.config.voicesOf(draft.id))
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text(v.name, style: const TextStyle(fontSize: 12)),
            subtitle: Text(v.voiceId, style: const TextStyle(fontSize: 9.5)),
            leading: Icon(Icons.record_voice_over_outlined, size: 16),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton(
                  onPressed: () {
                    draft.voice = v.voiceId;
                    setState(() {});
                  },
                  child: const Text('选用'),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 15),
                  onPressed: () {
                    widget.controller.removeVoice(v.id);
                    setState(() {});
                  },
                ),
              ],
            ),
          ),
        Row(
          children: [
            Expanded(child: _field('新发音人备注名', _newVoiceName)),
            const SizedBox(width: 8),
            Expanded(child: _field('模型 ID（reference_id）', _newVoiceId)),
          ],
        ),
      ],
    );
  }

  Widget _customFields(EngineConfig draft) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const _SectionTitle('自定义 REST'),
            const Spacer(),
            DropdownButton<int>(
              hint: const Text('套用模板', style: TextStyle(fontSize: 11.5)),
              items: [
                for (var i = 0; i < EngineTemplates.all.length; i++)
                  DropdownMenuItem(
                    value: i,
                    child: Text('${EngineTemplates.all[i].name} · ${EngineTemplates.all[i].description}',
                        style: const TextStyle(fontSize: 11)),
                  ),
              ],
              onChanged: (i) {
                if (i == null) return;
                setState(() {
                  draft.custom = EngineTemplates.all[i].request.clone();
                  _headerEpoch++;
                  _url.text = draft.custom.url;
                  _body.text = draft.custom.body;
                  _fieldPath.text = draft.custom.fieldPath;
                  _timeout.text = '${draft.custom.timeoutSec}';
                });
              },
            ),
          ],
        ),
        Row(
          children: [
            SizedBox(
              width: 96,
              child: DropdownButtonFormField<String>(
                value: draft.custom.method.toUpperCase(),
                decoration: const InputDecoration(labelText: '方法', isDense: true, border: OutlineInputBorder()),
                items: const [
                  DropdownMenuItem(value: 'POST', child: Text('POST', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'GET', child: Text('GET', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'PUT', child: Text('PUT', style: TextStyle(fontSize: 12))),
                ],
                onChanged: (v) => setState(() => draft.custom.method = (v ?? 'POST').toUpperCase()),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(child: _field('请求 URL', _url)),
            const SizedBox(width: 8),
            SizedBox(
              width: 76,
              child: _field('超时(s)', _timeout, onChanged: (v) => draft.custom.timeoutSec = int.tryParse(v) ?? 60),
            ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _body,
          maxLines: 5,
          style: const TextStyle(fontFamily: 'Consolas', fontSize: 11.5),
          decoration: const InputDecoration(
            labelText: '请求体',
            helperText: '变量：{{text}} {{text_json}} {{voice}} {{speed}} {{rate_percent}} {{rate_value}} {{api_key}} {{format}}',
            helperMaxLines: 2,
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const Text('响应解析', style: TextStyle(fontSize: 12)),
            const SizedBox(width: 8),
            DropdownButton<ResponseMode>(
              value: draft.custom.responseMode,
              items: const [
                DropdownMenuItem(value: ResponseMode.bytes, child: Text('裸流', style: TextStyle(fontSize: 11.5))),
                DropdownMenuItem(value: ResponseMode.base64Json, child: Text('JSON + Base64', style: TextStyle(fontSize: 11.5))),
                DropdownMenuItem(value: ResponseMode.urlJson, child: Text('JSON + URL', style: TextStyle(fontSize: 11.5))),
              ],
              onChanged: (v) => setState(() => draft.custom.responseMode = v ?? ResponseMode.bytes),
            ),
            const SizedBox(width: 12),
            if (draft.custom.responseMode != ResponseMode.bytes)
              SizedBox(width: 180, child: _field('字段路径（如 data.audio）', _fieldPath)),
            const Spacer(),
            DropdownButton<BodyMode>(
              value: draft.custom.bodyMode,
              items: const [
                DropdownMenuItem(value: BodyMode.json, child: Text('JSON 体', style: TextStyle(fontSize: 11.5))),
                DropdownMenuItem(value: BodyMode.text, child: Text('纯文本体', style: TextStyle(fontSize: 11.5))),
                DropdownMenuItem(value: BodyMode.none, child: Text('无请求体', style: TextStyle(fontSize: 11.5))),
              ],
              onChanged: (v) => setState(() => draft.custom.bodyMode = v ?? BodyMode.json),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            const Text('请求头', style: TextStyle(fontSize: 12)),
            TextButton.icon(
              onPressed: () => setState(() {
                draft.custom.headers.add(HeaderPair(name: '', value: ''));
                _headerEpoch++;
              }),
              icon: const Icon(Icons.add, size: 15),
              label: const Text('加一行'),
            ),
            const Spacer(),
            Text('支持 {{api_key}} 等变量', style: TextStyle(fontSize: 10.5, color: Colors.black45)),
          ],
        ),
        KeyedSubtree(key: ValueKey('headers$_headerEpoch'), child: _headersEditor(draft)),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                style: const TextStyle(fontFamily: 'Consolas', fontSize: 11),
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: '粘贴 cURL（-X / -H / -d / --data-raw）',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (value) {
                  final parsed = CurlParser.parse(value);
                  if (parsed == null) {
                    _toast('没识别出 URL');
                    return;
                  }
                  setState(() {
                    draft.custom = parsed;
                    _headerEpoch++;
                    _url.text = parsed.url;
                    _body.text = parsed.body;
                    _fieldPath.text = parsed.fieldPath;
                    _timeout.text = '${parsed.timeoutSec}';
                  });
                  _toast('已导入 cURL（${parsed.headers.length} 个请求头）');
                },
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _headersEditor(EngineConfig draft) {
    return Column(
      children: [
        for (var i = 0; i < draft.custom.headers.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              children: [
                Expanded(
                  flex: 3,
                  child: TextFormField(
                    initialValue: draft.custom.headers[i].name,
                    style: const TextStyle(fontSize: 11.5),
                    decoration: const InputDecoration(isDense: true, hintText: 'Header', border: OutlineInputBorder()),
                    onChanged: (v) => draft.custom.headers[i].name = v,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 6,
                  child: TextFormField(
                    initialValue: draft.custom.headers[i].value,
                    style: const TextStyle(fontSize: 11.5),
                    decoration: const InputDecoration(isDense: true, hintText: 'Value', border: OutlineInputBorder()),
                    onChanged: (v) => draft.custom.headers[i].value = v,
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.remove_circle_outline, size: 17),
                  onPressed: () => setState(() {
                    draft.custom.headers.removeAt(i);
                    _headerEpoch++;
                  }),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _field(String label, TextEditingController controller, {bool obscure = false, ValueChanged<String>? onChanged}) {
    return TextField(
      controller: controller,
      obscureText: obscure,
      style: const TextStyle(fontSize: 12),
      onChanged: onChanged,
      decoration: InputDecoration(
        labelText: label,
        isDense: true,
        border: const OutlineInputBorder(),
      ),
    );
  }
}

// ────────────────────────────── 调色板 ──────────────────────────────

Future<int?> pickColorDialog(BuildContext context, int initial) {
  return showDialog<int>(context: context, builder: (_) => ColorPickerDialog(initial: initial));
}

class ColorPickerDialog extends StatefulWidget {
  final int initial;
  const ColorPickerDialog({super.key, required this.initial});

  @override
  State<ColorPickerDialog> createState() => _ColorPickerDialogState();
}

class _ColorPickerDialogState extends State<ColorPickerDialog> {
  late double _r;
  late double _g;
  late double _b;
  late TextEditingController _hex;

  static const List<int> _presets = [
    0xFFF6F1E7, 0xFFFFFDF5, 0xFFEDF3EC, 0xFFF2F4F7, 0xFFE8EEF5, 0xFF2B2B2B,
    0xFF1E1E1E, 0xFF23343B, 0xFF302A24, 0xFF3A3244, 0xFFFFD54F, 0xFF81C784,
    0xFF64B5F6, 0xFFE57373, 0xFFB39DDB, 0xFF4DB6AC,
  ];

  @override
  void initState() {
    super.initState();
    final color = Color(widget.initial);
    _r = color.red.toDouble();
    _g = color.green.toDouble();
    _b = color.blue.toDouble();
    _hex = TextEditingController(text: hexOf(widget.initial));
  }

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  int get _value => 0xFF000000 | (_r.round() << 16) | (_g.round() << 8) | _b.round();

  void _syncHex() {
    _hex.text = hexOf(_value);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('选择颜色'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              height: 60,
              decoration: BoxDecoration(
                color: Color(_value),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.black26),
              ),
              alignment: Alignment.center,
              child: Text(hexOf(_value),
                  style: TextStyle(color: Color(contrastTextOn(_value)), fontWeight: FontWeight.w600)),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final preset in _presets)
                  InkWell(
                    onTap: () {
                      final color = Color(preset);
                      _r = color.red.toDouble();
                      _g = color.green.toDouble();
                      _b = color.blue.toDouble();
                      _syncHex();
                    },
                    child: Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: Color(preset),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: Colors.black26),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            _channel('R', _r, Colors.red),
            _channel('G', _g, Colors.green),
            _channel('B', _b, Colors.blue),
            TextField(
              controller: _hex,
              decoration: const InputDecoration(labelText: '#RRGGBB', isDense: true, border: OutlineInputBorder()),
              onSubmitted: (v) {
                final color = Color(parseHexInt(v, _value));
                setState(() {
                  _r = color.red.toDouble();
                  _g = color.green.toDouble();
                  _b = color.blue.toDouble();
                  _hex.text = hexOf(_value);
                });
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(context, _value), child: const Text('确定')),
      ],
    );
  }

  Widget _channel(String label, double value, Color color) {
    return Row(
      children: [
        SizedBox(width: 18, child: Text(label, style: const TextStyle(fontSize: 12.5))),
        Expanded(
          child: Slider(
            value: value.clamp(0, 255).toDouble(),
            min: 0,
            max: 255,
            activeColor: color,
            onChanged: (v) {
              switch (label) {
                case 'R':
                  _r = v;
                  break;
                case 'G':
                  _g = v;
                  break;
                default:
                  _b = v;
              }
              _syncHex();
            },
          ),
        ),
        SizedBox(
          width: 34,
          child: Text('${value.round()}', textAlign: TextAlign.right, style: const TextStyle(fontSize: 11)),
        ),
      ],
    );
  }
}

class _SectionTitle extends StatelessWidget {
  final String text;
  const _SectionTitle(this.text);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6, top: 2),
      child: Text(text, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
    );
  }
}
