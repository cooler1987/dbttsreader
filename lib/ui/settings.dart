part of '../ui.dart';

// ────────────────────────────── 设置 ──────────────────────────────
class SettingsDialog extends StatefulWidget {
  final ReaderController controller;
  const SettingsDialog({super.key, required this.controller});
  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  int _tab = 0;
  late String _engineId;
  ReaderController get c => widget.controller;
  late final TextEditingController _termCtrl;
  late final TextEditingController _closeCtrl;
  late int _minLen;
  late int _maxLen;
  final ScrollController _logScroll = ScrollController();
  final TextEditingController _logCtrl = TextEditingController();
  bool _logFollow = true;
  String _logKeyword = '';

  @override
  void initState() {
    super.initState();
    _engineId = c.config.activeEngineId;
    _termCtrl = TextEditingController(text: c.config.rule.terminators);
    _closeCtrl = TextEditingController(text: c.config.rule.closers);
    _minLen = c.config.rule.minLen;
    _maxLen = c.config.rule.maxLen;
    _applyLogConfig();
  }

  @override
  void dispose() {
    _termCtrl.dispose();
    _closeCtrl.dispose();
    _logCtrl.dispose();
    _logScroll.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    IosToast.show(context, message);
  }

  @override
  Widget build(BuildContext context) {
    final p = IosPalette.of(context);
    final screen = MediaQuery.sizeOf(context);
    return IosSheet(
      title: '设置',
      subtitle: '引擎 · 朗读 · 数据 · 日志',
      width: 840,
      height: math.min(660.0, screen.height - 80),
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
            child: Row(
              children: [
                IosSegmented<int>(
                  items: const <int, String>{0: '引擎', 1: '朗读', 2: '数据', 3: '日志'},
                  value: _tab,
                  onChanged: (v) => setState(() => _tab = v),
                ),
                const Spacer(),
                Text('数据目录 tts_data/config', style: iosFootnote(p)),
              ],
            ),
          ),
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
                              c.removeEngine(selected.id);
                              setState(() {
                                _engineId = c.config.activeEngineId;
                              });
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
              // key 只用 id：切换类型时编辑器状态（草稿）保留，不再被重建清空
              : EngineEditor(
                  key: ValueKey(selected.id),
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
    final bitrate = normalizeBitrate(c.config.activeEngine?.bitrate ?? 64);
    return ListView(
      padding: const EdgeInsets.fromLTRB(4, 8, 12, 24),
      children: [
        const _SectionTitle('朗读'),
        // 松手才提交：拖动过程中不再每 tick 重启播放 + 清缓存 + 重新合成
        _CommitSlider(
          label: '语速',
          value: c.config.speed,
          min: 0.5,
          max: 3.0,
          decimals: 2,
          suffix: 'x',
          onCommit: (v) {
            c.setSpeed(v);
            setState(() {});
          },
        ),
        _CommitSlider(
          label: '每句停顿',
          value: c.config.sentenceGapMs.toDouble(),
          min: 0,
          max: 2000,
          suffix: 'ms',
          onCommit: (v) {
            c.setSentenceGap(v.round());
            setState(() {});
          },
        ),
        _CommitSlider(
          label: '预读句数',
          value: c.config.prefetchDepth.toDouble(),
          min: 3,
          max: 10,
          suffix: '句',
          onCommit: (v) {
            c.setPrefetchDepth(v.round());
            setState(() {});
          },
        ),
        _CommitSlider(
          label: '导出并发',
          value: c.config.poolSize.toDouble(),
          min: 1,
          max: 16,
          suffix: '线程',
          onCommit: (v) {
            c.setPoolSize(v.round());
            setState(() {});
          },
        ),
        Padding(
          padding: const EdgeInsets.only(left: 2, top: 2, bottom: 6),
          child: Text('预读只在播放时启动；导出并发是导出对话框的默认值，两者共用同一个请求闸门。',
              style: TextStyle(fontSize: 10.5, color: Colors.black45)),
        ),
        const SizedBox(height: 6),
        const _SectionTitle('音质（MP3 码率）'),
        Row(
          children: [
            for (final b in audioBitrateChoices)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  label: Text('$b kbps${b == 64 ? '（默认）' : ''}', style: const TextStyle(fontSize: 11.5)),
                  selected: bitrate == b,
                  onSelected: (_) {
                    c.setAudioBitrate(b);
                    setState(() {});
                    _toast('音质已切换为 $b kbps');
                  },
                ),
              ),
            const Expanded(
              child: Text('对当前引擎生效；导出时可单独指定',
                  style: TextStyle(fontSize: 10.5, color: Colors.black45)),
            ),
          ],
        ),
        const SizedBox(height: 8),
        const _SectionTitle('排版'),
        _slider('字号', c.config.fontSize, 12, 30, (v) => c.setTypography(fontSize: v), suffix: 'px'),
        _slider('行距', c.config.lineHeight, 1.2, 2.6, (v) => c.setTypography(lineHeight: v), suffix: '', decimals: 2),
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
                subtitle: const Text('关闭后使用下方自选文字色', style: TextStyle(fontSize: 10)),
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
                  helperText: '英文句号已内置小数/缩写/URL 保护',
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
        _slider('最短句长', _minLen.toDouble(), 2, 40, (v) => _minLen = v.round(), suffix: '字'),
        _slider('最长句长', _maxLen.toDouble(), 30, 400, (v) => _maxLen = v.round(), suffix: '字'),
        Row(
          children: [
            TextButton(
              onPressed: () {
                setState(() {
                  _termCtrl.text = SentenceRule.defaultTerminators;
                  _closeCtrl.text = SentenceRule.defaultClosers;
                  _minLen = 6;
                  _maxLen = 140;
                });
              },
              child: const Text('恢复默认', style: TextStyle(fontSize: 12)),
            ),
            const Spacer(),
            FilledButton(
              onPressed: () {
                // 用本地草稿构造新规则，不再原地改活配置
                final rule = SentenceRule(
                  terminators: _termCtrl.text.isEmpty ? SentenceRule.defaultTerminators : _termCtrl.text,
                  closers: _closeCtrl.text,
                  minLen: _minLen,
                  maxLen: _maxLen,
                  mergeShort: c.config.rule.mergeShort,
                );
                c.applyRule(rule);
                _toast('已按新规则重新断句');
                setState(() {});
              },
              child: const Text('应用并重新断句'),
            ),
          ],
        ),
        const Divider(height: 24),
        const _SectionTitle('快捷键'),
        const Text(
          '空格 播放/暂停 · ← / → 上一句/下一句 · Ctrl+F 聚焦搜索 · Ctrl+O 打开文件 · Ctrl+B 添加书签\n'
          '（输入框内打字时快捷键自动让位）',
          style: TextStyle(fontSize: 11, color: Colors.black54, height: 1.6),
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
    int decimals = 0,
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
            '${value.toStringAsFixed(decimals)}$suffix',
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
              Expanded(child: Text('$label ${hexOf(value)}', style: const TextStyle(fontSize: 11.5))),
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
        _kv('运行模式', AppPaths.portable ? '绿色版（数据在 exe 同级 tts_data）' : '用户目录（exe 目录不可写）'),
        _kv('书籍存放', '直接读取原始路径，不复制图书本体；书架只记录路径与进度'),
        _kv('解析缓存', '${formatFileSize(BookCache.totalBytes())} · 最多 ${BookCache.maxBooks} 本 / '
            '${formatFileSize(BookCache.maxTotalBytes)}'),
        _kv('日志保留', '按天分文件，单文件 4MB 轮转，自动清理 14 天前的日志'),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.orange.withAlpha(24),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: Colors.orange.withAlpha(70)),
          ),
          child: const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.warning_amber_outlined, size: 16, color: Colors.orange),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  '配置备份里包含 Fish / 自定义引擎的 API Key（明文）。分享给别人前请先删掉密钥字段。',
                  style: TextStyle(fontSize: 11, height: 1.5),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            OutlinedButton.icon(
              onPressed: () async {
                final path = await c.exportBackup();
                _toast('备份已保存：$path');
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
                  _engineId = c.config.activeEngineId;
                  _termCtrl.text = c.config.rule.terminators;
                  _closeCtrl.text = c.config.rule.closers;
                  _minLen = c.config.rule.minLen;
                  _maxLen = c.config.rule.maxLen;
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
                _toast('解析缓存已清理（不影响原书文件）');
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
  /// 开关 / 级别 / 保留错误 都落盘，下次启动直接生效
  void _applyLogConfig() {
    AppLogger.configure(
      on: c.config.logEnabled,
      level: logLevelFromName(c.config.logLevel),
      keepErrors: c.config.logKeepErrors,
    );
    ConfigStore.instance.scheduleSave();
  }

  /// 只读多行 TextField：跨行拖选、Ctrl+A / Ctrl+C、右键复制全都自带，
  /// 不再是一行一个 SelectableText（旧版根本没法整段复制）
  void _syncLogText() {
    final text = AppLogger.textOf(limit: 1500, keyword: _logKeyword);
    final sel = _logCtrl.selection;
    final selecting = sel.isValid && !sel.isCollapsed;
    if (selecting || _logCtrl.text == text) return;
    _logCtrl.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    if (_logFollow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_logScroll.hasClients) return;
        _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
      });
    }
  }

  Widget _buildLogTab() {
    final p = IosPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: Wrap(
            spacing: 14,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IosSegmented<String>(
                items: <String, String>{
                  for (final lv in LogLevel.values) lv.name: logLevelLabel(lv),
                },
                value: c.config.logLevel,
                onChanged: (v) {
                  AppLogger.setLevel(logLevelFromName(v));
                  c.config.logLevel = v;
                  _applyLogConfig();
                  setState(() {});
                },
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('日志开关', style: iosBody(p)),
                  const SizedBox(width: 6),
                  CupertinoSwitch(
                    value: c.config.logEnabled,
                    activeColor: p.accent,
                    onChanged: (v) {
                      c.config.logEnabled = v;
                      _applyLogConfig();
                      setState(() {});
                    },
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('关闭时仍保留错误', style: iosBody(p)),
                  const SizedBox(width: 6),
                  CupertinoSwitch(
                    value: c.config.logKeepErrors,
                    activeColor: p.accent,
                    onChanged: (v) {
                      c.config.logKeepErrors = v;
                      _applyLogConfig();
                      setState(() {});
                    },
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('自动滚到底', style: iosBody(p)),
                  const SizedBox(width: 6),
                  CupertinoSwitch(
                    value: _logFollow,
                    activeColor: p.accent,
                    onChanged: (v) => setState(() => _logFollow = v),
                  ),
                ],
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Row(
            children: [
              SizedBox(
                width: 210,
                child: TextField(
                  onChanged: (v) => setState(() => _logKeyword = v),
                  decoration: InputDecoration(
                    hintText: '只看含关键字的行',
                    prefixIcon: Icon(Icons.search_rounded, size: 16, color: p.secondary),
                  ),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              const Spacer(),
              _logAction(
                icon: Icons.copy_all_outlined,
                label: '复制',
                onTap: () async {
                  final text = _logCtrl.text.trim();
                  if (text.isEmpty) {
                    _toast('没有可复制的日志');
                    return;
                  }
                  await Clipboard.setData(ClipboardData(text: text));
                  _toast('已复制 ${text.length} 字（只含当前级别与筛选结果）');
                },
              ),
              _logAction(
                icon: Icons.save_alt_rounded,
                label: '导出',
                onTap: () async {
                  final path = await FilePicker.platform.saveFile(
                    dialogTitle: '导出日志',
                    fileName: 'ttsreader_log_${DateTime.now().toIso8601String().split('T').first}.txt',
                    type: FileType.custom,
                    allowedExtensions: const ['txt', 'log'],
                  );
                  if (path == null) return;
                  final content = await AppLogger.dumpFile();
                  await File(path).writeAsString(content, flush: true);
                  _toast('已导出到 $path');
                },
              ),
              _logAction(
                icon: Icons.delete_sweep_outlined,
                label: '清空',
                onTap: () async {
                  await AppLogger.clearAll();
                  if (!mounted) return;
                  setState(() {});
                  _toast('日志已清空（内存与当天文件）');
                },
              ),
              _logAction(
                icon: Icons.folder_open_outlined,
                label: '目录',
                onTap: () async {
                  if (Platform.isWindows) {
                    await Process.run('explorer', [AppPaths.logs.path]);
                  } else {
                    await Process.run('xdg-open', [AppPaths.logs.path]);
                  }
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: Container(
            margin: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            decoration: BoxDecoration(color: p.card, borderRadius: BorderRadius.circular(14)),
            clipBehavior: Clip.antiAlias,
            child: ValueListenableBuilder<int>(
              valueListenable: AppLogger.revision,
              builder: (_, __, ___) {
                _syncLogText();
                return TextField(
                  controller: _logCtrl,
                  scrollController: _logScroll,
                  readOnly: true,
                  maxLines: null,
                  expands: true,
                  textAlignVertical: TextAlignVertical.top,
                  style: TextStyle(
                    fontFamily: 'Consolas',
                    fontFamilyFallback: const <String>['Menlo', 'Courier New', 'monospace'],
                    fontSize: 11,
                    height: 1.45,
                    color: p.label,
                  ),
                  decoration: const InputDecoration(
                    border: InputBorder.none,
                    filled: false,
                    contentPadding: EdgeInsets.all(12),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _logAction({required IconData icon, required String label, required VoidCallback onTap}) {
    return Padding(
      padding: const EdgeInsets.only(left: 6),
      child: TextButton.icon(
        onPressed: onTap,
        icon: Icon(icon, size: 15),
        label: Text(label, style: const TextStyle(fontSize: 11.5)),
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          minimumSize: const Size(0, 30),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
    );
  }
}
