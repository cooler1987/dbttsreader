// ============================================================================
// ui.dart —— 阅读界面：书架 / 正文高亮 / 悬浮播控 / 设置 / 备份 / 日志
// ============================================================================

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'core.dart';
import 'engine.dart';
import 'player.dart';

// ══════════════════════════════ 主页面 ══════════════════════════════

class HomePage extends StatefulWidget {
  final ReaderController controller;
  const HomePage({super.key, required this.controller});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  ReaderController get c => widget.controller;

  final ScrollController _scroll = ScrollController();
  final Map<int, GlobalKey> _paraKeys = <int, GlobalKey>{};
  final TextEditingController _searchCtrl = TextEditingController();

  Map<int, List<int>> _byPara = <int, List<int>>{};
  String? _bookId;
  int _lastIndex = -1;
  bool _dragging = false;
  bool _showShelf = true;

  List<SearchHit>? _hitSource;
  Map<int, List<List<int>>> _hitRanges = <int, List<List<int>>>{};
  Timer? _searchDebounce;

  int _sideTab = 0; // 0=书架 1=大纲 2=书签
  final GlobalKey _readerKey = GlobalKey();
  final Set<int> _collapsed = <int>{};
  final GlobalKey _outlineCurrentKey = GlobalKey();
  int _lastChapter = -1;

  @override
  void initState() {
    super.initState();
    c.addListener(_onChanged);
    if (c.book != null) {
      _bookId = '${c.book!.id}|${c.book!.ruleSign}|${c.book!.sentences.length}|${c.book!.fullText.length}';
      _rebuildParagraphs();
      _lastChapter = c.player.chapterIndex;
    }
  }

  @override
  void dispose() {
    c.removeListener(_onChanged);
    _searchDebounce?.cancel();
    _scroll.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onChanged() {
    final book = c.book;
    final sign = book == null ? '' : '${book.id}|${book.ruleSign}|${book.sentences.length}|${book.fullText.length}';
    if (sign != _bookId) {
      _bookId = sign;
      _rebuildParagraphs();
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
    setState(() {});
  }

  void _rebuildParagraphs() {
    _byPara = <int, List<int>>{};
    _paraKeys.clear();
    _hitSource = null;
    _hitRanges = <int, List<List<int>>>{};
    final book = c.book;
    if (book == null) return;
    for (var i = 0; i < book.sentences.length; i++) {
      final s = book.sentences[i];
      (_byPara[s.para] ??= <int>[]).add(i);
    }
  }

  Map<int, List<List<int>>> get _hitsBySentence {
    final list = c.searchHits;
    if (!identical(_hitSource, list)) {
      _hitSource = list;
      final map = <int, List<List<int>>>{};
      final b = c.book;
      if (b != null) {
        for (final h in list) {
          if (h.sentence >= b.sentences.length) continue;
          final sent = b.sentences[h.sentence];
          final a = (h.start - sent.start).clamp(0, sent.text.length);
          final z = (h.end - sent.start).clamp(0, sent.text.length);
          if (z > a) (map[h.sentence] ??= <List<int>>[]).add(<int>[a, z]);
        }
      }
      _hitRanges = map;
    }
    return _hitRanges;
  }

  void _scrollToCurrent() {
    final book = c.book;
    final s = c.player.current;
    if (book == null || s == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _paraKeys[s.para]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(ctx, duration: const Duration(milliseconds: 280), alignment: 0.42);
        return;
      }
      if (!_scroll.hasClients) return;
      final max = _scroll.position.maxScrollExtent;
      if (max <= 0) return;
      final frac = s.para / math.max(1, book.paragraphCount - 1);
      final target = (max * frac).clamp(0.0, max).toDouble();
      _scroll.jumpTo(target);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx2 = _paraKeys[s.para]?.currentContext;
        if (ctx2 != null) {
          Scrollable.ensureVisible(ctx2, duration: const Duration(milliseconds: 220), alignment: 0.42);
        }
      });
    });
  }

  void _scrollToHit(SearchHit hit, {int attempt = 0}) {
    final book = c.book;
    if (book == null || hit.sentence >= book.sentences.length) return;
    final para = book.sentences[hit.sentence].para;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _paraKeys[para]?.currentContext;
      final vp = _readerKey.currentContext?.findRenderObject();
      if (ctx == null || vp is! RenderBox || !_scroll.hasClients) {
        if (attempt >= 3) return;
        if (_scroll.hasClients) {
          final max = _scroll.position.maxScrollExtent;
          if (max > 0) {
            final frac = para / math.max(1, book.paragraphCount - 1);
            _scroll.jumpTo((max * frac).clamp(0.0, max).toDouble());
          }
        }
        _scrollToHit(hit, attempt: attempt + 1);
        return;
      }
      final ro = ctx.findRenderObject();
      if (ro is! RenderBox) return;

      double lineTop = 0;
      final idxs = _byPara[para];
      if (idxs != null && idxs.isNotEmpty) {
        final sent = book.sentences[hit.sentence];
        final a = (hit.start - sent.start).clamp(0, sent.text.length);
        final z = (hit.end - sent.start).clamp(0, sent.text.length);
        var before = 0;
        for (final x in idxs) {
          if (x == hit.sentence) break;
          before += book.sentences[x].text.length;
        }
        final tp = TextPainter(
          text: TextSpan(
            style: TextStyle(fontSize: c.config.fontSize, height: c.config.lineHeight, letterSpacing: 0.2),
            children: [for (final x in idxs) TextSpan(text: book.sentences[x].text)],
          ),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: ro.size.width);
        final boxes = tp.getBoxesForSelection(TextSelection(baseOffset: before + a, extentOffset: before + z));
        if (boxes.isNotEmpty) lineTop = boxes.first.top;
        tp.dispose();
      }

      final dy = ro.localToGlobal(Offset.zero, ancestor: vp).dy;
      final vh = _scroll.position.viewportDimension;
      final target = (_scroll.offset + dy + lineTop - vh * 0.44)
          .clamp(0.0, _scroll.position.maxScrollExtent);
      _scroll.animateTo(target, duration: const Duration(milliseconds: 260), curve: Curves.easeOutCubic);
    });
  }

  void _focusNearestHit() {
    final hits = c.searchHits;
    if (hits.isEmpty) return;
    final off = c.player.charOffset;
    var idx = 0;
    for (var i = 0; i < hits.length; i++) {
      if (hits[i].start >= off) {
        idx = i;
        break;
      }
    }
    c.gotoHit(idx);
    final hit = c.currentHit;
    if (hit != null) _scrollToHit(hit);
    setState(() {});
  }

  int? _sentenceAt(Offset local, double width, TextStyle style, List<TextSpan> spans, List<MapEntry<int, String>> entries) {
    final painter = TextPainter(
      text: TextSpan(style: style, children: spans),
      textDirection: TextDirection.ltr,
      maxLines: null,
    )..layout(maxWidth: width);
    final pos = painter.getPositionForOffset(local);
    painter.dispose();
    var acc = 0;
    for (final e in entries) {
      acc += e.value.length;
      if (pos.offset <= acc) return e.key;
    }
    return entries.isEmpty ? null : entries.last.key;
  }

  void _copyPlain(String text, String label) {
    if (text.trim().isEmpty) {
      _toast('没有可复制的内容');
      return;
    }
    Clipboard.setData(ClipboardData(text: text));
    _toast('已复制$label，共 ${text.length} 字');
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
        globalPosition.dx.clamp(0.0, size.width - 8),
        globalPosition.dy.clamp(0.0, size.height - 8),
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
        PopupMenuItem(value: 'clipboard', child: _MenuRow(icon: Icons.content_paste_go, label: '读取剪贴板（临时阅读）')),
        PopupMenuItem(value: 'bookmark', child: _MenuRow(icon: Icons.bookmark_add_outlined, label: '在此添加书签')),
        PopupMenuItem(value: 'fontUp', child: _MenuRow(icon: Icons.text_increase, label: '字号 +1')),
        PopupMenuItem(value: 'fontDown', child: _MenuRow(icon: Icons.text_decrease, label: '字号 -1')),
      ],
    );
    if (!mounted || selected == null) return;
    switch (selected) {
      case 'play':
        c.player.jumpTo(gi);
        _scrollToCurrent();
        break;
      case 'toggle':
        if (c.player.playing) {
          c.player.pause();
        } else {
          c.player.play();
        }
        break;
      case 'copySentence':
        _copyPlain(sentence.text, '本句');
        break;
      case 'copyChapter':
        final ch = book.chapterIndexAt(sentence.start);
        final start = book.chapters[ch].start;
        final end = book.chapters[ch].end;
        _copyPlain(
          book.fullText.substring(start.clamp(0, book.fullText.length), end.clamp(0, book.fullText.length)),
          '本章「${book.chapters[ch].title}」',
        );
        break;
      case 'copyAll':
        _copyPlain(book.fullText, '全文');
        break;
      case 'clipboard':
        await _importClipboard();
        break;
      case 'bookmark':
        c.player.jumpTo(gi, autoplay: false);
        await _showAddBookmark();
        break;
      case 'fontUp':
        c.setTypography(fontSize: (c.config.fontSize + 1).clamp(12, 40));
        break;
      case 'fontDown':
        c.setTypography(fontSize: (c.config.fontSize - 1).clamp(12, 40));
        break;
    }
    if (mounted) setState(() {});
  }

  List<_OutlineNode> _outlineNodes(dynamic book) {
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

  Widget _buildOutline() {
    final book = c.book;
    if (book == null) return const SizedBox.shrink();
    final textColor = c.config.autoInvertText ? contrastTextOn(c.config.bgColor) : c.config.fgColor;
    final rows = <Widget>[];

    void walk(List<_OutlineNode> nodes, int depth) {
      for (final n in nodes) {
        final ch = book.chapters[n.index];
        final active = n.index == c.player.chapterIndex;
        final hasKids = n.children.isNotEmpty;
        final collapsed = _collapsed.contains(n.index);
        rows.add(InkWell(
          key: active ? _outlineCurrentKey : null,
          onTap: () {
            c.player.jumpTo(book.sentenceIndexAt(ch.start), autoplay: false);
            setState(() {});
          },
          child: Container(
            decoration: BoxDecoration(
              color: active ? Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.55)) : null,
              borderRadius: BorderRadius.circular(6),
            ),
            margin: const EdgeInsets.symmetric(vertical: 1, horizontal: 4),
            padding: EdgeInsets.fromLTRB(4 + depth * 14, 5, 6, 5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 18,
                  child: hasKids
                      ? InkWell(
                          borderRadius: BorderRadius.circular(4),
                          onTap: () => setState(() {
                            if (!_collapsed.remove(n.index)) _collapsed.add(n.index);
                          }),
                          child: Icon(collapsed ? Icons.chevron_right : Icons.expand_more,
                              size: 16, color: Color(textColor).withAlpha(170)),
                        )
                      : null,
                ),
                Expanded(
                  child: Text(
                    ch.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.35,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      color: Color(textColor).withAlpha(active ? 255 : 210),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ));
        if (hasKids && !collapsed) walk(n.children, depth + 1);
      }
    }

    walk(_outlineNodes(book), 0);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 6, 6),
          child: Row(
            children: [
              Text('${book.chapters.length} 章', style: TextStyle(fontSize: 12, color: Color(textColor).withAlpha(150))),
              const Spacer(),
              TextButton.icon(
                onPressed: () {
                  final ch = c.player.chapterIndex;
                  if (ch >= 0 && ch < book.chapters.length) {
                    c.player.jumpTo(book.sentenceIndexAt(book.chapters[ch].start), autoplay: false);
                  }
                  setState(() {});
                },
                icon: const Icon(Icons.my_location, size: 14),
                label: const Text('定位当前', style: TextStyle(fontSize: 11)),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: rows.isEmpty
              ? Center(
                  child: Text('本书没有章节结构',
                      style: TextStyle(fontSize: 12, color: Color(textColor).withAlpha(140))),
                )
              : ListView(padding: const EdgeInsets.fromLTRB(0, 6, 0, 40), children: rows),
        ),
      ],
    );
  }

  void _gotoHit(int delta) {
    if (c.searchHits.isEmpty) return;
    c.searchNext(backwards: delta < 0);
    final hit = c.currentHit;
    if (hit != null) _scrollToHit(hit);
    setState(() {});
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
          width: 560,
          height: 520,
          child: ListView.builder(
            itemCount: hits.length,
            itemBuilder: (_, i) {
              final h = hits[i];
              final chapterTitle = book != null && h.chapter < book.chapters.length
                  ? book.chapters[h.chapter].title
                  : '第 ${h.chapter + 1} 章';
              return ListTile(
                dense: true,
                selected: i == c.searchCursor,
                leading: Text('${i + 1}', style: const TextStyle(fontSize: 11)),
                title: Text(h.snippet, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5)),
                subtitle: Text('$chapterTitle · 第 ${h.sentence + 1} 句',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10.5)),
                onTap: () {
                  c.gotoHit(i);
                  Navigator.pop(ctx);
                  _scrollToHit(h);
                  setState(() {});
                },
              );
            },
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭'))],
      ),
    );
  }

  Future<void> _copyText(String mode) async {
    final book = c.book;
    if (book == null) return;
    String text = '';
    String label = '';
    if (mode == 'all') {
      text = book.fullText;
      label = '全文';
    } else if (mode == 'sentence') {
      text = c.player.current?.text ?? '';
      label = '当前句';
    } else {
      final ch = book.chapterIndexAt(c.player.charOffset);
      final start = book.chapters[ch].start;
      final end = book.chapters[ch].end;
      text = book.fullText.substring(start.clamp(0, book.fullText.length), end.clamp(0, book.fullText.length));
      label = '本章「${book.chapters[ch].title}」';
    }
    if (text.trim().isEmpty) {
      _toast('没有可复制的内容');
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    _toast('已复制$label，共 ${text.length} 字');
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 2)));
  }

  Future<void> _pickFile() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择 TXT / Markdown / EPUB',
      type: FileType.custom,
      allowedExtensions: ['txt', 'md', 'markdown', 'epub'],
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

  @override
  Widget build(BuildContext context) {
    final bg = Color(c.config.bgColor);
    return Scaffold(
      backgroundColor: bg,
      body: DropTarget(
        onDragEntered: (_) => setState(() => _dragging = true),
        onDragExited: (_) => setState(() => _dragging = false),
        onDragDone: (detail) async {
          setState(() => _dragging = false);
          for (final file in detail.files) {
            final ext = p.extension(file.path).toLowerCase();
            if (ext == '.txt' || ext == '.md' || ext == '.markdown' || ext == '.epub') {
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
                  child: Row(
                    children: [
                      if (_showShelf) SizedBox(width: 300, child: _buildSidePanel()),
                      Expanded(child: Container(key: _readerKey, child: _buildReader())),
                    ],
                  ),
                ),
              ],
            ),
            if (_dragging)
              Positioned.fill(
                child: Container(
                  color: Colors.black.withAlpha(90),
                  alignment: Alignment.center,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: const Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.file_download_outlined, size: 44),
                        SizedBox(height: 12),
                        Text('松手即可打开（TXT / MD / EPUB）', style: TextStyle(fontSize: 16)),
                      ],
                    ),
                  ),
                ),
              ),
            if (c.book != null)
              Positioned(left: 12, right: 12, bottom: 12, child: _buildControlBar()),
          ],
        ),
      ),
    );
  }

  // ── 顶栏 ──

  Widget _buildTopBar() {
    final textColor = c.config.autoInvertText ? contrastTextOn(c.config.bgColor) : c.config.fgColor;
    final book = c.book;
    final chapter = c.player.chapterTitle;
    final ephemeral = book?.ephemeral ?? false;
    return Container(
      height: 58,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: Color(blendColor(c.config.bgColor, 0xFFFFFF, 0.35)),
        border: Border(bottom: BorderSide(color: Colors.black.withAlpha(18))),
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: '书架',
            icon: Icon(_showShelf ? Icons.menu_open : Icons.menu, color: Color(textColor)),
            onPressed: () => setState(() => _showShelf = !_showShelf),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        book?.title ?? 'TTS 朗读器 · Windows 绿色版',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: Color(textColor)),
                      ),
                    ),
                    if (ephemeral) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE8A33D).withAlpha(38),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text('临时 · 不入书架',
                            style: TextStyle(fontSize: 10, color: Color(0xFF9A6512))),
                      ),
                    ],
                  ],
                ),
                if (book != null)
                  GestureDetector(
                    onTap: () => setState(() {
                      _showShelf = true;
                      _sideTab = 1;
                    }),
                    child: Text(
                      chapter.isEmpty ? '—' : chapter,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: Color(textColor).withAlpha(160)),
                    ),
                  ),
              ],
            ),
          ),
          if (book != null)
            IconButton(
              tooltip: '左侧大纲',
              icon: Icon(Icons.account_tree_outlined, size: 19,
                  color: (_showShelf && _sideTab == 1) ? const Color(0xFF2E6B5E) : Color(textColor)),
              onPressed: () => setState(() {
                if (_showShelf && _sideTab == 1) {
                  _showShelf = false;
                } else {
                  _showShelf = true;
                  _sideTab = 1;
                }
              }),
            ),
          SizedBox(
            width: 214,
            child: TextField(
              controller: _searchCtrl,
              style: const TextStyle(fontSize: 12.5),
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                isDense: true,
                hintText: '全文搜索',
                prefixIcon: const Icon(Icons.search, size: 18),
                suffixIcon: _searchCtrl.text.isEmpty
                    ? null
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (c.searchHits.isNotEmpty)
                            _tinyIcon(
                              icon: Icons.list_alt,
                              tooltip: '结果列表',
                              onTap: _showSearchResults,
                            ),
                          _tinyIcon(
                            icon: Icons.close,
                            tooltip: '清除',
                            onTap: () {
                              _searchDebounce?.cancel();
                              _searchCtrl.clear();
                              c.search('');
                              setState(() {});
                            },
                          ),
                        ],
                      ),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(20)),
                contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              ),
              onChanged: (v) {
                _searchDebounce?.cancel();
                _searchDebounce = Timer(const Duration(milliseconds: 220), () {
                  if (mounted) {
                    c.search(v);
                    _focusNearestHit();
                  }
                });
                setState(() {});
              },
              onSubmitted: (v) {
                _searchDebounce?.cancel();
                c.search(v);
                _focusNearestHit();
              },
            ),
          ),
          IconButton(
            tooltip: '上一处',
            icon: const Icon(Icons.keyboard_arrow_up, size: 20),
            onPressed: c.searchHits.isEmpty ? null : () => _gotoHit(-1),
          ),
          IconButton(
            tooltip: '下一处',
            icon: const Icon(Icons.keyboard_arrow_down, size: 20),
            onPressed: c.searchHits.isEmpty ? null : () => _gotoHit(1),
          ),
          if (c.searchHits.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: Text('${c.searchCursor < 0 ? 0 : c.searchCursor + 1}/${c.searchHits.length}',
                  style: TextStyle(fontSize: 11, color: Color(textColor).withAlpha(170))),
            ),
          PopupMenuButton<String>(
            tooltip: '复制文本',
            icon: const Icon(Icons.copy_all_outlined, size: 20),
            enabled: book != null,
            onSelected: _copyText,
            itemBuilder: (context) => const [
              PopupMenuItem(value: 'chapter', child: Text('复制本章')),
              PopupMenuItem(value: 'all', child: Text('复制全文')),
              PopupMenuItem(value: 'sentence', child: Text('复制当前句')),
            ],
          ),
          IconButton(
            tooltip: '书签',
            icon: const Icon(Icons.bookmarks_outlined, size: 20),
            onPressed: _showBookmarks,
          ),
          IconButton(
            tooltip: '设置',
            icon: const Icon(Icons.settings_outlined, size: 20),
            onPressed: () => showDialog<void>(context: context, builder: (_) => SettingsDialog(controller: c)),
          ),
          if (ephemeral)
            IconButton(
              tooltip: '结束临时阅读',
              icon: const Icon(Icons.close, size: 20),
              onPressed: () async {
                await c.closeBook();
                if (mounted) setState(() {});
              },
            ),
        ],
      ),
    );
  }

  Widget _tinyIcon({required IconData icon, required String tooltip, required VoidCallback onTap}) {
    return Tooltip(
      message: tooltip,
      child: InkResponse(
        radius: 12,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Icon(icon, size: 15, color: Colors.black54),
        ),
      ),
    );
  }

  // ── 左侧抽屉：书架 / 大纲 / 书签 ──

  Widget _buildSidePanel() {
    final textColor = c.config.autoInvertText ? contrastTextOn(c.config.bgColor) : c.config.fgColor;
    final accent = Color(c.config.highlightColor);
    Widget tab(int index, IconData icon, String label, int count) {
      final active = _sideTab == index;
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => setState(() => _sideTab = index),
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 3, vertical: 5),
            padding: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(
              color: active ? accent.withAlpha(28) : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(
              children: [
                Icon(icon, size: 17, color: active ? accent : Color(textColor).withAlpha(150)),
                const SizedBox(height: 2),
                Text('$label${count > 0 ? ' $count' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                        color: active ? accent : Color(textColor).withAlpha(170))),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: Color(blendColor(c.config.bgColor, 0x000000, 0.05)),
        border: Border(right: BorderSide(color: Colors.black.withAlpha(18))),
      ),
      child: Column(
        children: [
          Row(
            children: [
              tab(0, Icons.library_books_outlined, '书架', c.shelf.length),
              tab(1, Icons.account_tree_outlined, '大纲', c.book?.chapters.length ?? 0),
              tab(2, Icons.bookmarks_outlined, '书签', c.bookmarks.length),
            ],
          ),
          Divider(height: 1, color: Colors.black.withAlpha(14)),
          Expanded(
            child: switch (_sideTab) {
              1 => _buildOutline(),
              2 => _buildBookmarkList(),
              _ => _buildShelf(),
            },
          ),
        ],
      ),
    );
  }

  // ── 书架 ──

  Widget _buildShelf() {
    final textColor = c.config.autoInvertText ? contrastTextOn(c.config.bgColor) : c.config.fgColor;
    final cardBg = Color(blendColor(c.config.bgColor, 0xFFFFFF, 0.62));
    final cardText = Color(contrastTextOn(cardBg.value));
    final accent = Color(c.config.highlightColor);
    return Container(
      decoration: const BoxDecoration(color: Colors.transparent),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 6, 4),
            child: Row(
              children: [
                Text('${c.shelf.length} 本', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Color(textColor))),
                const Spacer(),
                IconButton(
                  tooltip: '打开文件',
                  iconSize: 19,
                  icon: Icon(Icons.add, color: Color(textColor)),
                  onPressed: _pickFile,
                ),
                IconButton(
                  tooltip: '临时阅读剪贴板（不入书架）',
                  iconSize: 18,
                  icon: Icon(Icons.content_paste_go, color: Color(textColor)),
                  onPressed: _importClipboard,
                ),
              ],
            ),
          ),
          Expanded(
            child: c.shelf.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(18),
                      child: Text('拖入 TXT / MD / EPUB\n或点击 + 打开文件\n\n剪贴板按钮可临时读一段文字',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12.5, height: 1.7, color: Color(textColor).withAlpha(150))),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(10, 4, 10, 140),
                    itemCount: c.shelf.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (context, i) {
                      final e = c.shelf[i];
                      final active = c.book?.id == e.id;
                      return Container(
                        decoration: BoxDecoration(
                          color: active ? Color(blendColor(c.config.bgColor, 0xFFFFFF, 0.86)) : cardBg,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: active ? accent : cardText.withAlpha(22),
                            width: active ? 1.4 : 1,
                          ),
                          boxShadow: [
                            BoxShadow(color: Colors.black.withAlpha(active ? 16 : 8), blurRadius: active ? 8 : 4, offset: const Offset(0, 2)),
                          ],
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: IntrinsicHeight(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Container(width: 4, color: active ? accent : accent.withAlpha(60)),
                              Expanded(
                              child: InkWell(
                                onTap: () => c.openShelf(e),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(10, 10, 4, 10),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              e.title,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                height: 1.3,
                                                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                                                color: cardText,
                                              ),
                                            ),
                                          ),
                                          if (active)
                                            Container(
                                              margin: const EdgeInsets.only(left: 4),
                                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                              decoration: BoxDecoration(color: accent.withAlpha(30), borderRadius: BorderRadius.circular(3)),
                                              child: Text('在读', style: TextStyle(fontSize: 9.5, color: cardText.withAlpha(220))),
                                            ),
                                          IconButton(
                                            visualDensity: VisualDensity.compact,
                                            iconSize: 14,
                                            tooltip: '移出书架',
                                            icon: Icon(Icons.close, color: cardText.withAlpha(110)),
                                            onPressed: () => c.removeShelf(e.id),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 8),
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(2),
                                        child: LinearProgressIndicator(
                                          value: e.progress.clamp(0.0, 1.0),
                                          minHeight: 3,
                                          backgroundColor: cardText.withAlpha(24),
                                          valueColor: AlwaysStoppedAnimation<Color>(accent),
                                        ),
                                      ),
                                      const SizedBox(height: 5),
                                      Text(
                                        '${(e.progress * 100).toStringAsFixed(0)}%  ·  ${e.format.toUpperCase()}  ·  ${formatFileSize(e.size)}',
                                        style: TextStyle(fontSize: 10, color: cardText.withAlpha(150)),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildBookmarkList() {
    final textColor = c.config.autoInvertText ? contrastTextOn(c.config.bgColor) : c.config.fgColor;
    final list = c.bookmarks;
    if (list.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Text('还没有书签\n在正文上点右键 →「在此添加书签」',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, height: 1.7, color: Color(textColor).withAlpha(140))),
        ),
      );
    }
    final cardBg = Color(blendColor(c.config.bgColor, 0xFFFFFF, 0.62));
    final cardText = Color(contrastTextOn(cardBg.value));
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 40),
      itemCount: list.length,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (context, i) {
        final m = list[i];
        return Container(
          decoration: BoxDecoration(
            color: cardBg,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: cardText.withAlpha(20)),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(9),
            onTap: () async {
              await c.openBookmark(m);
              if (mounted) setState(() {});
            },
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(m.bookTitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cardText)),
                        const SizedBox(height: 3),
                        Text(m.note.isEmpty ? '（无备注）' : m.note,
                            maxLines: 2, overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, color: cardText.withAlpha(170))),
                        const SizedBox(height: 3),
                        Text(m.createdAt.replaceFirst('T', ' ').split('.').first,
                            style: TextStyle(fontSize: 9.5, color: cardText.withAlpha(120))),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '删除书签',
                    iconSize: 15,
                    icon: Icon(Icons.delete_outline, color: cardText.withAlpha(120)),
                    onPressed: () {
                      c.removeBookmark(m.id);
                      setState(() {});
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ── 正文 ──

  Widget _buildReader() {
    final book = c.book;
    if (book == null) {
      final textColor = c.config.autoInvertText ? contrastTextOn(c.config.bgColor) : c.config.fgColor;
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.record_voice_over_outlined, size: 64, color: Color(textColor).withAlpha(90)),
            const SizedBox(height: 16),
            Text('把 TXT / Markdown / EPUB 拖进来',
                style: TextStyle(fontSize: 18, color: Color(textColor))),
            const SizedBox(height: 8),
            Text('或使用左上角「打开文件」与「导入剪贴板」',
                style: TextStyle(fontSize: 13, color: Color(textColor).withAlpha(150))),
            const SizedBox(height: 24),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FilledButton.tonalIcon(onPressed: _pickFile, icon: const Icon(Icons.folder_open), label: const Text('打开文件')),
                const SizedBox(width: 12),
                OutlinedButton.icon(
                    onPressed: _importClipboard, icon: const Icon(Icons.content_paste), label: const Text('剪贴板')),
              ],
            ),
          ],
        ),
      );
    }

    final total = book.paragraphCount;
    return ListView.builder(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(30, 18, 30, 190),
      itemCount: total,
      itemBuilder: (context, index) => _buildParagraph(index),
    );
  }

  Widget _buildParagraph(int pIndex) {
    final book = c.book;
    if (book == null) return const SizedBox.shrink();
    final idxs = _byPara[pIndex];
    if (idxs == null || idxs.isEmpty) return const SizedBox(height: 10);

    final textColor = c.config.autoInvertText ? contrastTextOn(c.config.bgColor) : c.config.fgColor;
    final baseStyle = TextStyle(
      fontSize: c.config.fontSize,
      height: c.config.lineHeight,
      color: Color(textColor),
      letterSpacing: 0.2,
    );
    final currentColor = Color(blendColor(c.config.highlightColor, c.config.bgColor, 0.78));
    final hitColor = Color(blendColor(0xFFF2C94C, c.config.bgColor, 0.30));
    final hits = _hitsBySentence;

    final spans = <TextSpan>[];
    final entries = <MapEntry<int, String>>[];
    for (final gi in idxs) {
      final s = book.sentences[gi];
      final isCurrent = gi == c.player.index;
      TextStyle st = baseStyle;
      if (isCurrent) {
        st = st.copyWith(
          backgroundColor: currentColor,
          fontWeight: FontWeight.w600,
          color: Color(contrastTextOn(currentColor.value)),
        );
      }
      final ranges = hits[gi];
      if (ranges == null || ranges.isEmpty) {
        spans.add(TextSpan(text: s.text, style: st));
      } else {
        var cursor = 0;
        final cur = c.currentHit;
        for (final r in ranges) {
          final a = r[0].clamp(0, s.text.length);
          final z = r[1].clamp(a, s.text.length);
          if (a > cursor) spans.add(TextSpan(text: s.text.substring(cursor, a), style: st));
          if (z > a) {
            final isCurHit = cur != null &&
                cur.sentence == gi &&
                (cur.start - s.start) == a &&
                (cur.end - s.start) == z;
            final bg = isCurHit
                ? const Color(0xFFF2994A)
                : (isCurrent ? Color(blendColor(0xFFF2C94C, currentColor.value, 0.55)) : hitColor);
            spans.add(TextSpan(
              text: s.text.substring(a, z),
              style: st.copyWith(
                backgroundColor: bg,
                fontWeight: FontWeight.w700,
                color: Color(contrastTextOn(bg.value)),
              ),
            ));
          }
          cursor = z;
        }
        if (cursor < s.text.length) spans.add(TextSpan(text: s.text.substring(cursor), style: st));
      }
      entries.add(MapEntry(gi, s.text));
    }

    final key = _paraKeys.putIfAbsent(pIndex, () => GlobalKey());
    if (_paraKeys.length > 400) {
      final keep = c.player.current?.para ?? 0;
      _paraKeys.removeWhere((k, v) => k != keep && k != pIndex);
    }

    return Padding(
      key: key,
      padding: const EdgeInsets.only(bottom: 13),
      child: LayoutBuilder(
        builder: (context, constraints) {
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) {
              final gi = _sentenceAt(details.localPosition, constraints.maxWidth, baseStyle, spans, entries);
              if (gi != null) c.player.jumpTo(gi);
            },
            onSecondaryTapDown: (details) {
              final gi = _sentenceAt(details.localPosition, constraints.maxWidth, baseStyle, spans, entries);
              if (gi != null) _showParagraphMenu(gi, details.globalPosition);
            },
            child: Text.rich(
              TextSpan(style: baseStyle, children: spans),
              textAlign: TextAlign.justify,
            ),
          );
        },
      ),
    );
  }

  // ── 播控栏 ──

  Widget _buildControlBar() {
    final player = c.player;
    final total = player.total;
    final value = total <= 1 ? 0.0 : player.index.toDouble().clamp(0.0, (total - 1).toDouble()).toDouble();
    return Material(
      elevation: 8,
      color: Colors.white,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                IconButton(
                  iconSize: 30,
                  tooltip: player.playing ? '暂停' : '播放',
                  icon: Icon(player.playing ? Icons.pause_circle_filled : Icons.play_circle_filled,
                      color: const Color(0xFF2E6B5E)),
                  onPressed: player.toggle,
                ),
                IconButton(
                  tooltip: '上一句',
                  icon: const Icon(Icons.skip_previous, size: 22),
                  onPressed: player.previous,
                ),
                Expanded(
                  child: Slider(
                    value: value,
                    min: 0,
                    max: total <= 1 ? 1 : (total - 1).toDouble(),
                    onChanged: (v) => player.jumpTo(v.round(), autoplay: false),
                    onChangeEnd: (v) => player.jumpTo(v.round()),
                  ),
                ),
                IconButton(
                  tooltip: '下一句',
                  icon: const Icon(Icons.skip_next, size: 22),
                  onPressed: player.next,
                ),
                SizedBox(
                  width: 74,
                  child: Text('${total == 0 ? 0 : player.index + 1}/$total',
                      textAlign: TextAlign.center, style: const TextStyle(fontSize: 11.5)),
                ),
              ],
            ),
            Row(
              children: [
                const SizedBox(width: 4),
                _miniDrop(
                  label: '${player.speed}x',
                  icon: Icons.speed,
                  onTap: _showSpeedMenu,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _miniDrop(
                    label: _voiceShortName(player.voice),
                    icon: Icons.record_voice_over,
                    onTap: _showVoicePicker,
                  ),
                ),
                const SizedBox(width: 6),
                _miniDrop(label: player.sleepLabel, icon: Icons.bedtime_outlined, onTap: _showSleepMenu),
                const SizedBox(width: 6),
                Tooltip(
                  message: '内存缓冲：已备 ${player.bufferedAhead}/${player.prefetchTarget} 句'
                      '（${(player.bufferedBytes / 1024).toStringAsFixed(0)} KB）\n磁盘缓冲文件：0（不落盘）',
                  child: _miniDrop(
                    label: '缓存 ${player.bufferedAhead}/${player.prefetchTarget}',
                    icon: Icons.memory,
                    onTap: () => _toast(
                      '内存缓冲 ${player.bufferedAhead}/${player.prefetchTarget} 句，共 '
                      '${(player.bufferedBytes / 1024).toStringAsFixed(0)} KB；'
                      '已缓存 ${player.bufferedCount} 句。音频只放内存，不写缓冲文件。',
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '跟读居中',
                  iconSize: 19,
                  icon: Icon(Icons.vertical_align_center,
                      color: c.config.autoCenter ? const Color(0xFF2E6B5E) : Colors.grey),
                  onPressed: () {
                    c.setTypography(autoCenter: !c.config.autoCenter);
                    if (c.config.autoCenter) _scrollToCurrent();
                  },
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '导出 MP3',
                  iconSize: 19,
                  icon: const Icon(Icons.file_download_outlined),
                  onPressed: _exportMp3,
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '书签',
                  iconSize: 19,
                  icon: const Icon(Icons.bookmark_add_outlined),
                  onPressed: _showAddBookmark,
                ),
                if (player.error != null)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: player.error!,
                    iconSize: 19,
                    icon: const Icon(Icons.error_outline, color: Colors.redAccent),
                    onPressed: () => _toast(player.error!),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _miniDrop({required String label, required IconData icon, required VoidCallback onTap}) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: const Color(0xFFF1EFEA),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: const Color(0xFF4A4A4A)),
            const SizedBox(width: 4),
            Flexible(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11.5, color: Color(0xFF3A3A3A))),
            ),
            const Icon(Icons.arrow_drop_down, size: 15),
          ],
        ),
      ),
    );
  }

  String _voiceShortName(String voice) {
    if (voice.isEmpty) return '发音人';
    for (final v in c.config.voices) {
      if (v.voiceId == voice && v.engineId == c.config.activeEngineId) return v.name;
    }
    if (c.config.activeEngine?.kind == EngineKind.fish) {
      return voice.length > 10 ? 'Fish ${voice.substring(0, 8)}…' : 'Fish $voice';
    }
    final parts = voice.split('-');
    return parts.length >= 3 ? parts.last.replaceAll('Neural', '') : voice;
  }

  // ── 弹窗：语速 ──

  void _showSpeedMenu() {
    var v = c.player.speed;
    showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('朗读倍速'),
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Slider(
                        value: v.clamp(0.5, 3.0).toDouble(),
                        min: 0.5,
                        max: 3.0,
                        divisions: 50,
                        label: '${v.toStringAsFixed(2)}x',
                        onChanged: (x) {
                          setLocal(() => v = x);
                          c.player.setSpeed(x);
                        },
                      ),
                    ),
                    Text('${v.toStringAsFixed(2)}x', style: const TextStyle(fontSize: 13)),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  children: [0.75, 1.25, 1.5, 1.75, 2.0].map((x) {
                    return ActionChip(
                      label: Text('${x}x', style: const TextStyle(fontSize: 11.5)),
                      onPressed: () {
                        setLocal(() => v = x);
                        c.player.setSpeed(x);
                      },
                    );
                  }).toList(),
                ),
              ],
            ),
          ),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('完成'))],
        ),
      ),
    );
  }

  // ── 弹窗：睡眠 ──

  void _showSleepMenu() {
    showModalBottomSheet<void>(
      context: context,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(padding: EdgeInsets.all(12), child: Text('睡眠定时', style: TextStyle(fontWeight: FontWeight.w600))),
            for (final m in [15, 30, 45, 60, 90])
              ListTile(
                dense: true,
                title: Text('$m 分钟后暂停'),
                onTap: () {
                  c.player.setSleepCountdown(Duration(minutes: m));
                  Navigator.pop(context);
                },
              ),
            ListTile(
              dense: true,
              title: const Text('读完本章后暂停'),
              onTap: () {
                c.player.setSleepChapterEnd();
                Navigator.pop(context);
              },
            ),
            ListTile(
              dense: true,
              title: const Text('关闭定时'),
              onTap: () {
                c.player.cancelSleep();
                Navigator.pop(context);
              },
            ),
          ],
        ),
      ),
    );
  }

  // ── 弹窗：音色 ──

  Future<void> _showVoicePicker() async {
    final cfg = c.config.activeEngine;
    if (cfg == null) return;
    await showDialog<void>(
      context: context,
      builder: (_) => VoicePickerDialog(
        controller: c,
        engineConfig: cfg,
        onPicked: (voice) {
          c.player.setVoice(voice);
        },
      ),
    );
    setState(() {});
  }

  // ── 弹窗：章节 / 书签 ──



  Future<void> _showAddBookmark() async {
    if (c.book == null) return;
    final noteCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('添加书签'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('当前位置：${c.player.chapterTitle}',
                style: const TextStyle(fontSize: 12.5, color: Colors.black54)),
            const SizedBox(height: 10),
            TextField(
              controller: noteCtrl,
              maxLines: 3,
              decoration: const InputDecoration(hintText: '备注（可留空）', border: OutlineInputBorder()),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('保存')),
        ],
      ),
    );
    if (ok == true) {
      c.addBookmark(noteCtrl.text.trim());
      _toast('已添加书签');
    }
    noteCtrl.dispose();
  }

  void _showBookmarks() {
    setState(() {
      _showShelf = true;
      _sideTab = 2;
    });
  }

  // ── 导出 MP3 ──

  Future<void> _exportMp3() async {
    final book = c.book;
    final engine = c.engine;
    if (book == null || engine == null) {
      _toast('请先打开书籍并选择引擎');
      return;
    }
    final path = await FilePicker.platform.saveFile(
      dialogTitle: '导出 MP3',
      fileName: '${book.title}.mp3',
      type: FileType.custom,
      allowedExtensions: ['mp3'],
    );
    if (path == null) return;

    var cancelled = false;
    var total = book.sentences.length;
    final progress = ValueNotifier<double>(0);
    final label = ValueNotifier<String>('准备中…');

    BuildContext? exportDialogCtx;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        exportDialogCtx = dialogContext;
        return AlertDialog(
        title: const Text('批量合成中'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ValueListenableBuilder<double>(
                valueListenable: progress,
                builder: (context, v, _) => LinearProgressIndicator(value: v),
              ),
              const SizedBox(height: 10),
              ValueListenableBuilder<String>(
                valueListenable: label,
                builder: (context, v, _) => Text(v, style: const TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              cancelled = true;
              Navigator.pop(dialogContext);
            },
            child: const Text('后台继续 / 关闭'),
          ),
        ],
      );
      },
    );

    try {
      final written = await Mp3Exporter.export(
        sentences: book.sentences,
        engine: engine,
        voice: c.player.voice,
        speed: c.player.speed,
        poolSize: c.config.poolSize,
        outPath: path,
        cancelled: () => cancelled,
        onProgress: (d, t) {
          total = t;
          progress.value = t == 0 ? 0 : d / t;
          label.value = '$d / $t 句（并发 ${c.config.poolSize}）';
        },
      );
      _toast('导出完成：$written/$total 句');
    } catch (e) {
      _toast('导出失败：$e');
      AppLogger.error('导出失败', e);
    } finally {
      final ctx = exportDialogCtx;
      if (ctx != null && ctx.mounted) {
        Navigator.of(ctx).maybePop();
      }
      // 等弹窗真正卸载后再释放 ValueNotifier，避免 "used after disposed"
      Future<void>.delayed(const Duration(milliseconds: 300), () {
        progress.dispose();
        label.dispose();
      });
    }
  }
}

class _MenuRow extends StatelessWidget {
  final IconData icon;
  final String label;
  const _MenuRow({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16),
        const SizedBox(width: 10),
        Text(label, style: const TextStyle(fontSize: 12.5)),
      ],
    );
  }
}

class _OutlineNode {
  final int index;
  final int level;
  final List<_OutlineNode> children = <_OutlineNode>[];
  _OutlineNode(this.index, this.level);
}

// ══════════════════════════════ 发音设置 ══════════════════════════════

class VoicePickerDialog extends StatefulWidget {
  final ReaderController controller;
  final EngineConfig engineConfig;
  final ValueChanged<String> onPicked;
  final bool showEngineSwitch;
  final bool showSpeed;

  const VoicePickerDialog({
    super.key,
    required this.controller,
    required this.engineConfig,
    required this.onPicked,
    this.showEngineSwitch = true,
    this.showSpeed = true,
  });

  @override
  State<VoicePickerDialog> createState() => _VoicePickerDialogState();
}

class _VoicePickerDialogState extends State<VoicePickerDialog> {
  late String _engineId;
  late double _speed;
  AudioSink? _previewSink;
  final TextEditingController _filter = TextEditingController();
  final TextEditingController _fishId = TextEditingController();
  final TextEditingController _custom = TextEditingController();
  final TextEditingController _addName = TextEditingController();
  final TextEditingController _addId = TextEditingController();
  Map<String, dynamic>? _fishInfo;
  bool _fishLoading = false;
  bool _previewing = false;

  @override
  void initState() {
    super.initState();
    _engineId = widget.engineConfig.id;
    _speed = widget.controller.player.speed;
    if (widget.engineConfig.kind == EngineKind.fish) {
      _fishId.text = widget.engineConfig.voice;
    }
    _custom.text = widget.engineConfig.voice;
  }

  @override
  void dispose() {
    _filter.dispose();
    _fishId.dispose();
    _custom.dispose();
    _addName.dispose();
    _addId.dispose();
    _previewSink?.dispose();
    super.dispose();
  }

  EngineConfig get _cfg {
    for (final e in widget.controller.config.engines) {
      if (e.id == _engineId) return e;
    }
    return widget.engineConfig;
  }

  void _toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), duration: const Duration(seconds: 2)));
  }

  void _use(String voiceId, [String? label]) {
    if (voiceId.trim().isEmpty) {
      _toast('发音人 ID 不能为空');
      return;
    }
    widget.onPicked(voiceId.trim());
    if (widget.showEngineSwitch) {
      widget.controller.selectVoice(_engineId, voiceId.trim());
      widget.controller.switchEngine(_engineId);
    }
    setState(() {});
    _toast('已使用${label == null ? '' : '「$label」'}，当前 ${_cfg.name}');
  }

  Future<void> _preview(String voiceId, String label) async {
    if (_previewing) return;
    setState(() => _previewing = true);
    try {
      final engine = EngineFactory.create(_cfg);
      final bytes = await engine.synthesize(
        text: '你好，我是$label。现在用这个声音给你朗读一段文字。',
        voice: voiceId,
        speed: _speed,
      );
      final sink = _previewSink ??= AudioSink();
      await sink.playBytes(bytes);
    } catch (e) {
      _toast('试听失败：$e');
    } finally {
      if (mounted) setState(() => _previewing = false);
    }
  }

  Future<void> _queryFish() async {
    final id = _fishId.text.trim();
    if (id.isEmpty) {
      _toast('请先填写 Fish 发音人 ID');
      return;
    }
    setState(() {
      _fishLoading = true;
      _fishInfo = null;
    });
    try {
      final engine = FishEngine(_cfg);
      final info = await engine.modelInfo(id);
      setState(() => _fishInfo = info);
      if (info.isEmpty) _toast('没有查到这个发音人，请核对 ID');
    } catch (e) {
      _toast('查询失败：$e');
    } finally {
      if (mounted) setState(() => _fishLoading = false);
    }
  }

  Future<void> _renameVoice(VoiceEntry v) async {
    final ctrl = TextEditingController(text: v.name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改发音人名称'),
        content: TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(border: OutlineInputBorder())),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
        ],
      ),
    );
    if (ok == true) {
      widget.controller.renameVoice(v.id, ctrl.text.trim());
      setState(() {});
    }
    ctrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final kind = _cfg.kind;
    final voices = widget.controller.config.voicesOf(_engineId);
    final query = _filter.text.trim().toLowerCase();
    final msVoices = defaultMsVoices46.where((v) {
      if (query.isEmpty) return true;
      return v.shortName.toLowerCase().contains(query) ||
          v.tag.toLowerCase().contains(query) ||
          v.title.toLowerCase().contains(query) ||
          v.locale.toLowerCase().contains(query);
    }).toList();
    if (kind == EngineKind.microsoft) {
      msVoices.sort((a, b) {
        final av = _cfg.voice == a.shortName ? 0 : 1;
        final bv = _cfg.voice == b.shortName ? 0 : 1;
        return av - bv;
      });
    }

    final media = MediaQuery.of(context).size;
    final dialogHeight = math.min(560.0, math.max(400.0, media.height - 200));
    return AlertDialog(
      title: const Text('发音设置'),
      content: SizedBox(
        width: 700,
        height: dialogHeight,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.showEngineSwitch)
              Row(
                children: [
                  const SizedBox(width: 42, child: Text('引擎', style: TextStyle(fontSize: 12.5))),
                  DropdownButton<String>(
                    value: _engineId,
                    isDense: true,
                    items: [
                      for (final e in widget.controller.config.engines)
                        DropdownMenuItem(
                          value: e.id,
                          child: Text(
                            '${e.name}（${_kindLabel(e.kind)}）${e.enabled ? '' : ' · 未启用'}',
                            style: const TextStyle(fontSize: 12.5),
                          ),
                        ),
                    ],
                    onChanged: (v) {
                      if (v == null) return;
                      widget.controller.switchEngine(v);
                      setState(() {
                        _engineId = v;
                        _fishInfo = null;
                        _fishId.text = _cfg.voice;
                        _custom.text = _cfg.voice;
                      });
                    },
                  ),
                  const SizedBox(width: 12),
                  if (_cfg.id == widget.controller.config.activeEngineId)
                    const Chip(label: Text('当前朗读引擎', style: TextStyle(fontSize: 10.5)), visualDensity: VisualDensity.compact, padding: EdgeInsets.zero),
                ],
              ),
            if (widget.showSpeed)
              Row(
                children: [
                  const SizedBox(width: 42, child: Text('语速', style: TextStyle(fontSize: 12.5))),
                  Expanded(
                    child: Slider(
                      value: _speed.clamp(0.5, 3.0).toDouble(),
                      min: 0.5,
                      max: 3.0,
                      divisions: 50,
                      label: '${_speed.toStringAsFixed(2)}x',
                      onChanged: (v) {
                        setState(() => _speed = v);
                        widget.controller.player.setSpeed(v);
                      },
                    ),
                  ),
                  Text('${_speed.toStringAsFixed(2)}x', style: const TextStyle(fontSize: 12.5)),
                ],
              ),
            const Divider(height: 14),
            Expanded(child: _buildEnginePane(kind, msVoices)),
            const Divider(height: 14),
            Row(
              children: [
                Text('我的发音人 · ${_cfg.name}', style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                const SizedBox(width: 6),
                Text('${voices.length}', style: const TextStyle(fontSize: 10.5, color: Colors.black45)),
                const Spacer(),
                SizedBox(
                  width: 110,
                  child: TextField(
                    controller: _addName,
                    style: const TextStyle(fontSize: 11.5),
                    decoration: const InputDecoration(isDense: true, hintText: '名称', border: OutlineInputBorder()),
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  width: 200,
                  child: TextField(
                    controller: _addId,
                    style: const TextStyle(fontSize: 11.5),
                    decoration: const InputDecoration(isDense: true, hintText: '发音人 ID / voice', border: OutlineInputBorder()),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: '添加为我的发音人',
                  icon: const Icon(Icons.add_circle_outline, size: 19),
                  onPressed: () {
                    final id = _addId.text.trim();
                    if (id.isEmpty) {
                      _toast('请填写发音人 ID');
                      return;
                    }
                    widget.controller.addVoice(_addName.text, id, engineId: _engineId);
                    _addName.clear();
                    _addId.clear();
                    setState(() {});
                  },
                ),
              ],
            ),
            SizedBox(
              height: 132,
              child: voices.isEmpty
                  ? Center(
                      child: Text('还没有保存的发音人，可在上方选中后点「收藏」',
                          style: TextStyle(fontSize: 11.5, color: Colors.black.withAlpha(120))),
                    )
                  : ListView.builder(
                      itemCount: voices.length,
                      itemBuilder: (ctx, i) {
                        final v = voices[i];
                        final active = _cfg.voice == v.voiceId;
                        return ListTile(
                          dense: true,
                          visualDensity: VisualDensity.compact,
                          selected: active,
                          title: Text(v.name, style: const TextStyle(fontSize: 12.5)),
                          subtitle: Text(v.voiceId, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10)),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: '试听',
                                iconSize: 18,
                                icon: const Icon(Icons.play_circle_outline),
                                onPressed: _previewing ? null : () => _preview(v.voiceId, v.name),
                              ),
                              TextButton(onPressed: () => _use(v.voiceId, v.name), child: const Text('使用', style: TextStyle(fontSize: 11.5))),
                              PopupMenuButton<String>(
                                tooltip: '更多',
                                iconSize: 17,
                                onSelected: (act) {
                                  if (act == 'rename') {
                                    _renameVoice(v);
                                  } else if (act == 'delete') {
                                    widget.controller.removeVoice(v.id);
                                    setState(() {});
                                  }
                                },
                                itemBuilder: (_) => const [
                                  PopupMenuItem(value: 'rename', child: Text('修改名称')),
                                  PopupMenuItem(value: 'delete', child: Text('删除')),
                                ],
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('完成'))],
    );
  }

  String _kindLabel(EngineKind k) {
    switch (k) {
      case EngineKind.microsoft:
        return '微软';
      case EngineKind.fish:
        return 'Fish';
      case EngineKind.custom:
        return '自定义';
    }
  }

  Widget _buildEnginePane(EngineKind kind, List<MsVoice> msVoices) {
    if (kind == EngineKind.microsoft) {
      return Column(
        children: [
          TextField(
            controller: _filter,
            decoration: const InputDecoration(
              isDense: true,
              hintText: '搜索：音色名 / 标签 / 语言，例如 晓晓、news、zh-CN',
              prefixIcon: Icon(Icons.search, size: 18),
              border: OutlineInputBorder(),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: ListView.builder(
              itemCount: msVoices.length,
              itemBuilder: (context, i) {
                final v = msVoices[i];
                final active = _cfg.voice == v.shortName;
                return ListTile(
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  selected: active,
                  title: Row(
                    children: [
                      Text(v.shortName, style: const TextStyle(fontSize: 12.5)),
                      const SizedBox(width: 6),
                      Text(v.locale, style: const TextStyle(fontSize: 10, color: Colors.black45)),
                      if (active) ...[
                        const SizedBox(width: 6),
                        const Icon(Icons.check_circle, size: 13, color: Color(0xFF2E6B5E)),
                      ],
                    ],
                  ),
                  subtitle: Text(v.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10.5)),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: '试听',
                        iconSize: 18,
                        icon: const Icon(Icons.play_circle_outline),
                        onPressed: _previewing ? null : () => _preview(v.shortName, v.tag),
                      ),
                      IconButton(
                        tooltip: '收藏为我的发音人',
                        iconSize: 17,
                        icon: const Icon(Icons.star_border),
                        onPressed: () {
                          widget.controller.addVoice('${v.tag}（${v.locale}）', v.shortName, note: v.title, engineId: _engineId);
                          setState(() {});
                          _toast('已收藏「${v.tag}」');
                        },
                      ),
                      TextButton(onPressed: () => _use(v.shortName, v.tag), child: const Text('使用', style: TextStyle(fontSize: 11.5))),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      );
    }

    if (kind == EngineKind.fish) {
      final info = _fishInfo;
      final title = info == null ? '' : asString(info['title']);
      final tags = info == null ? '' : (info['tags'] is List ? (info['tags'] as List).join('、') : asString(info['tags']));
      return SingleChildScrollView(
        child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _fishId,
                  style: const TextStyle(fontSize: 12.5),
                  decoration: const InputDecoration(
                    isDense: true,
                    labelText: 'Fish 发音人 ID',
                    hintText: '填入 reference_id，例如 a688f2129bea41d1ae6042462892ecf8',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonalIcon(
                onPressed: _fishLoading ? null : _queryFish,
                icon: const Icon(Icons.travel_explore, size: 16),
                label: Text(_fishLoading ? '查询中…' : '查询名称与标签'),
              ),
              const SizedBox(width: 6),
              IconButton(
                tooltip: '使用该 ID',
                icon: const Icon(Icons.check_circle_outline, color: Color(0xFF2E6B5E)),
                onPressed: () => _use(_fishId.text, title.isEmpty ? null : title),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0xFFF4F6F5),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.black12),
            ),
            child: info == null
                ? const Text('填入发音人 ID 后点「查询名称与标签」，可回查该发音人的名称、标签与样音信息。',
                    style: TextStyle(fontSize: 11.5, color: Colors.black54))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title.isEmpty ? '（无名称）' : title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 3),
                      Text(tags.isEmpty ? '（无标签）' : tags, style: const TextStyle(fontSize: 11, color: Colors.black54)),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          IconButton(
                            tooltip: '试听该发音人',
                            iconSize: 18,
                            icon: const Icon(Icons.play_circle_outline),
                            onPressed: _previewing ? null : () => _preview(_fishId.text.trim(), title.isEmpty ? 'Fish 发音人' : title),
                          ),
                          const SizedBox(width: 4),
                          TextButton(
                            onPressed: () {
                              widget.controller.addVoice(
                                title.isEmpty ? _fishId.text.trim() : title,
                                _fishId.text.trim(),
                                note: tags,
                                engineId: _engineId,
                              );
                              setState(() {});
                              _toast('已加入我的发音人');
                            },
                            child: const Text('收藏', style: TextStyle(fontSize: 11.5)),
                          ),
                        ],
                      ),
                    ],
                  ),
          ),
          const SizedBox(height: 8),
          const Text('说明：Fish Audio 的「发音人」就是模型 ID（reference_id）。软件不会去拉取一堆用不了的公开模型；只有你填入 ID，才会回查它的名称和标签。',
              style: TextStyle(fontSize: 11, color: Colors.black54, height: 1.6)),
        ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _custom,
          style: const TextStyle(fontSize: 12.5),
          decoration: const InputDecoration(
            isDense: true,
            labelText: 'voice 参数',
            helperText: '该值会替换自定义请求模板中的 {{voice}}',
            border: OutlineInputBorder(),
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 10),
        FilledButton(onPressed: () => _use(_custom.text, null), child: const Text('使用该 voice')),
        const Spacer(),
      ],
    );
  }
}

// ══════════════════════════════ 书签列表 ══════════════════════════════

class BookmarksDialog extends StatefulWidget {
  final ReaderController controller;
  const BookmarksDialog({super.key, required this.controller});

  @override
  State<BookmarksDialog> createState() => _BookmarksDialogState();
}

class _BookmarksDialogState extends State<BookmarksDialog> {
  @override
  Widget build(BuildContext context) {
    final list = widget.controller.bookmarks;
    return AlertDialog(
      title: Text('书签（${list.length}）'),
      content: SizedBox(
        width: 520,
        height: 420,
        child: list.isEmpty
            ? const Center(child: Text('还没有书签，播放时点右下角书签图标添加'))
            : ListView.builder(
                itemCount: list.length,
                itemBuilder: (context, i) {
                  final m = list[i];
                  return ListTile(
                    dense: true,
                    title: Text(m.bookTitle, style: const TextStyle(fontSize: 13)),
                    subtitle: Text(
                      '${m.note.isEmpty ? "（无备注）" : m.note}\n${m.createdAt.replaceFirst("T", " ").split(".").first}',
                      style: const TextStyle(fontSize: 11),
                    ),
                    isThreeLine: true,
                    onTap: () {
                      widget.controller.openBookmark(m);
                      Navigator.pop(context);
                    },
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline, size: 18),
                      onPressed: () {
                        widget.controller.removeBookmark(m.id);
                        setState(() {});
                      },
                    ),
                  );
                },
              ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭'))],
    );
  }
}

// ══════════════════════════════ 设置 ══════════════════════════════

class SettingsDialog extends StatefulWidget {
  final ReaderController controller;
  const SettingsDialog({super.key, required this.controller});

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  ReaderController get c => widget.controller;
  String _engineId = '';

  @override
  void initState() {
    super.initState();
    _engineId = c.config.activeEngineId;
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      child: SizedBox(
        width: 820,
        height: 640,
        child: DefaultTabController(
          length: 4,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 12, 0),
                child: Row(
                  children: [
                    const Text('设置', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
                    const Spacer(),
                    IconButton(onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close, size: 20)),
                  ],
                ),
              ),
              TabBar(
                tabs: [
                  Tab(text: '引擎与网络'),
                  Tab(text: '阅读与配色'),
                  Tab(text: '导出与数据'),
                  Tab(text: '日志诊断'),
                ],
              ),
              Expanded(
                child: TabBarView(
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
      ),
    );
  }

  // ── 引擎 ──

  Widget _buildEngineTab() {
    final engines = c.config.engines;
    final cfg = engines.firstWhere((e) => e.id == _engineId, orElse: () => engines.first);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        children: [
          Row(
            children: [
              const Text('当前引擎：', style: TextStyle(fontSize: 12.5)),
              const SizedBox(width: 8),
              DropdownButton<String>(
                value: cfg.id,
                items: engines
                    .map((e) => DropdownMenuItem<String>(
                          value: e.id,
                          child: Text('${e.name}${e.enabled ? "" : "（未启用）"}', style: const TextStyle(fontSize: 12.5)),
                        ))
                    .toList(),
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => _engineId = v);
                  c.switchEngine(v);
                },
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: _addEngine,
                icon: const Icon(Icons.add, size: 16),
                label: const Text('新增'),
              ),
              TextButton.icon(
                onPressed: () {
                  c.removeEngine(cfg.id);
                  setState(() => _engineId = c.config.activeEngineId);
                },
                icon: const Icon(Icons.delete_outline, size: 16),
                label: const Text('删除'),
              ),
              FilledButton.tonalIcon(
                onPressed: _testConnectivity,
                icon: const Icon(Icons.network_check, size: 16),
                label: const Text('连通性测试'),
              ),
            ],
          ),
          const Divider(),
          Expanded(
            child: EngineEditor(
              key: ValueKey(cfg.id + cfg.kind.name),
              controller: c,
              config: cfg,
              onSaved: (next) {
                c.updateEngineConfig(next);
                setState(() => _engineId = next.id);
              },
            ),
          ),
        ],
      ),
    );
  }

  void _addEngine() {
    final id = 'custom_${DateTime.now().millisecondsSinceEpoch % 100000}';
    final cfg = EngineConfig(
      id: id,
      name: '自定义引擎 ${c.config.engines.length + 1}',
      kind: EngineKind.custom,
      enabled: true,
      custom: EngineTemplates.all.first.request.clone(),
      voice: 'default',
    );
    c.addEngine(cfg);
    setState(() => _engineId = id);
    c.switchEngine(id);
  }

  Future<void> _testConnectivity() async {
    final results = ValueNotifier<List<EngineTestResult>?>(null);
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('全引擎连通性测试'),
        content: SizedBox(
          width: 420,
          child: ValueListenableBuilder<List<EngineTestResult>?>(
            valueListenable: results,
            builder: (context, value, _) {
              if (value == null) return const Padding(padding: EdgeInsets.all(20), child: LinearProgressIndicator());
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final r in value)
                    ListTile(
                      dense: true,
                      leading: Icon(r.success ? Icons.check_circle : Icons.error,
                          color: r.success ? Colors.green : Colors.redAccent, size: 20),
                      title: Text(r.engineName, style: const TextStyle(fontSize: 13)),
                      subtitle: Text('${r.latencyMs}ms · ${r.message}', style: const TextStyle(fontSize: 11)),
                    ),
                ],
              );
            },
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭'))],
      ),
    );
    final res = await ConnectivityTester.testAll(c.config.engines);
    results.value = res;
  }

  // ── 阅读 ──

  Widget _buildReadingTab() {
    final cfg = c.config;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const _SectionTitle('排版'),
          _slider('字号 ${cfg.fontSize.toStringAsFixed(1)}', cfg.fontSize, 12, 32, (v) {
            c.setTypography(fontSize: v);
            setState(() {});
          }),
          _slider('行距 ${cfg.lineHeight.toStringAsFixed(2)}', cfg.lineHeight, 1.2, 2.6, (v) {
            c.setTypography(lineHeight: v);
            setState(() {});
          }),
          const Divider(height: 26),
          const _SectionTitle('朗读节奏'),
          _slider('语速 ${cfg.speed.toStringAsFixed(2)}x', cfg.speed, 0.5, 3.0, (v) {
            c.player.setSpeed(v);
            setState(() {});
          }),
          _slider('语句间隔 ${cfg.sentenceGapMs} ms', cfg.sentenceGapMs.toDouble(), 0, 2000, (v) {
            c.setSentenceGap(v.round());
            setState(() {});
          }),
          _slider('并发预读 ${cfg.prefetchDepth} 句', cfg.prefetchDepth.toDouble(), 3, 10, (v) {
            c.setPrefetchDepth(v.round());
            setState(() {});
          }),
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text('间隔越大停顿越明显；预读越多越不容易卡顿，但会占用更多合成配额。',
                style: TextStyle(fontSize: 11, color: Colors.black.withAlpha(120))),
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('跟读自动居中', style: TextStyle(fontSize: 13)),
            value: cfg.autoCenter,
            onChanged: (v) => setState(() => c.setTypography(autoCenter: v)),
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('文字亮度自适应反色', style: TextStyle(fontSize: 13)),
            subtitle: const Text('背景变暗时自动切成浅色文字', style: TextStyle(fontSize: 11)),
            value: cfg.autoInvertText,
            onChanged: (v) => setState(() => c.setTypography(autoInvert: v)),
          ),
          const Divider(height: 26),
          const _SectionTitle('配色'),
          _colorRow('背景色', cfg.bgColor, (v) {
            c.setColors(bg: v);
            setState(() {});
          }),
          _colorRow('正文颜色', cfg.fgColor, (v) {
            c.setColors(fg: v);
            setState(() {});
          }),
          _colorRow('高亮色', cfg.highlightColor, (v) {
            c.setColors(highlight: v);
            setState(() {});
          }),
          const Divider(height: 26),
          const _SectionTitle('断句规则'),
          Text('切换规则后按字符偏移重新锚定，不会串位置。当前 ${c.book?.sentences.length ?? 0} 句',
              style: const TextStyle(fontSize: 11.5, color: Colors.black54)),
          _slider('最短句长 ${cfg.rule.minLen}', cfg.rule.minLen.toDouble(), 2, 40, (v) {
            cfg.rule.minLen = v.round();
            setState(() {});
          }),
          _slider('最长句长 ${cfg.rule.maxLen}', cfg.rule.maxLen.toDouble(), 40, 400, (v) {
            cfg.rule.maxLen = v.round();
            setState(() {});
          }),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('自动合并过短句', style: TextStyle(fontSize: 13)),
            value: cfg.rule.mergeShort,
            onChanged: (v) => setState(() => cfg.rule.mergeShort = v),
          ),
          Row(
            children: [
              const SizedBox(width: 96, child: Text('终止符', style: TextStyle(fontSize: 12.5))),
              Expanded(
                child: TextFormField(
                  initialValue: cfg.rule.terminators,
                  style: const TextStyle(fontSize: 12.5),
                  decoration: const InputDecoration(isDense: true, border: OutlineInputBorder()),
                  onChanged: (v) => cfg.rule.terminators = v,
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.tonal(
                onPressed: () async {
                  await c.applyRule(cfg.rule);
                  setState(() {});
                },
                child: const Text('应用并重新断句'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _slider(String label, double value, double min, double max, ValueChanged<double> onChanged) {
    return Row(
      children: [
        SizedBox(width: 130, child: Text(label, style: const TextStyle(fontSize: 12.5))),
        Expanded(
          child: Slider(value: value.clamp(min, max).toDouble(), min: min, max: max, onChanged: onChanged),
        ),
      ],
    );
  }

  Widget _colorRow(String label, int value, ValueChanged<int> onChanged) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(width: 96, child: Text(label, style: const TextStyle(fontSize: 12.5))),
          Container(
            width: 40,
            height: 22,
            decoration: BoxDecoration(
              color: Color(value),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: Colors.black.withAlpha(40)),
            ),
          ),
          const SizedBox(width: 10),
          Text(hexOf(value), style: const TextStyle(fontSize: 12)),
          const Spacer(),
          TextButton(
            onPressed: () async {
              final picked = await pickColorDialog(context, value);
              if (picked != null) onChanged(picked);
            },
            child: const Text('调整'),
          ),
        ],
      ),
    );
  }

  // ── 数据 ──

  Widget _buildDataTab() {
    final cfg = c.config;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const _SectionTitle('导出'),
          _slider('并发线程 ${cfg.poolSize}', cfg.poolSize.toDouble(), 1, 16, (v) {
            c.setPoolSize(v.round());
            setState(() {});
          }),
          Text('批量合成会把整本书按句合成后顺序拼接为单个 MP3，并发越高越快、也越容易被限流。',
              style: const TextStyle(fontSize: 11.5, color: Colors.black54)),
          const Divider(height: 26),
          const _SectionTitle('备份与恢复'),
          Row(
            children: [
              FilledButton.tonalIcon(
                onPressed: _exportBackup,
                icon: const Icon(Icons.save_alt, size: 16),
                label: const Text('导出全量配置'),
              ),
              const SizedBox(width: 12),
              OutlinedButton.icon(
                onPressed: _importBackup,
                icon: const Icon(Icons.restore, size: 16),
                label: const Text('从 JSON 恢复'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text('包含引擎/网络策略/配色/音色/书架/书签；旧版代理字段会自动迁移。',
              style: const TextStyle(fontSize: 11.5, color: Colors.black54)),
          const Divider(height: 26),
          const _SectionTitle('缓存'),
          Row(
            children: [
              OutlinedButton.icon(
                onPressed: () async {
                  await c.clearBookCache();
                  setState(() {});
                  _toast('解析缓存已清空');
                },
                icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                label: const Text('清空书籍缓存'),
              ),
              const SizedBox(width: 12),
              Text('最多缓存 5 本（LRU）', style: const TextStyle(fontSize: 11.5, color: Colors.black54)),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _exportBackup() async {
    final path = await FilePicker.platform.saveFile(
      dialogTitle: '导出配置备份',
      fileName: 'tts_reader_backup.json',
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    if (path == null) return;
    try {
      await File(path).writeAsString(c.exportBackup(), flush: true);
      _toast('已导出：$path');
    } catch (e) {
      _toast('导出失败：$e');
    }
  }

  Future<void> _importBackup() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择配置备份',
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    if (result == null || result.files.isEmpty) return;
    final path = result.files.first.path;
    if (path == null) return;
    try {
      final text = await File(path).readAsString();
      await c.importBackup(text);
      setState(() => _engineId = c.config.activeEngineId);
      _toast('恢复成功');
    } catch (e) {
      _toast('恢复失败：$e');
    }
  }

  // ── 日志 ──

  Widget _buildLogTab() {
    return ValueListenableBuilder<int>(
      valueListenable: AppLogger.revision,
      builder: (context, _, __) {
        final lines = AppLogger.tail(400);
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
          child: Column(
            children: [
              Row(
                children: [
                  const Text('日志级别', style: TextStyle(fontSize: 12.5)),
                  const SizedBox(width: 8),
                  DropdownButton<LogLevel>(
                    value: AppLogger.level,
                    items: const [
                      DropdownMenuItem(value: LogLevel.error, child: Text('error（仅错误）', style: TextStyle(fontSize: 12))),
                      DropdownMenuItem(value: LogLevel.info, child: Text('info（错误+信息）', style: TextStyle(fontSize: 12))),
                      DropdownMenuItem(value: LogLevel.all, child: Text('all（全部）', style: TextStyle(fontSize: 12))),
                    ],
                    onChanged: (v) {
                      if (v == null) return;
                      AppLogger.setLevel(v);
                      c.config.logLevel = AppLogger.levelName(v);
                      ConfigStore.instance.scheduleSave();
                    },
                  ),
                  const Spacer(),
                  Text('${lines.length} 条', style: const TextStyle(fontSize: 11.5, color: Colors.black54)),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    onPressed: () {
                      AppLogger.refresh();
                      _toast('已刷新');
                    },
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('刷新'),
                  ),
                  const SizedBox(width: 6),
                  OutlinedButton.icon(
                    onPressed: () async {
                      final text = AppLogger.all.map((e) => e.text).join('\n');
                      await Clipboard.setData(ClipboardData(text: text));
                      _toast('已复制到剪贴板');
                    },
                    icon: const Icon(Icons.copy, size: 16),
                    label: const Text('复制'),
                  ),
                  const SizedBox(width: 6),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(foregroundColor: Colors.redAccent),
                    onPressed: () async {
                      await AppLogger.clearAll();
                      _toast('日志已清除');
                    },
                    icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                    label: const Text('清除'),
                  ),
                  const SizedBox(width: 6),
                  OutlinedButton.icon(
                    onPressed: () => Process.run('explorer', [AppPaths.logs.path]),
                    icon: const Icon(Icons.folder_open, size: 16),
                    label: const Text('目录'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: const Color(0xFF1E1E1E),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: lines.isEmpty
                      ? const Center(child: Text('暂无日志', style: TextStyle(fontSize: 12, color: Color(0xFF8B949E))))
                      : Scrollbar(
                          child: ListView.builder(
                            itemCount: lines.length,
                            itemBuilder: (context, i) {
                              final l = lines[lines.length - 1 - i];
                              final color = l.level == 'E'
                                  ? const Color(0xFFFF7B72)
                                  : (l.level == 'D' ? const Color(0xFF8B949E) : const Color(0xFFB7C9C3));
                              return Text(l.text, style: TextStyle(fontSize: 11, fontFamily: 'Consolas', color: color));
                            },
                          ),
                        ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }
}

// ────────────────────────────── 引擎编辑器 ──────────────────────────────

class EngineEditor extends StatefulWidget {
  final ReaderController controller;
  final EngineConfig config;
  final ValueChanged<EngineConfig> onSaved;

  const EngineEditor({super.key, required this.controller, required this.config, required this.onSaved});

  @override
  State<EngineEditor> createState() => _EngineEditorState();
}

class _EngineEditorState extends State<EngineEditor> {
  late EngineConfig _draft;
  late TextEditingController _name;
  late TextEditingController _host;
  late TextEditingController _port;
  late TextEditingController _fishKey;
  late TextEditingController _fishModel;
  late TextEditingController _url;
  late TextEditingController _body;
  late TextEditingController _field;
  late TextEditingController _timeout;
  final TextEditingController _curl = TextEditingController();
  late TextEditingController _voice;

  bool _jsonMode = false;
  int _headerEpoch = 0;
  final TextEditingController _jsonCtrl = TextEditingController();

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
    _body = TextEditingController(text: _draft.custom.body);
    _field = TextEditingController(text: _draft.custom.fieldPath);
    _timeout = TextEditingController(text: '${_draft.custom.timeoutSec}');
    _voice = TextEditingController(text: _draft.voice);
    _jsonCtrl.text = const JsonEncoder.withIndent('  ').convert(_draft.custom.toJson());
  }

  @override
  void dispose() {
    for (final c in [_name, _host, _port, _fishKey, _fishModel, _url, _body, _field, _timeout, _curl, _voice, _jsonCtrl]) {
      c.dispose();
    }
    super.dispose();
  }

  void _save() {
    _draft.name = _name.text.trim().isEmpty ? _draft.name : _name.text.trim();
    _draft.fishKey = _fishKey.text.trim();
    _draft.fishModel = _fishModel.text.trim().isEmpty ? defaultFishModel : _fishModel.text.trim();
    if (_draft.kind == EngineKind.fish && _draft.fishKey.isNotEmpty) _draft.enabled = true;
    if (_draft.kind == EngineKind.custom && _draft.custom.url.trim().isNotEmpty) _draft.enabled = true;
    _draft.voice = _voice.text.trim().isEmpty ? _draft.voice : _voice.text.trim();
    _draft.route.host = _host.text.trim().isEmpty ? '127.0.0.1' : _host.text.trim();
    _draft.route.port = int.tryParse(_port.text.trim()) ?? 7890;
    if (_draft.kind == EngineKind.custom) {
      if (_jsonMode) {
        try {
          _draft.custom = CustomRequest.fromJson(jsonDecode(_jsonCtrl.text));
        } catch (e) {
          _toast('JSON 解析失败：$e');
          return;
        }
      } else {
        _draft.custom.url = _url.text.trim();
        _draft.custom.body = _body.text;
        _draft.custom.fieldPath = _field.text.trim().isEmpty ? 'data' : _field.text.trim();
        _draft.custom.timeoutSec = int.tryParse(_timeout.text.trim()) ?? 60;
      }
    }
    widget.onSaved(_draft.clone());
    _toast('已保存并应用');
  }

  void _toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: _field2('引擎名称', _name)),
              const SizedBox(width: 12),
              SizedBox(
                width: 130,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('类型', style: TextStyle(fontSize: 12)),
                    const SizedBox(height: 6),
                    Container(
                      height: 34,
                      alignment: Alignment.centerLeft,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        border: Border.all(color: Colors.black26),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(_kindLabel(_draft.kind), style: const TextStyle(fontSize: 12.5)),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Column(
                children: [
                  const Text('启用', style: TextStyle(fontSize: 12)),
                  Switch(value: _draft.enabled, onChanged: (v) => setState(() => _draft.enabled = v)),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              const SizedBox(width: 72, child: Text('网络路由', style: TextStyle(fontSize: 12.5))),
              DropdownButton<RouteMode>(
                value: _draft.route.mode,
                items: const [
                  DropdownMenuItem(value: RouteMode.direct, child: Text('直连', style: TextStyle(fontSize: 12.5))),
                  DropdownMenuItem(value: RouteMode.system, child: Text('系统代理', style: TextStyle(fontSize: 12.5))),
                  DropdownMenuItem(value: RouteMode.custom, child: Text('自定义代理', style: TextStyle(fontSize: 12.5))),
                ],
                onChanged: (v) => setState(() => _draft.route.mode = v ?? RouteMode.system),
              ),
              if (_draft.route.mode == RouteMode.custom) ...[
                const SizedBox(width: 12),
                SizedBox(width: 160, child: _field2('代理主机', _host)),
                const SizedBox(width: 8),
                SizedBox(width: 90, child: _field2('端口', _port)),
              ],
              const Spacer(),
              if (_draft.route.mode == RouteMode.system)
                TextButton(
                  onPressed: () async {
                    final proxy = await ProxyResolver.detectSystemProxy(force: true);
                    _toast(proxy == null ? '未检测到系统代理，将走直连' : '系统代理：$proxy');
                  },
                  child: const Text('探测系统代理'),
                ),
            ],
          ),
          const Divider(height: 22),

          if (_draft.kind == EngineKind.microsoft) _msFields(),
          if (_draft.kind == EngineKind.fish) _fishFields(),
          if (_draft.kind == EngineKind.custom) _customFields(),

          const SizedBox(height: 12),
          Row(
            children: [
              FilledButton.icon(onPressed: _save, icon: const Icon(Icons.check, size: 16), label: const Text('保存并应用')),
              const SizedBox(width: 12),
              OutlinedButton(
                onPressed: () {
                  widget.controller.player.previewVoice(
                    '这是一段音色试听，当前引擎为${_draft.name}。',
                    voiceOverride: _draft.voice.isEmpty ? null : _draft.voice,
                  );
                },
                child: const Text('试听当前音色'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _kindLabel(EngineKind kind) {
    switch (kind) {
      case EngineKind.microsoft:
        return '微软官方（免 Key）';
      case EngineKind.fish:
        return 'Fish Audio';
      case EngineKind.custom:
        return '自定义 REST';
    }
  }

  Widget _msFields() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const SizedBox(width: 72, child: Text('音色', style: TextStyle(fontSize: 12.5))),
            SizedBox(width: 260, child: _field2('voice', _voice)),
            const SizedBox(width: 10),
            OutlinedButton(
              onPressed: () async {
                await showDialog<void>(
                  context: context,
                  builder: (_) => VoicePickerDialog(
                    controller: widget.controller,
                    engineConfig: _draft,
                    showEngineSwitch: false,
                    showSpeed: false,
                    onPicked: (v) {
                      _voice.text = v;
                      _draft.voice = v;
                    },
                  ),
                );
                setState(() {});
              },
              child: const Text('挑选发音人'),
            ),
            const Spacer(),
            const Text('码率', style: TextStyle(fontSize: 12.5)),
            const SizedBox(width: 8),
            DropdownButton<int>(
              value: _draft.bitrate >= 128 ? 128 : 64,
              items: const [
                DropdownMenuItem(value: 64, child: Text('64kbps', style: TextStyle(fontSize: 12))),
                DropdownMenuItem(value: 128, child: Text('128kbps', style: TextStyle(fontSize: 12))),
              ],
              onChanged: (v) => setState(() => _draft.bitrate = v ?? 64),
            ),
          ],
        ),
        const SizedBox(height: 6),
        const Text(
          '免 Key 方案：HMAC-SHA256 签名换取 Token，并发鉴权自动去重，401/403 自动刷新重试。',
          style: TextStyle(fontSize: 11.5, color: Colors.black54),
        ),
      ],
    );
  }

  Widget _fishFields() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: _field2('Fish API Key', _fishKey, obscure: true)),
            const SizedBox(width: 12),
            SizedBox(width: 220, child: _field2('模型 / reference_id', _fishModel)),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            const Text('格式', style: TextStyle(fontSize: 12.5)),
            const SizedBox(width: 8),
            DropdownButton<String>(
              value: _draft.fishFormat,
              items: const [
                DropdownMenuItem(value: 'mp3', child: Text('mp3', style: TextStyle(fontSize: 12))),
                DropdownMenuItem(value: 'wav', child: Text('wav', style: TextStyle(fontSize: 12))),
              ],
              onChanged: (v) => setState(() => _draft.fishFormat = v ?? 'mp3'),
            ),
            const SizedBox(width: 20),
            const Text('延迟档位', style: TextStyle(fontSize: 12.5)),
            const SizedBox(width: 8),
            DropdownButton<String>(
              value: _draft.fishLatency,
              items: const [
                DropdownMenuItem(value: 'normal', child: Text('normal', style: TextStyle(fontSize: 12))),
                DropdownMenuItem(value: 'balanced', child: Text('balanced', style: TextStyle(fontSize: 12))),
              ],
              onChanged: (v) => setState(() => _draft.fishLatency = v ?? 'normal'),
            ),
            const Spacer(),
            OutlinedButton.icon(
              onPressed: () async {
                final engine = FishEngine(_draft);
                try {
                  final models = await engine.fetchModels();
                  if (!mounted) return;
                  await showDialog<void>(
                    context: context,
                    builder: (_) => AlertDialog(
                      title: Text('模型（${models.length}）'),
                      content: SizedBox(
                        width: 460,
                        height: 380,
                        child: ListView(
                          children: [
                            for (final m in models)
                              ListTile(
                                dense: true,
                                title: Text(asString(m['title']), style: const TextStyle(fontSize: 13)),
                                subtitle: Text('${asString(m['id'])}\n${asString(m['tags'])}',
                                    style: const TextStyle(fontSize: 10.5)),
                                onTap: () {
                                  _fishModel.text = asString(m['id']);
                                  setState(() {});
                                  Navigator.pop(context);
                                },
                              ),
                          ],
                        ),
                      ),
                    ),
                  );
                } catch (e) {
                  _toast('拉取失败：$e');
                }
              },
              icon: const Icon(Icons.cloud_download_outlined, size: 16),
              label: const Text('拉取模型与标签'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _customFields() {
    if (_jsonMode) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text('JSON 模式', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
              const Spacer(),
              TextButton(
                onPressed: () => setState(() {
                  _jsonMode = false;
                  _jsonCtrl.text = const JsonEncoder.withIndent('  ').convert(_draft.custom.toJson());
                }),
                child: const Text('切回表单'),
              ),
            ],
          ),
          TextField(
            controller: _jsonCtrl,
            maxLines: 14,
            style: const TextStyle(fontFamily: 'Consolas', fontSize: 12),
            decoration: const InputDecoration(border: OutlineInputBorder()),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text('模板', style: TextStyle(fontSize: 12.5)),
            const SizedBox(width: 8),
            DropdownButton<int>(
              hint: const Text('选择内置模板', style: TextStyle(fontSize: 12)),
              items: [
                for (var i = 0; i < EngineTemplates.all.length; i++)
                  DropdownMenuItem(
                    value: i,
                    child: Text('${EngineTemplates.all[i].name} — ${EngineTemplates.all[i].description}',
                        style: const TextStyle(fontSize: 11.5)),
                  ),
              ],
              onChanged: (i) {
                if (i == null) return;
                setState(() {
                  _headerEpoch++;
                  _draft.custom = EngineTemplates.all[i].request.clone();
                  _url.text = _draft.custom.url;
                  _body.text = _draft.custom.body;
                  _field.text = _draft.custom.fieldPath;
                  _timeout.text = '${_draft.custom.timeoutSec}';
                });
              },
            ),
            const Spacer(),
            TextButton(
              onPressed: () => setState(() {
                _jsonMode = true;
                _jsonCtrl.text = const JsonEncoder.withIndent('  ').convert(_draft.custom.toJson());
              }),
              child: const Text('JSON 模式'),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _curl,
                style: const TextStyle(fontFamily: 'Consolas', fontSize: 11.5),
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: '粘贴 cURL 命令（支持 -X / -H / -d / --data-raw）',
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton(
              onPressed: () {
                final parsed = CurlParser.parse(_curl.text);
                if (parsed == null) {
                  _toast('未识别出 URL，检查命令是否完整');
                  return;
                }
                setState(() {
                  _headerEpoch++;
                  _draft.custom = parsed;
                  _url.text = parsed.url;
                  _body.text = parsed.body;
                  _field.text = parsed.fieldPath;
                  _timeout.text = '${parsed.timeoutSec}';
                });
                _toast('已导入 cURL（请求头 ${parsed.headers.length} 个）');
              },
              child: const Text('导入'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            SizedBox(
              width: 100,
              child: DropdownButton<String>(
                value: _draft.custom.method,
                items: const [
                  DropdownMenuItem(value: 'POST', child: Text('POST', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'GET', child: Text('GET', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'PUT', child: Text('PUT', style: TextStyle(fontSize: 12))),
                ],
                onChanged: (v) => setState(() => _draft.custom.method = v ?? 'POST'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(child: _field2('请求 URL', _url)),
            const SizedBox(width: 8),
            SizedBox(width: 80, child: _field2('超时(s)', _timeout)),
          ],
        ),
        const SizedBox(height: 8),
        KeyedSubtree(key: ValueKey('headers$_headerEpoch'), child: _headersEditor()),
        const SizedBox(height: 8),
        TextField(
          controller: _body,
          maxLines: 5,
          style: const TextStyle(fontFamily: 'Consolas', fontSize: 11.5),
          decoration: const InputDecoration(
            labelText: '请求体',
            helperText: '变量：{{text}} {{text_json}} {{text_url}} {{voice}} {{speed}} {{rate_percent}} {{rate_value}} {{api_key}} {{format}} {{bitrate}}',
            helperMaxLines: 2,
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const Text('响应解析', style: TextStyle(fontSize: 12.5)),
            const SizedBox(width: 8),
            DropdownButton<ResponseMode>(
              value: _draft.custom.responseMode,
              items: const [
                DropdownMenuItem(value: ResponseMode.bytes, child: Text('裸流（audio/mpeg）', style: TextStyle(fontSize: 12))),
                DropdownMenuItem(value: ResponseMode.base64Json, child: Text('JSON + Base64', style: TextStyle(fontSize: 12))),
                DropdownMenuItem(value: ResponseMode.urlJson, child: Text('JSON + 音频 URL', style: TextStyle(fontSize: 12))),
              ],
              onChanged: (v) => setState(() => _draft.custom.responseMode = v ?? ResponseMode.bytes),
            ),
            const SizedBox(width: 16),
            if (_draft.custom.responseMode != ResponseMode.bytes) ...[
              const Text('字段路径', style: TextStyle(fontSize: 12.5)),
              const SizedBox(width: 8),
              SizedBox(width: 180, child: _field2('如 data.audio', _field)),
            ],
            const Spacer(),
            SizedBox(
              width: 130,
              child: DropdownButton<String>(
                value: _draft.custom.bodyMode.name,
                items: const [
                  DropdownMenuItem(value: 'json', child: Text('JSON 请求体', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'text', child: Text('纯文本请求体', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'none', child: Text('无请求体', style: TextStyle(fontSize: 12))),
                ],
                onChanged: (v) => setState(() => _draft.custom.bodyMode =
                    v == 'text' ? BodyMode.text : (v == 'none' ? BodyMode.none : BodyMode.json)),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _headersEditor() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text('请求头', style: TextStyle(fontSize: 12.5)),
            const SizedBox(width: 8),
            TextButton.icon(
              onPressed: () => setState(() => _draft.custom.headers.add(HeaderPair(name: '', value: ''))),
              icon: const Icon(Icons.add, size: 15),
              label: const Text('添加一行'),
            ),
            const Text('（支持 {{api_key}} 等变量）', style: TextStyle(fontSize: 11, color: Colors.black45)),
          ],
        ),
        for (var i = 0; i < _draft.custom.headers.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              children: [
                Expanded(
                  flex: 3,
                  child: TextFormField(
                    initialValue: _draft.custom.headers[i].name,
                    style: const TextStyle(fontSize: 12),
                    decoration: const InputDecoration(isDense: true, hintText: 'Header', border: OutlineInputBorder()),
                    onChanged: (v) => _draft.custom.headers[i].name = v,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 6,
                  child: TextFormField(
                    initialValue: _draft.custom.headers[i].value,
                    style: const TextStyle(fontSize: 12),
                    decoration: const InputDecoration(isDense: true, hintText: 'Value', border: OutlineInputBorder()),
                    onChanged: (v) => _draft.custom.headers[i].value = v,
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.remove_circle_outline, size: 18),
                  onPressed: () => setState(() => _draft.custom.headers.removeAt(i)),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _field2(String label, TextEditingController controller, {bool obscure = false}) {
    return TextField(
      controller: controller,
      obscureText: obscure,
      style: const TextStyle(fontSize: 12.5),
      decoration: InputDecoration(
        isDense: true,
        labelText: label,
        border: const OutlineInputBorder(),
      ),
    );
  }
}

// ────────────────────────────── 配色选择器 ──────────────────────────────

Future<int?> pickColorDialog(BuildContext context, int initial) async {
  return showDialog<int>(
    context: context,
    builder: (context) => _ColorPickerDialog(initial: initial),
  );
}

class _ColorPickerDialog extends StatefulWidget {
  final int initial;
  const _ColorPickerDialog({required this.initial});

  @override
  State<_ColorPickerDialog> createState() => _ColorPickerDialogState();
}

class _ColorPickerDialogState extends State<_ColorPickerDialog> {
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
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              height: 64,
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
                for (final p in _presets)
                  InkWell(
                    onTap: () {
                      final c = Color(p);
                      _r = c.red.toDouble();
                      _g = c.green.toDouble();
                      _b = c.blue.toDouble();
                      _syncHex();
                    },
                    child: Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: Color(p),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: Colors.black26),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            _channel('R', _r, Colors.red, (v) {
              _r = v;
              _syncHex();
            }),
            _channel('G', _g, Colors.green, (v) {
              _g = v;
              _syncHex();
            }),
            _channel('B', _b, Colors.blue, (v) {
              _b = v;
              _syncHex();
            }),
            const SizedBox(height: 6),
            TextField(
              controller: _hex,
              decoration: const InputDecoration(labelText: 'Hex（#RRGGBB）', isDense: true, border: OutlineInputBorder()),
              onSubmitted: (v) {
                final parsed = parseHexInt(v, _value);
                final c = Color(parsed);
                setState(() {
                  _r = c.red.toDouble();
                  _g = c.green.toDouble();
                  _b = c.blue.toDouble();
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

  Widget _channel(String label, double value, Color color, ValueChanged<double> onChanged) {
    return Row(
      children: [
        SizedBox(width: 18, child: Text(label, style: const TextStyle(fontSize: 12.5))),
        Expanded(
          child: Slider(
            value: value.clamp(0, 255).toDouble(),
            min: 0,
            max: 255,
            activeColor: color,
            onChanged: onChanged,
          ),
        ),
        SizedBox(width: 36, child: Text('${value.round()}', textAlign: TextAlign.right, style: const TextStyle(fontSize: 11.5))),
      ],
    );
  }
}

// ────────────────────────────── 小部件 ──────────────────────────────

class _SectionTitle extends StatelessWidget {
  final String text;
  const _SectionTitle(this.text);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(text, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
    );
  }
}
