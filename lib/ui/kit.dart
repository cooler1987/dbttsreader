part of '../ui.dart';

// ────────────────────────────── 共享小件 ──────────────────────────────
class _OutlineNode {
  final int index;
  final int level;
  final List<_OutlineNode> children = <_OutlineNode>[];
  _OutlineNode(this.index, this.level);
}

class _OutlineRow {
  final int index;
  final int depth;
  final bool hasKids;
  final bool collapsed;
  const _OutlineRow(this.index, this.depth, this.hasKids, this.collapsed);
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

/// 松手才提交的滑杆：拖动过程只改本地显示，避免每 tick 触发重启/重合成
class _CommitSlider extends StatefulWidget {
  final String label;
  final double value;
  final double min;
  final double max;
  final String suffix;
  final int decimals;
  final ValueChanged<double> onCommit;
  const _CommitSlider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onCommit,
    this.suffix = '',
    this.decimals = 0,
  });
  @override
  State<_CommitSlider> createState() => _CommitSliderState();
}

class _CommitSliderState extends State<_CommitSlider> {
  double? _drag;
  @override
  Widget build(BuildContext context) {
    final value = (_drag ?? widget.value).clamp(widget.min, widget.max).toDouble();
    return Row(
      children: [
        SizedBox(width: 84, child: Text(widget.label, style: const TextStyle(fontSize: 12))),
        Expanded(
          child: Slider(
            value: value,
            min: widget.min,
            max: widget.max,
            onChanged: (v) => setState(() => _drag = v),
            onChangeEnd: (v) {
              setState(() => _drag = null);
              widget.onCommit(v);
            },
          ),
        ),
        SizedBox(
          width: 62,
          child: Text(
            '${value.toStringAsFixed(widget.decimals)}${widget.suffix}',
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 11.5),
          ),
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

// ────────────────────────────── iOS 风格组件 ──────────────────────────────
/// 统一的底部/居中面板：圆角 22、分组灰底、无阴影硬边、标题居中偏左
Future<T?> showIosSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) {
  return showDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierColor: Colors.black.withAlpha(64),
    builder: builder,
  );
}

class IosSheet extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? child;
  final List<Widget>? actions;
  final double width;
  final double? height;
  final EdgeInsets padding;

  /// false 时右上角关闭按钮禁用：导出进行中不允许把任务丢到后台偷跑额度
  final bool canClose;
  const IosSheet({
    super.key,
    required this.title,
    this.subtitle,
    this.child,
    this.actions,
    this.width = 640,
    this.height,
    this.padding = const EdgeInsets.fromLTRB(16, 12, 16, 12),
    this.canClose = true,
  });
  @override
  Widget build(BuildContext context) {
    final p = IosPalette.of(context);
    final screen = MediaQuery.sizeOf(context);
    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: math.min(width, screen.width - 48),
          maxHeight: height ?? screen.height - 72,
        ),
        child: Container(
          decoration: BoxDecoration(
            color: p.grouped,
            borderRadius: BorderRadius.circular(22),
            boxShadow: [BoxShadow(color: p.shadow, blurRadius: 44, offset: const Offset(0, 18))],
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 10, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title, style: iosTitle(p)),
                          if (subtitle != null && subtitle!.trim().isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(subtitle!, style: iosFootnote(p)),
                          ],
                        ],
                      ),
                    ),
                    CupertinoButton(
                      padding: EdgeInsets.zero,
                      minSize: 28,
                      onPressed: canClose ? () => Navigator.pop(context) : null,
                      child: Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(color: p.fill, shape: BoxShape.circle),
                        child: Icon(
                          Icons.close_rounded,
                          size: 16,
                          color: canClose ? p.secondary : p.tertiary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Container(height: 0.5, color: p.separator),
              if (child != null) Flexible(child: child!),
              if (actions != null && actions!.isNotEmpty) ...[
                Container(height: 0.5, color: p.separator),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                  child: Row(mainAxisAlignment: MainAxisAlignment.end, children: actions!),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 分组列表：标题 + 圆角卡片 + 行间发丝线
class IosSection extends StatelessWidget {
  final String? title;
  final String? footer;
  final List<Widget> children;
  const IosSection({super.key, this.title, this.footer, required this.children});
  @override
  Widget build(BuildContext context) {
    final p = IosPalette.of(context);
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) {
        rows.add(Padding(
          padding: const EdgeInsets.only(left: 16),
          child: Container(height: 0.5, color: p.separator),
        ));
      }
      rows.add(children[i]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (title != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 12, 6, 6),
            child: Text(title!.toUpperCase(), style: iosFootnote(p).copyWith(letterSpacing: 0.4)),
          ),
        Container(
          decoration: BoxDecoration(color: p.card, borderRadius: BorderRadius.circular(14)),
          clipBehavior: Clip.antiAlias,
          child: Column(children: rows),
        ),
        if (footer != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 4),
            child: Text(footer!, style: iosFootnote(p)),
          ),
      ],
    );
  }
}

class IosRow extends StatelessWidget {
  final String title;
  final String? subtitle;
  final IconData? icon;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool selected;
  final bool dense;
  const IosRow({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.trailing,
    this.onTap,
    this.selected = false,
    this.dense = false,
  });
  @override
  Widget build(BuildContext context) {
    final p = IosPalette.of(context);
    return InkWell(
      onTap: onTap,
      hoverColor: p.fill,
      child: Container(
        color: selected ? p.accent.withAlpha(16) : Colors.transparent,
        padding: EdgeInsets.symmetric(horizontal: 14, vertical: dense ? 9 : 12),
        child: Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 17, color: selected ? p.accent : p.secondary),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: iosBody(p).copyWith(
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                      color: selected ? p.accent : p.label,
                    ),
                  ),
                  if (subtitle != null && subtitle!.trim().isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(subtitle!, maxLines: 2, overflow: TextOverflow.ellipsis, style: iosFootnote(p)),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[const SizedBox(width: 8), trailing!],
            if (trailing == null && onTap != null)
              Icon(Icons.chevron_right_rounded, size: 18, color: p.tertiary),
          ],
        ),
      ),
    );
  }
}

class IosSwitchRow extends StatelessWidget {
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  const IosSwitchRow({
    super.key,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
  });
  @override
  Widget build(BuildContext context) {
    return IosRow(
      title: title,
      subtitle: subtitle,
      trailing: CupertinoSwitch(
        value: value,
        activeColor: IosPalette.of(context).accent,
        onChanged: onChanged,
      ),
      onTap: () => onChanged(!value),
    );
  }
}

/// 分段控件（代替 ChoiceChip）
class IosSegmented<T> extends StatelessWidget {
  final Map<T, String> items;
  final T value;
  final ValueChanged<T> onChanged;
  const IosSegmented({super.key, required this.items, required this.value, required this.onChanged});
  @override
  Widget build(BuildContext context) {
    final p = IosPalette.of(context);
    return CupertinoSlidingSegmentedControl<T>(
      groupValue: value,
      backgroundColor: p.fill,
      thumbColor: p.card,
      padding: const EdgeInsets.all(2),
      children: <T, Widget>{
        for (final e in items.entries)
          e.key: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Text(e.value, style: TextStyle(fontSize: 12, color: p.label, fontWeight: FontWeight.w500)),
          ),
      },
      onValueChanged: (v) {
        if (v != null) onChanged(v);
      },
    );
  }
}

/// 胶囊小按钮（顶栏/播放条用）
class IosPill extends StatelessWidget {
  final String label;
  final IconData? icon;
  final VoidCallback? onTap;
  final Color? color;
  const IosPill({super.key, required this.label, this.icon, this.onTap, this.color});
  @override
  Widget build(BuildContext context) {
    final p = IosPalette.of(context);
    final fg = color ?? p.secondary;
    return CupertinoButton(
      padding: EdgeInsets.zero,
      minSize: 0,
      onPressed: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(color: p.fill, borderRadius: BorderRadius.circular(10)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 13, color: fg),
              const SizedBox(width: 3),
            ],
            Text(label, style: TextStyle(fontSize: 11, color: fg)),
          ],
        ),
      ),
    );
  }
}

/// iOS 顶部胶囊提示（替代 SnackBar）
class IosToast {
  static void show(BuildContext context, String message, {bool error = false}) {
    if (!context.mounted) return;
    final p = IosPalette.of(context);
    // 某些 dialog / sheet 上下文里取不到 Overlay：降级成 SnackBar，不再直接抛异常
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
      );
      return;
    }
    late OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => Positioned(
        top: MediaQuery.of(context).padding.top + 18,
        left: 0,
        right: 0,
        child: IgnorePointer(
          child: Center(
            child: Material(
              color: Colors.transparent,
              child: Container(
                constraints: const BoxConstraints(maxWidth: 520),
                margin: const EdgeInsets.symmetric(horizontal: 24),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(
                  color: error ? p.danger.withAlpha(235) : p.card.withAlpha(246),
                  borderRadius: BorderRadius.circular(16),
                  boxShadow: [BoxShadow(color: p.shadow, blurRadius: 26, offset: const Offset(0, 8))],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(error ? Icons.error_outline_rounded : Icons.check_circle_outline_rounded,
                        size: 16, color: error ? Colors.white : p.accent),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        message,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, height: 1.4, color: error ? Colors.white : p.label),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    overlay.insert(entry);
    Timer(const Duration(seconds: 2), () {
      if (entry.mounted) entry.remove();
    });
  }
}

// ────────────────────────────── 书签编辑 ──────────────────────────────
/// 新建与编辑共用一套：自动信息只读，标题/备注/标签/颜色可改
class BookmarkEditSheet extends StatefulWidget {
  final ReaderController controller;
  final Bookmark? bookmark;
  const BookmarkEditSheet({super.key, required this.controller, this.bookmark});
  @override
  State<BookmarkEditSheet> createState() => _BookmarkEditSheetState();
}

class _BookmarkEditSheetState extends State<BookmarkEditSheet> {
  late final TextEditingController _title;
  late final TextEditingController _note;
  late final TextEditingController _tag;
  late bool _pinned;
  late int _color;
  ReaderController get c => widget.controller;
  Bookmark? get bm => widget.bookmark;
  bool get isNew => bm == null;
  @override
  void initState() {
    super.initState();
    _title = TextEditingController(text: bm?.title ?? '');
    _note = TextEditingController(text: bm?.note ?? '');
    _tag = TextEditingController(text: bm?.tag ?? '');
    _pinned = bm?.pinned ?? false;
    _color = bm?.color ?? 0;
  }

  @override
  void dispose() {
    _title.dispose();
    _note.dispose();
    _tag.dispose();
    super.dispose();
  }

  String get _chapter {
    if (bm != null) return bm!.chapterTitle;
    final parsed = c.book;
    if (parsed == null) return '';
    final idx = parsed.chapterIndexAt(c.player.charOffset);
    return idx < 0 ? '' : parsed.chapters[idx].title;
  }

  double get _percent {
    if (bm != null) return bm!.percent;
    final parsed = c.book;
    if (parsed == null || parsed.totalChars == 0) return 0;
    return (c.player.charOffset / parsed.totalChars).clamp(0.0, 1.0).toDouble();
  }

  String get _snippet {
    if (bm != null) return bm!.snippet;
    final parsed = c.book;
    if (parsed == null || parsed.sentences.isEmpty) return '';
    final idx = parsed.sentenceIndexAt(c.player.charOffset);
    final text = parsed.sentences[idx.clamp(0, parsed.sentences.length - 1).toInt()].text;
    return text.length > 160 ? '${text.substring(0, 160)}…' : text;
  }

  void _save() {
    if (isNew) {
      final title = _title.text.trim();
      final note = _note.text.trim();
      final tag = _tag.text.trim();
      final (created, ok) = c.addBookmark(title: title, note: note, tag: tag, color: _color);
      if (!ok) {
        // 同一句已有书签：只合并用户这次真正填写过的字段。
        // 什么都没填就什么都不改，绝不把已有标题/备注/颜色清空。
        final hasInput =
            title.isNotEmpty || note.isNotEmpty || tag.isNotEmpty || _color != 0 || _pinned;
        if (hasInput) {
          c.updateBookmark(
            created.id,
            title: title.isEmpty ? null : title,
            note: note.isEmpty ? null : note,
            tag: tag.isEmpty ? null : tag,
            color: _color == 0 ? null : _color,
            pinned: _pinned ? true : null,
          );
          IosToast.show(context, '这一句已有书签，已把你填写的内容合并进去');
        } else {
          IosToast.show(context, '这一句已经有书签了，原内容保持不变');
        }
      } else {
        IosToast.show(context, '已添加书签');
      }
    } else {
      c.updateBookmark(
        bm!.id,
        title: _title.text,
        note: _note.text,
        tag: _tag.text,
        color: _color,
        pinned: _pinned,
      );
      IosToast.show(context, '书签已更新');
    }
    Navigator.pop(context);
  }

  Future<void> _remove() async {
    final target = bm;
    if (target == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => CupertinoAlertDialog(
        title: const Text('删除书签'),
        content: Text('「${target.displayTitle}」将被删除，此操作不可撤销。'),
        actions: [
          CupertinoDialogAction(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    c.removeBookmark(target.id);
    if (context.mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final p = IosPalette.of(context);
    return IosSheet(
      title: isNew ? '添加书签' : '编辑书签',
      subtitle: '章节 / 进度 / 原句会自动记录，备注与标题随时可改',
      width: 560,
      actions: [
        if (!isNew)
          TextButton(onPressed: _remove, child: Text('删除', style: TextStyle(color: p.danger))),
        const Spacer(),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        const SizedBox(width: 6),
        FilledButton(onPressed: _save, child: const Text('保存')),
      ],
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            IosSection(
              title: '自动记录',
              children: [
                IosRow(title: '章节', subtitle: _chapter.isEmpty ? '未识别章节' : _chapter, dense: true),
                IosRow(title: '进度', subtitle: '${(_percent * 100).toStringAsFixed(1)}%', dense: true),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('原句', style: iosFootnote(p)),
                      const SizedBox(height: 4),
                      SelectableText(
                        _snippet.isEmpty ? '（没有可记录的原文）' : _snippet,
                        style: iosBody(p).copyWith(height: 1.55, color: p.secondary),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            IosSection(
              title: '我的标注',
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
                  child: TextField(
                    controller: _title,
                    decoration: const InputDecoration(
                      labelText: '标题（留空自动用章节名）',
                      helperText: '例如「这段论证很关键」',
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
                  child: TextField(
                    controller: _note,
                    maxLines: 4,
                    minLines: 2,
                    decoration: const InputDecoration(labelText: '备注'),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 4, 14, 10),
                  child: TextField(
                    controller: _tag,
                    decoration: const InputDecoration(labelText: '标签（可选）', helperText: '如：伏笔 / 待复习'),
                  ),
                ),
                IosSwitchRow(
                  title: '置顶',
                  subtitle: '置顶的书签排在列表最前面',
                  value: _pinned,
                  onChanged: (v) => setState(() => _pinned = v),
                ),
              ],
            ),
            IosSection(
              title: '颜色',
              children: [
                Wrap(
                  spacing: 10,
                  children: [
                    for (final color in const <int>[
                      0xFF007AFF,
                      0xFFFF3B30,
                      0xFFFF9500,
                      0xFF34C759,
                      0xFFAF52DE,
                      0xFF8E8E93,
                    ])
                      GestureDetector(
                        onTap: () => setState(() => _color = color),
                        child: Container(
                          width: 26,
                          height: 26,
                          margin: const EdgeInsets.symmetric(vertical: 10),
                          decoration: BoxDecoration(
                            color: Color(color),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: _color == color ? p.label : Colors.transparent,
                              width: 2,
                            ),
                          ),
                          child: _color == color
                              ? const Icon(Icons.check_rounded, size: 15, color: Colors.white)
                              : null,
                        ),
                      ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
  }
}
