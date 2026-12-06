part of '../ui.dart';

// ────────────────────────────── 发音人中心 ──────────────────────────────
// 三件事：① 不同引擎都能新增/编辑/删除发音人 ② 通用发音人跨引擎可用
// ③ 单击=选用，试听/编辑各走独立按钮（旧版单击就合成，误触就计费）
class VoicePickerDialog extends StatefulWidget {
  final ReaderController controller;
  const VoicePickerDialog({super.key, required this.controller});
  @override
  State<VoicePickerDialog> createState() => _VoicePickerDialogState();
}

class _VoicePickerDialogState extends State<VoicePickerDialog> {
  late String _engineId;
  final TextEditingController _search = TextEditingController();
  List<Map<String, dynamic>> _fishModels = const <Map<String, dynamic>>[];
  bool _loadingModels = false;
  String _previewing = '';
  ReaderController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    _engineId = c.config.activeEngineId;
    if (_engineId.isEmpty && c.config.engines.isNotEmpty) {
      _engineId = c.config.engines.first.id;
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  EngineConfig? get _cfg => _firstOrNullOf(c.config.engines, (e) => e.id == _engineId);

  Future<void> _preview(String voiceId) async {
    final cfg = _cfg;
    if (cfg == null || voiceId.trim().isEmpty) return;
    setState(() => _previewing = voiceId);
    final message = await c.player.previewVoice(
      engine: EngineFactory.create(cfg),
      voice: voiceId,
      speed: c.player.speed,
    );
    if (!mounted) return;
    setState(() => _previewing = '');
    IosToast.show(context, message);
  }

  void _useEntry(VoiceEntry entry) {
    c.selectVoice(entry);
    Navigator.pop(context);
  }

  void _useRaw(String voiceId) {
    final cfg = _cfg;
    if (cfg == null || voiceId.trim().isEmpty) return;
    c.selectVoiceId(cfg.id, voiceId.trim());
    Navigator.pop(context);
  }

  Future<void> _openEditor({VoiceEntry? entry}) async {
    final cfg = _cfg;
    if (cfg == null) return;
    await showIosSheet<void>(
      context,
      builder: (_) => VoiceEditSheet(
        controller: c,
        engineId: cfg.id,
        entry: entry,
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> _queryFish() async {
    final cfg = _cfg;
    if (cfg == null) return;
    setState(() => _loadingModels = true);
    try {
      final models = await FishEngine(cfg).fetchModels();
      if (!mounted) return;
      setState(() {
        _fishModels = models;
        _loadingModels = false;
      });
      if (models.isEmpty) IosToast.show(context, '没拉到模型，检查 API Key 或账号里是否有模型');
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingModels = false);
      IosToast.show(context, '拉取失败：$e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = IosPalette.of(context);
    final cfg = _cfg;
    final query = _search.text.trim().toLowerCase();
    final engines = c.config.engines;
    if (cfg == null || engines.isEmpty) {
      return IosSheet(
        title: '发音人',
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text('还没有配置引擎，先去设置里添加一个', style: iosBody(p)),
        ),
      );
    }
    final universal = c.config.voices.where((v) => v.universal).toList();
    final scoped = c.config.voices.where((v) => v.scope == cfg.id).toList();
    bool hit(VoiceEntry v) =>
        query.isEmpty ||
        v.displayName.toLowerCase().contains(query) ||
        v.voiceId.toLowerCase().contains(query) ||
        v.note.toLowerCase().contains(query);

    return IosSheet(
      title: '发音人',
      subtitle: '${cfg.name} · 通用 ${universal.length} 个 / 专属 ${scoped.length} 个',
      width: 720,
      height: math.min(640.0, MediaQuery.sizeOf(context).height - 80),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
            child: Row(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final e in engines)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: IosPill(
                              label: e.name,
                              icon: e.id == _engineId ? Icons.check_rounded : null,
                              color: e.id == _engineId ? p.accent : p.secondary,
                              onTap: () => setState(() {
                                _engineId = e.id;
                                _fishModels = const <Map<String, dynamic>>[];
                              }),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: '搜索名称 / 音色 ID / 备注',
                prefixIcon: Icon(Icons.search_rounded, size: 17, color: p.secondary),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close_rounded, size: 15),
                        onPressed: () => setState(() => _search.clear()),
                      ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              children: [
                if (universal.where(hit).isNotEmpty)
                  IosSection(
                    title: '通用发音人（所有引擎可用）',
                    children: [for (final v in universal.where(hit)) _entryRow(p, v)],
                  ),
                if (scoped.where(hit).isNotEmpty)
                  IosSection(
                    title: '${cfg.name} 专属',
                    children: [for (final v in scoped.where(hit)) _entryRow(p, v)],
                  ),
                IosSection(
                  title: '内置 / 引擎音色',
                  footer: cfg.kind == EngineKind.microsoft
                      ? '微软内置音色可以「另存为发音人」，加上自己的备注名与标签'
                      : '内置音色可以「另存为发音人」，之后就能改名、写备注、收藏',
                  children: [
                    ..._builtinRows(p, cfg, query),
                    if (cfg.kind == EngineKind.fish && _fishModels.isEmpty)
                      IosRow(
                        title: _loadingModels ? '正在拉取 Fish 模型…' : '拉取我的 Fish 模型',
                        subtitle: '需要引擎里填了有效 API Key',
                        icon: Icons.cloud_download_outlined,
                        onTap: _loadingModels ? null : _queryFish,
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    FilledButton.icon(
                      onPressed: () => _openEditor(),
                      icon: const Icon(Icons.add_rounded, size: 16),
                      label: const Text('新建发音人'),
                    ),
                    const SizedBox(width: 8),
                    if (cfg.kind == EngineKind.fish)
                      OutlinedButton.icon(
                        onPressed: _loadingModels ? null : _queryFish,
                        icon: const Icon(Icons.refresh_rounded, size: 15),
                        label: Text(_loadingModels ? '拉取中…' : '刷新模型'),
                      ),
                    const Spacer(),
                    Text('单击条目即选用', style: iosFootnote(p)),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _entryRow(IosPalette p, VoiceEntry v) {
    final active = v.voiceId == c.player.voice;
    return IosRow(
      title: v.displayName,
      subtitle: [
        v.voiceId,
        if (v.note.trim().isNotEmpty) v.note.trim(),
        if (v.tags.isNotEmpty) v.tags.join(' / '),
      ].join(' · '),
      icon: v.favorite ? Icons.star_rounded : Icons.record_voice_over_outlined,
      selected: active,
      onTap: () => _useEntry(v),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          CupertinoButton(
            padding: EdgeInsets.zero,
            minSize: 24,
            onPressed: () => _preview(v.voiceId),
            child: Icon(
              _previewing == v.voiceId ? Icons.hourglass_top_rounded : Icons.play_circle_outline_rounded,
              size: 18,
              color: p.secondary,
            ),
          ),
          const SizedBox(width: 2),
          CupertinoButton(
            padding: EdgeInsets.zero,
            minSize: 24,
            onPressed: () => _openEditor(entry: v),
            child: Icon(Icons.tune_rounded, size: 17, color: p.secondary),
          ),
          const SizedBox(width: 4),
          IosPill(
            label: active ? '使用中' : '选用',
            color: active ? p.accent : p.secondary,
            onTap: () => _useEntry(v),
          ),
        ],
      ),
    );
  }

  List<Widget> _builtinRows(IosPalette p, EngineConfig cfg, String query) {
    if (cfg.kind == EngineKind.microsoft) {
      final list = defaultMsVoices46
          .where((v) =>
              query.isEmpty ||
              v.shortName.toLowerCase().contains(query) ||
              v.title.toLowerCase().contains(query) ||
              v.tag.toLowerCase().contains(query))
          .toList();
      return [
        for (final v in list)
          IosRow(
            title: v.shortName,
            subtitle: '${v.title} · ${v.tag}',
            icon: Icons.translate_rounded,
            selected: v.shortName == c.player.voice,
            dense: true,
            onTap: () => _useRaw(v.shortName),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                CupertinoButton(
                  padding: EdgeInsets.zero,
                  minSize: 24,
                  onPressed: () => _preview(v.shortName),
                  child: Icon(
                    _previewing == v.shortName ? Icons.hourglass_top_rounded : Icons.play_circle_outline_rounded,
                    size: 18,
                    color: p.secondary,
                  ),
                ),
                const SizedBox(width: 2),
                IosPill(
                  label: '另存为',
                  onTap: () => _saveAlias(v.shortName, v.title),
                ),
              ],
            ),
          ),
      ];
    }
    if (cfg.kind == EngineKind.fish && _fishModels.isNotEmpty) {
      return [
        for (final m in _fishModels)
          IosRow(
            title: asString(m['title'], asString(m['id'])),
            subtitle: '${asString(m['id'])} · ${asString(m['tags'])}',
            icon: Icons.graphic_eq_rounded,
            dense: true,
            onTap: () => _useRaw(asString(m['id'])),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                CupertinoButton(
                  padding: EdgeInsets.zero,
                  minSize: 24,
                  onPressed: () => _preview(asString(m['id'])),
                  child: Icon(
                    _previewing == asString(m['id']) ? Icons.hourglass_top_rounded : Icons.play_circle_outline_rounded,
                    size: 18,
                    color: p.secondary,
                  ),
                ),
                const SizedBox(width: 2),
                IosPill(label: '另存为', onTap: () => _saveAlias(asString(m['id']), asString(m['title']))),
              ],
            ),
          ),
      ];
    }
    return const <Widget>[];
  }

  Future<void> _saveAlias(String rawId, String title) async {
    final cfg = _cfg;
    if (cfg == null) return;
    final ctrl = TextEditingController(text: title);
    final noteCtrl = TextEditingController();
    var universal = false;
    final ok = await showIosSheet<bool>(
      context,
      builder: (ctx) => IosSheet(
        title: '另存为发音人',
        subtitle: '内置音色加一个自己的名字，之后可随时改名/备注',
        width: 460,
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
        ],
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Column(
            children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                decoration: const InputDecoration(labelText: '备注名'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: noteCtrl,
                maxLines: 2,
                decoration: const InputDecoration(labelText: '备注（可选）'),
              ),
              const SizedBox(height: 10),
              StatefulBuilder(
                builder: (_, setInner) => IosSwitchRow(
                  title: '设为通用发音人',
                  subtitle: '开启后所有引擎都能看到它',
                  value: universal,
                  onChanged: (v) => setInner(() => universal = v),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (ok == true) {
      final err = c.addVoice(
        scope: universal ? '*' : cfg.id,
        name: ctrl.text.trim().isEmpty ? title : ctrl.text.trim(),
        voiceId: rawId,
        note: noteCtrl.text,
        kind: VoiceKind.builtin,
      );
      if (err != null) {
        if (mounted) IosToast.show(context, err, error: true);
      } else if (mounted) {
        IosToast.show(context, '已保存发音人，可在列表里编辑');
        setState(() {});
      }
    }
    ctrl.dispose();
    noteCtrl.dispose();
  }
}

/// 新增 / 编辑发音人（同一个表单，避免"新增"和"编辑"两套实现各写一半）
class VoiceEditSheet extends StatefulWidget {
  final ReaderController controller;
  final String engineId;
  final VoiceEntry? entry;
  const VoiceEditSheet({super.key, required this.controller, required this.engineId, this.entry});
  @override
  State<VoiceEditSheet> createState() => _VoiceEditSheetState();
}

class _VoiceEditSheetState extends State<VoiceEditSheet> {
  late final TextEditingController _name;
  late final TextEditingController _voiceId;
  late final TextEditingController _note;
  late final TextEditingController _tags;
  late bool _universal;
  late bool _favorite;
  bool _previewing = false;

  ReaderController get c => widget.controller;
  VoiceEntry? get entry => widget.entry;

  @override
  void initState() {
    super.initState();
    final e = entry;
    _name = TextEditingController(text: e?.name ?? '');
    _voiceId = TextEditingController(text: e?.voiceId ?? '');
    _note = TextEditingController(text: e?.note ?? '');
    _tags = TextEditingController(text: e?.tags.join(', ') ?? '');
    _universal = e?.universal ?? false;
    _favorite = e?.favorite ?? false;
  }

  @override
  void dispose() {
    _name.dispose();
    _voiceId.dispose();
    _note.dispose();
    _tags.dispose();
    super.dispose();
  }

  EngineConfig? get _cfg => _firstOrNullOf(c.config.engines, (e) => e.id == widget.engineId) ??
      (c.config.engines.isEmpty ? null : c.config.engines.first);

  List<String> get _tagList =>
      _tags.text.split(RegExp(r'[,，、\s]+')).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();

  void _save(BuildContext context) {
    final name = _name.text.trim();
    final voiceId = _voiceId.text.trim();
    if (voiceId.isEmpty) {
      IosToast.show(context, '音色值不能为空', error: true);
      return;
    }
    final scope = _universal ? '*' : widget.engineId;
    final err = entry == null
        ? c.addVoice(
            scope: scope,
            name: name.isEmpty ? voiceId : name,
            voiceId: voiceId,
            note: _note.text,
            tags: _tagList,
            kind: VoiceKind.custom,
          )
        : c.updateVoice(
            entry!.id,
            name: name.isEmpty ? voiceId : name,
            voiceId: voiceId,
            scope: scope,
            note: _note.text,
            tags: _tagList,
            favorite: _favorite,
          );
    if (err != null) {
      IosToast.show(context, err, error: true);
      return;
    }
    Navigator.pop(context);
  }

  Future<void> _remove(BuildContext context) async {
    final e = entry;
    if (e == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => CupertinoAlertDialog(
        title: const Text('删除发音人'),
        content: Text('「${e.displayName}」将被删除；如果它正被某个引擎使用，会自动回退到默认音色。'),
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
    c.removeVoice(e.id);
    if (context.mounted) Navigator.pop(context);
  }

  Future<void> _preview(BuildContext context) async {
    final cfg = _cfg;
    final id = _voiceId.text.trim();
    if (cfg == null || id.isEmpty) return;
    setState(() => _previewing = true);
    final msg = await c.player.previewVoice(
      engine: EngineFactory.create(cfg),
      voice: id,
      speed: c.player.speed,
    );
    if (!mounted) return;
    setState(() => _previewing = false);
    IosToast.show(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    final p = IosPalette.of(context);
    final cfgName = _cfg?.name ?? '当前引擎';
    return IosSheet(
      title: entry == null ? '新建发音人' : '编辑发音人',
      subtitle: '备注名只影响显示，音色值才是引擎真正用的 ID',
      width: 520,
      actions: [
        if (entry != null)
          TextButton(
            onPressed: () => _remove(context),
            child: Text('删除', style: TextStyle(color: p.danger)),
          ),
        const Spacer(),
        TextButton(
          onPressed: _previewing ? null : () => _preview(context),
          child: Text(_previewing ? '试听中…' : '试听'),
        ),
        const SizedBox(width: 6),
        FilledButton(onPressed: () => _save(context), child: const Text('保存')),
      ],
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            IosSection(
              title: '基本信息',
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
                  child: TextField(
                    controller: _name,
                    decoration: const InputDecoration(labelText: '备注名（留空自动用音色值）'),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 4, 14, 10),
                  child: TextField(
                    controller: _voiceId,
                    decoration: const InputDecoration(
                      labelText: '音色值 / 模型 ID',
                      helperText: 'Fish 是模型 ID，微软是 zh-CN-XiaoxiaoNeural 这类短名',
                    ),
                  ),
                ),
                IosSwitchRow(
                  title: '通用发音人',
                  subtitle: '开启后所有引擎都能看到；关闭则只属于「$cfgName」',
                  value: _universal,
                  onChanged: (v) => setState(() => _universal = v),
                ),
                IosSwitchRow(
                  title: '收藏置顶',
                  value: _favorite,
                  onChanged: (v) => setState(() => _favorite = v),
                ),
              ],
            ),
            IosSection(
              title: '备注',
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
                  child: TextField(
                    controller: _tags,
                    decoration: const InputDecoration(labelText: '标签（逗号分隔）', helperText: '如：普通话, 女声, 旁白'),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 4, 14, 10),
                  child: TextField(
                    controller: _note,
                    maxLines: 3,
                    decoration: const InputDecoration(labelText: '备注'),
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 8, 6, 4),
              child: Text('保存后会立刻写入配置；删除正在使用的发音人会自动回退默认音色。',
                  style: iosFootnote(p)),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}
