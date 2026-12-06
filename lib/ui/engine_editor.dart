part of '../ui.dart';

// ────────────────────────────── 引擎编辑器（草稿制） ──────────────────────────────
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
  /// 编辑的是克隆出来的草稿，不点「保存并应用」就直接关掉，不会污染活配置。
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
  late TextEditingController _curl;
  int _headerEpoch = 0;
  bool _testing = false;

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
    _curl = TextEditingController();
  }

  /// 多行 cURL 一键导入（支持 \ / ^ / 反引号续行、curl.exe、PowerShell 的 & curl）
  void _importCurl() {
    final parsed = CurlParser.parse(_curl.text);
    if (parsed == null) {
      _toast('没识别出 URL（支持 curl / curl.exe / & curl 开头，可多行）');
      return;
    }
    setState(() {
      _draft.custom = parsed;
      _headerEpoch++;
      _url.text = parsed.url;
      _body.text = parsed.body;
      _fieldPath.text = parsed.fieldPath;
      _timeout.text = '${parsed.timeoutSec}';
    });
    _toast('已导入 cURL（${parsed.headers.length} 个请求头）');
  }

  @override
  void dispose() {
    for (final ctrl in [
      _name, _host, _port, _fishKey, _fishModel, _url, _timeout, _body, _fieldPath, _curl
    ]) {
      ctrl.dispose();
    }
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    IosToast.show(context, message);
  }

  /// 文本框的值只有在保存/测试时才同步进草稿，测试用的就是你眼前看到的配置
  void _syncDraft() {
    _draft
      ..name = _name.text.trim().isEmpty ? _draft.name : _name.text.trim()
      ..bitrate = normalizeBitrate(_draft.bitrate)
      ..route = NetworkRoute(
        mode: _draft.route.mode,
        host: _host.text.trim().isEmpty ? '127.0.0.1' : _host.text.trim(),
        port: int.tryParse(_port.text.trim()) ?? 7890,
      )
      ..fishKey = _fishKey.text.trim()
      ..fishModel = _fishModel.text.trim().isEmpty ? defaultFishModel : _fishModel.text.trim();
    _draft.custom
      ..url = _url.text.trim()
      ..timeoutSec = (int.tryParse(_timeout.text.trim()) ?? 60).clamp(5, 300).toInt()
      ..body = _body.text
      ..fieldPath = _fieldPath.text.trim();
  }

  void _save() {
    _syncDraft();
    final engines = widget.controller.config.engines;
    final index = engines.indexWhere((e) => e.id == _draft.id);
    if (index >= 0) {
      engines[index] = _draft;
    } else {
      engines.add(_draft);
    }
    // 连接池改为「退休制」：旧连接不再接新请求，但进行中的朗读/导出会自然跑完
    HttpClientFactory.invalidate();
    ConfigStore.instance.saveNow();
    widget.onSaved(_draft);
    _toast('已保存；新请求走新连接，进行中的朗读/导出不会被打断');
    setState(() {});
  }

  Future<void> _test() async {
    _syncDraft();
    setState(() => _testing = true);
    final result = await EngineFactory.create(_draft).test();
    if (!mounted) return;
    setState(() => _testing = false);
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
                  CupertinoSwitch(
                    value: draft.enabled,
                    activeColor: IosPalette.of(context).accent,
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
                onPressed: _testing ? null : _test,
                icon: Icon(_testing ? Icons.hourglass_top : Icons.wifi_tethering, size: 16),
                label: Text(_testing ? '测试中…' : '连通性测试'),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _draft.kind == EngineKind.microsoft
                      ? '未点保存直接关闭 = 放弃修改'
                      : '连通性测试会真实合成一句，可能消耗额度；未点保存直接关闭 = 放弃修改',
                  style: const TextStyle(fontSize: 10.5, color: Colors.black45),
                ),
              ),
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
        const Expanded(
          child: Text(
            '系统代理每 25 秒探测一次，变更自动换连接；本机 / 内网地址始终绕过代理',
            style: TextStyle(fontSize: 10.5, color: Colors.black45),
          ),
        ),
      ],
    );
  }

  Widget _bitrateField(EngineConfig draft) {
    return SizedBox(
      width: 130,
      child: DropdownButtonFormField<int>(
        value: normalizeBitrate(draft.bitrate),
        decoration: const InputDecoration(labelText: '音质', isDense: true, border: OutlineInputBorder()),
        items: [
          for (final b in audioBitrateChoices)
            DropdownMenuItem(value: b, child: Text('$b kbps', style: const TextStyle(fontSize: 12))),
        ],
        onChanged: (v) => setState(() => draft.bitrate = normalizeBitrate(v ?? 64)),
      ),
    );
  }

  Widget _msFields(EngineConfig draft) {
    const voices = defaultMsVoices46;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle('发音人（46 个内置）'),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<String>(
                value: voices.any((v) => v.shortName == draft.voice) ? draft.voice : null,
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
            _bitrateField(draft),
          ],
        ),
        const SizedBox(height: 8),
        const Text(
          '免 Key：自动换取 Token（HMAC-SHA256 签名），Token 与所选路由绑定；'
          '欠费/语法类错误不重试，网络与限流才退避重试。',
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
            const SizedBox(width: 8),
            _bitrateField(draft),
          ],
        ),
        if (draft.fishFormat == 'wav')
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text('wav 无法拼成单个 MP3，导出时会自动中止；只在需要单句无损时选它。',
                style: TextStyle(fontSize: 10.5, color: Colors.orange)),
          ),
        const SizedBox(height: 12),
        _voiceManager(draft, rawLabel: '模型 ID（reference_id）'),
        const SizedBox(height: 6),
        const Text('连通性测试会用你当前选中的 reference_id 实测，而不是官方示例音色。',
            style: TextStyle(fontSize: 10.5, color: Colors.black45)),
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
            const SizedBox(width: 8),
            _bitrateField(draft),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _body,
          maxLines: 5,
          style: const TextStyle(fontFamily: 'Consolas', fontSize: 11.5),
          decoration: const InputDecoration(
            labelText: '请求体',
            helperText: '变量：{{text}} {{text_json}} {{text_url}} {{voice}} {{speed}} {{rate_percent}} '
                '{{rate_value}} {{api_key}} {{format}} {{bitrate}}',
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
            const Text('请求头/URL 用原文变量，JSON 体自动转义',
                style: TextStyle(fontSize: 10.5, color: Colors.black45)),
          ],
        ),
        KeyedSubtree(key: ValueKey('headers$_headerEpoch'), child: _headersEditor(draft)),
        const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: TextField(
                controller: _curl,
                minLines: 1,
                maxLines: 4,
                style: const TextStyle(fontFamily: 'Consolas', fontSize: 11),
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: '粘贴 cURL（支持多行 \\ / ^ / 反引号续行、curl.exe、PowerShell），点右侧导入',
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton(onPressed: _importCurl, child: const Text('导入')),
          ],
        ),
        const Divider(height: 24),
        _voiceManager(draft, rawLabel: '音色值（{{voice}}）'),
      ],
    );
  }

  /// 统一的发音人管理区：新增 / 编辑 / 选用 / 删除都在这里，
  /// 且作用域跟着「引擎是否已保存」走，避免把发音人挂到不存在的 engineId 上
  Widget _voiceManager(EngineConfig draft, {required String rawLabel}) {
    final cfg = widget.controller.config;
    final exists = cfg.engines.any((e) => e.id == draft.id);
    final scope = exists ? draft.id : '*';
    final items = VoiceStore.list(cfg, draft.id);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const _SectionTitle('发音人管理'),
            const SizedBox(width: 8),
            Text(
              exists ? '本引擎专属 + 通用' : '新引擎尚未保存，新增的会先设为「通用」',
              style: const TextStyle(fontSize: 10.5, color: Colors.black45),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: () => _editVoice(draft, exists: exists, scope: scope),
              icon: const Icon(Icons.add, size: 15),
              label: const Text('新建'),
            ),
          ],
        ),
        if (items.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('还没有发音人，点「新建」添加一个', style: TextStyle(fontSize: 11.5, color: Colors.black45)),
          ),
        for (final v in items)
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            selected: draft.voice == v.voiceId,
            leading: Icon(
              v.universal ? Icons.public_rounded : Icons.record_voice_over_outlined,
              size: 16,
            ),
            title: Text(v.displayName, style: const TextStyle(fontSize: 12)),
            subtitle: Text(
              [
                v.voiceId,
                if (v.universal) '通用',
                if (v.note.trim().isNotEmpty) v.note.trim(),
              ].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 9.5),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton(
                  onPressed: () {
                    draft.voice = v.voiceId;
                    setState(() {});
                  },
                  child: Text(draft.voice == v.voiceId ? '使用中' : '选用'),
                ),
                IconButton(
                  icon: const Icon(Icons.tune_rounded, size: 15),
                  tooltip: '编辑',
                  onPressed: () => _editVoice(draft, exists: exists, scope: scope, entry: v),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 15),
                  tooltip: '删除',
                  onPressed: () {
                    widget.controller.removeVoice(v.id);
                    if (draft.voice == v.voiceId) draft.voice = '';
                    setState(() {});
                  },
                ),
              ],
            ),
          ),
        const SizedBox(height: 4),
        const Text(
          '提示：发音人保存在全局库里，改完记得点「保存并应用」把引擎的默认音色写进去。',
          style: TextStyle(fontSize: 10.5, color: Colors.black45),
        ),
      ],
    );
  }

  Future<void> _editVoice(
    EngineConfig draft, {
    required bool exists,
    required String scope,
    VoiceEntry? entry,
  }) async {
    await showIosSheet<void>(
      context,
      builder: (_) => VoiceEditSheet(
        controller: widget.controller,
        engineId: exists ? draft.id : (widget.controller.config.activeEngineId.isEmpty
            ? ''
            : widget.controller.config.activeEngineId),
        entry: entry,
      ),
    );
    if (!mounted) return;
    final items = VoiceStore.list(widget.controller.config, draft.id);
    if (draft.voice.trim().isEmpty && items.isNotEmpty) draft.voice = items.first.voiceId;
    setState(() {});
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

  Widget _field(String label, TextEditingController controller,
      {bool obscure = false, ValueChanged<String>? onChanged}) {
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
