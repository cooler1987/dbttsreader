// ============================================================================
// engine.dart —— TTS 引擎层：微软官方（免 Key）/ Fish Audio / 自定义 REST
// 含 HMAC-SHA256 鉴权（并发去重 + 401 刷新）、模板变量、cURL 导入、连通性测试
// 错误统一用 TtsFailure 分类：retryable=true 才值得重试（网络/429/5xx），
// 欠费/格式/配置错属于确定性失败，重试只会白烧额度。
// ============================================================================
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'core.dart';

// ────────────────────────────── 错误分类 ──────────────────────────────
/// 合成失败。retryable=false 表示确定性失败（欠费/格式错/配置错/4xx），
/// 播放器与导出遇到它应立即停止，不做无意义重试。
class TtsFailure implements Exception {
  final String message;
  final bool retryable;
  final Object? cause;
  TtsFailure(this.message, {this.retryable = false, this.cause});
  @override
  String toString() => message;
}

// ────────────────────────────── 音色表 ──────────────────────────────
class MsVoice {
  final String shortName;
  final String locale;
  final String gender;
  final String tag;
  const MsVoice(this.shortName, this.locale, this.gender, this.tag);
  String get title {
    final g = gender == 'Female' ? '女' : '男';
    return '$locale · $g · $tag';
  }

  String get label => '$shortName（$tag/$gender）';
}

/// 46 个内置音色：普通话 6 + 方言 2 + 粤语 3 + 台湾国语 3 + 多语种 32
const List<MsVoice> defaultMsVoices46 = <MsVoice>[
  // ── zh-CN 普通话（6）
  MsVoice('zh-CN-XiaoxiaoNeural', 'zh-CN', 'Female', '普通话'),
  MsVoice('zh-CN-XiaoyiNeural', 'zh-CN', 'Female', '普通话'),
  MsVoice('zh-CN-YunjianNeural', 'zh-CN', 'Male', '普通话'),
  MsVoice('zh-CN-YunxiNeural', 'zh-CN', 'Male', '普通话'),
  MsVoice('zh-CN-YunxiaNeural', 'zh-CN', 'Male', '普通话'),
  MsVoice('zh-CN-YunyangNeural', 'zh-CN', 'Male', '普通话'),
  // ── 方言（2）
  MsVoice('zh-CN-liaoning-XiaobeiNeural', 'zh-CN-liaoning', 'Female', '东北话'),
  MsVoice('zh-CN-shaanxi-XiaoniNeural', 'zh-CN-shaanxi', 'Female', '陕西话'),
  // ── zh-HK 粤语（3）
  MsVoice('zh-HK-HiuGaaiNeural', 'zh-HK', 'Female', '粤语'),
  MsVoice('zh-HK-HiuMaanNeural', 'zh-HK', 'Female', '粤语'),
  MsVoice('zh-HK-WanLungNeural', 'zh-HK', 'Male', '粤语'),
  // ── zh-TW 台湾国语（3）
  MsVoice('zh-TW-HsiaoChenNeural', 'zh-TW', 'Female', '台湾国语'),
  MsVoice('zh-TW-HsiaoYuNeural', 'zh-TW', 'Female', '台湾国语'),
  MsVoice('zh-TW-YunJheNeural', 'zh-TW', 'Male', '台湾国语'),
  // ── en-US（8）
  MsVoice('en-US-AriaNeural', 'en-US', 'Female', '美式英语'),
  MsVoice('en-US-JennyNeural', 'en-US', 'Female', '美式英语'),
  MsVoice('en-US-MichelleNeural', 'en-US', 'Female', '美式英语'),
  MsVoice('en-US-AnaNeural', 'en-US', 'Female', '美式英语'),
  MsVoice('en-US-GuyNeural', 'en-US', 'Male', '美式英语'),
  MsVoice('en-US-DavisNeural', 'en-US', 'Male', '美式英语'),
  MsVoice('en-US-JasonNeural', 'en-US', 'Male', '美式英语'),
  MsVoice('en-US-TonyNeural', 'en-US', 'Male', '美式英语'),
  // ── en-GB（4）
  MsVoice('en-GB-LibbyNeural', 'en-GB', 'Female', '英式英语'),
  MsVoice('en-GB-MaisieNeural', 'en-GB', 'Female', '英式英语'),
  MsVoice('en-GB-RyanNeural', 'en-GB', 'Male', '英式英语'),
  MsVoice('en-GB-ThomasNeural', 'en-GB', 'Male', '英式英语'),
  // ── ja-JP（4）
  MsVoice('ja-JP-NanamiNeural', 'ja-JP', 'Female', '日语'),
  MsVoice('ja-JP-MayuNeural', 'ja-JP', 'Female', '日语'),
  MsVoice('ja-JP-KeitaNeural', 'ja-JP', 'Male', '日语'),
  MsVoice('ja-JP-DaichiNeural', 'ja-JP', 'Male', '日语'),
  // ── ko-KR（4）
  MsVoice('ko-KR-SunHiNeural', 'ko-KR', 'Female', '韩语'),
  MsVoice('ko-KR-JiMinNeural', 'ko-KR', 'Female', '韩语'),
  MsVoice('ko-KR-SeoHyeonNeural', 'ko-KR', 'Female', '韩语'),
  MsVoice('ko-KR-InJoonNeural', 'ko-KR', 'Male', '韩语'),
  // ── fr / de / es / ru / it / pt（12）
  MsVoice('fr-FR-DeniseNeural', 'fr-FR', 'Female', '法语'),
  MsVoice('fr-FR-HenriNeural', 'fr-FR', 'Male', '法语'),
  MsVoice('de-DE-KatjaNeural', 'de-DE', 'Female', '德语'),
  MsVoice('de-DE-ConradNeural', 'de-DE', 'Male', '德语'),
  MsVoice('es-ES-ElviraNeural', 'es-ES', 'Female', '西班牙语'),
  MsVoice('es-ES-AlvaroNeural', 'es-ES', 'Male', '西班牙语'),
  MsVoice('ru-RU-SvetlanaNeural', 'ru-RU', 'Female', '俄语'),
  MsVoice('ru-RU-DmitryNeural', 'ru-RU', 'Male', '俄语'),
  MsVoice('it-IT-ElsaNeural', 'it-IT', 'Female', '意大利语'),
  MsVoice('it-IT-DiegoNeural', 'it-IT', 'Male', '意大利语'),
  MsVoice('pt-BR-FranciscaNeural', 'pt-BR', 'Female', '葡萄牙语'),
  MsVoice('pt-BR-AntonioNeural', 'pt-BR', 'Male', '葡萄牙语'),
];

// ────────────────────────────── 引擎抽象 ──────────────────────────────
class EngineTestResult {
  final String engineName;
  final bool success;
  final int latencyMs;
  final String message;
  EngineTestResult({
    required this.engineName,
    required this.success,
    required this.latencyMs,
    required this.message,
  });
}

abstract class TtsEngine {
  String get name;
  String get defaultVoice;

  /// 合成结果的容器格式，导出时用来判断能否直接拼接
  String get audioFormat => 'mp3';

  Future<Uint8List> synthesize({
    required String text,
    required String voice,
    required double speed,
  });
  Future<EngineTestResult> test();
}

// ────────────────────────────── 微软官方引擎（免 Key） ──────────────────────────────
class MicrosoftEngine implements TtsEngine {
  @override
  String get audioFormat => 'mp3';
  static const String authUrl = 'https://dev.microsofttranslator.com/apps/endpoint?api-version=1.0';
  static const String clientConstant =
      'oik6PdDdMnOXemTbwvMn9de/h9lFnfBaCWbGMMZqqoSaQaqUOqjVGm5NqsmjcBI1x+sS9ugjB55HEJWRiFXYFw==';
  static String? _token;
  static String? _region;
  static int _expires = 0;
  static Future<Map<String, String>>? _inFlightAuth;
  static String _tokenRouteKey = '';
  final NetworkRoute route;
  final int bitrate;
  MicrosoftEngine({required this.route, this.bitrate = 64});
  @override
  String get name => '微软官方引擎';
  @override
  String get defaultVoice => 'zh-CN-XiaoxiaoNeural';
  static void invalidateToken() {
    _token = null;
    _region = null;
    _expires = 0;
    _inFlightAuth = null;
  }

  static String _stamp(DateTime value) {
    const days = ['sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat'];
    const months = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'];
    String two(int v) => v < 10 ? '0$v' : '$v';
    final d = value.toUtc();
    return '${days[d.weekday % 7]}, ${two(d.day)} ${months[d.month - 1]} ${d.year} '
        '${two(d.hour)}:${two(d.minute)}:${two(d.second)}gmt';
  }

  static String _signature(String stamp, String nonce) {
    final url = Uri.encodeComponent(authUrl.split('://')[1]);
    final data = ('MSTranslatorAndroidApp$url$stamp$nonce').toLowerCase();
    final mac = Hmac(sha256, base64Decode(clientConstant)).convert(utf8.encode(data));
    return 'MSTranslatorAndroidApp::${base64Encode(mac.bytes)}::$stamp::$nonce';
  }

  Future<Map<String, String>> _endpoint(http.Client client) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    // token 与路由（代理）绑定：换了网络策略要重新取
    if (_token != null && _region != null && _expires > now + 60000 && _tokenRouteKey == route.key) {
      return {'token': _token!, 'region': _region!};
    }
    final inflight = _inFlightAuth;
    if (inflight != null) return inflight;
    final future = () async {
      try {
        final stamp = _stamp(DateTime.now());
        final nonce = DateTime.now().microsecondsSinceEpoch.toString().padLeft(32, '0');
        final res = await client.post(
          Uri.parse(authUrl),
          headers: {
            'X-MT-Signature': _signature(stamp, nonce),
            'X-ClientVersion': '4.0.530a 5fe1dc6c',
            'X-UserId': nonce.substring(0, 16),
            'X-HomeGeographicRegion': 'zh-Hans-CN',
            'X-ClientTraceId': nonce,
            'Accept-Language': 'zh-Hans',
            'User-Agent': 'okhttp/4.5.0',
            'Content-Type': 'application/json; charset=utf-8',
          },
        ).timeout(const Duration(seconds: 15));
        if (res.statusCode != 200) {
          AppLogger.error('微软鉴权异常 [HTTP ${res.statusCode}]', res.body);
          throw TtsFailure(
            '微软认证失败：HTTP ${res.statusCode}',
            retryable: res.statusCode == 429 || res.statusCode >= 500,
          );
        }
        final data = jsonDecode(utf8.decode(res.bodyBytes));
        final token = asString(asMap(data)['t']);
        final region = asString(asMap(data)['r'], 'eastasia');
        var expires = DateTime.now().millisecondsSinceEpoch + 600000;
        try {
          final parts = token.split('.');
          if (parts.length == 3) {
            var payloadPart = parts[1].replaceAll('-', '+').replaceAll('_', '/');
            while (payloadPart.length % 4 != 0) {
              payloadPart += '=';
            }
            final payload = asMap(jsonDecode(utf8.decode(base64Decode(payloadPart))));
            if (payload['exp'] is num) expires = (payload['exp'] as num).toInt() * 1000;
          }
        } catch (_) {}
        _token = token;
        _region = region;
        _expires = expires;
        _tokenRouteKey = route.key;
        AppLogger.info('微软 Token 换取成功 [区域: $region]');
        return <String, String>{'token': token, 'region': region};
      } finally {
        _inFlightAuth = null;
      }
    }();
    _inFlightAuth = future;
    return future;
  }

  String _buildSsml(String text, String voice, double speed) {
    final rateValue = ((speed - 1) * 100).round().clamp(-100, 200).toInt();
    final rate = rateValue >= 0 ? '+$rateValue%' : '$rateValue%';
    // 先去掉 XML 1.0 不允许的控制字符（否则服务端直接 400），再做转义
    final cleaned = text.replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '');
    final escaped = cleaned
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
    final langRaw = voice.contains('-') ? voice.split('-').take(2).join('-') : 'zh-CN';
    final lang = langRaw.replaceAll(RegExp(r'[^A-Za-z0-9-]'), '');
    final safeVoice = voice.replaceAll(RegExp(r'[^A-Za-z0-9\-_]'), '');
    return '<speak version="1.0" xmlns="http://www.w3.org/2001/10/synthesis" '
        'xmlns:mstts="https://www.w3.org/2001/mstts" xml:lang="$lang">'
        '<voice name="$safeVoice"><prosody rate="$rate" pitch="+0%" volume="+0%">$escaped</prosody>'
        '</voice></speak>';
  }

  @override
  Future<Uint8List> synthesize({
    required String text,
    required String voice,
    required double speed,
  }) async {
    final client = await HttpClientFactory.create(route, timeout: const Duration(seconds: 20));
    final stopwatch = Stopwatch()..start();
    final ssml = _buildSsml(text, voice, speed);
    final format = bitrate >= 128
        ? 'audio-16khz-128kbitrate-mono-mp3'
        : 'audio-16khz-64kbitrate-mono-mp3';
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final endpoint = await _endpoint(client);
        final url = Uri.parse(
          'https://${endpoint['region']}.tts.speech.microsoft.com/cognitiveservices/v1',
        );
        final res = await client
            .post(
              url,
              headers: {
                'Authorization': 'Bearer ${endpoint['token']}',
                'X-Microsoft-OutputFormat': format,
                'User-Agent': 'okhttp/4.5.0',
                'Content-Type': 'application/ssml+xml',
              },
              body: Uint8List.fromList(utf8.encode(ssml)),
            )
            .timeout(const Duration(seconds: 60));
        if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
          stopwatch.stop();
          AppLogger.info(
            '微软合成完成 [${voice.split('-').first}] ${stopwatch.elapsedMilliseconds}ms '
            '${formatFileSize(res.bodyBytes.length)}${attempt > 0 ? ' (retry $attempt)' : ''}',
          );
          return res.bodyBytes;
        }
        if (res.statusCode == 401 || res.statusCode == 403) {
          // Token 失效：刷新后重试（始终用 Bearer 写法）
          AppLogger.debug('微软 ${res.statusCode}，刷新 Token 后重试', 'attempt=$attempt');
          invalidateToken();
          if (attempt < 2) {
            await Future<void>.delayed(Duration(milliseconds: 200 * (attempt + 1)));
            continue;
          }
          throw TtsFailure('微软认证失败：HTTP ${res.statusCode}');
        }
        if (res.statusCode == 429 || res.statusCode >= 500) {
          if (attempt < 2) {
            await Future<void>.delayed(Duration(milliseconds: 600 * (attempt + 1)));
            continue;
          }
          throw TtsFailure('微软合成失败：HTTP ${res.statusCode}', retryable: true);
        }
        // 其余 4xx（400 语法错 / 404 音色不存在等）是确定性失败，不重试
        AppLogger.error('微软合成失败 [HTTP ${res.statusCode}]', res.body);
        throw TtsFailure('微软合成失败：HTTP ${res.statusCode}');
      } on TtsFailure {
        rethrow;
      } catch (e) {
        // 网络超时 / 连接被重置：重试
        if (attempt < 2) {
          AppLogger.debug('微软请求异常，准备重试', '$e');
          await Future<void>.delayed(Duration(milliseconds: 500 * (attempt + 1)));
          continue;
        }
        throw TtsFailure('微软请求异常：$e', retryable: true, cause: e);
      }
    }
    throw TtsFailure('微软认证连续失效');
  }

  @override
  Future<EngineTestResult> test() async {
    final watch = Stopwatch()..start();
    try {
      final client = await HttpClientFactory.create(route);
      final endpoint = await _endpoint(client);
      watch.stop();
      return EngineTestResult(
        engineName: name,
        success: true,
        latencyMs: watch.elapsedMilliseconds,
        message: '鉴权成功，区域 ${endpoint['region']}',
      );
    } catch (e) {
      watch.stop();
      return EngineTestResult(
        engineName: name,
        success: false,
        latencyMs: watch.elapsedMilliseconds,
        message: '$e',
      );
    }
  }
}

// ────────────────────────────── Fish Audio ──────────────────────────────
class FishEngine implements TtsEngine {
  final EngineConfig config;
  FishEngine(this.config);
  @override
  String get name => config.name;
  @override
  String get defaultVoice => defaultFishVoiceId;
  @override
  String get audioFormat => config.fishFormat.trim().toLowerCase() == 'wav' ? 'wav' : 'mp3';
  @override
  Future<Uint8List> synthesize({
    required String text,
    required String voice,
    required double speed,
  }) async {
    if (config.fishKey.trim().isEmpty) {
      throw TtsFailure('Fish Audio 未配置 API Key');
    }
    if (voice.trim().isEmpty) {
      throw TtsFailure('Fish Audio 未填写发音人 ID');
    }
    final client = await HttpClientFactory.create(config.route, timeout: const Duration(seconds: 20));
    final watch = Stopwatch()..start();
    final body = <String, dynamic>{
      'text': text,
      // 发音人只能放在 reference_id；模型版本走请求头 model（Fish 官方要求）
      'reference_id': voice.trim(),
      'format': config.fishFormat,
      'mp3_bitrate': normalizeBitrate(config.bitrate),
      'latency': config.fishLatency,
      'prosody': {'speed': speed, 'volume': 0},
    };
    Future<http.Response> send(String model) {
      return client
          .post(
            Uri.parse('https://api.fish.audio/v1/tts'),
            headers: {
              'Authorization': 'Bearer ${config.fishKey.trim()}',
              'Content-Type': 'application/json',
              'Accept': 'audio/mpeg',
              'model': model,
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 60));
    }

    var model = config.fishModel.trim().isEmpty ? defaultFishModel : config.fishModel.trim();
    for (var attempt = 0; attempt < 2; attempt++) {
      http.Response res;
      try {
        res = await send(model);
        // 402：当前模型额度不足。Fish 官方提示可改用免费模型，自动降级一次
        if (res.statusCode == 402 && model != defaultFishModel) {
          AppLogger.info('Fish 模型 $model 额度不足，自动改用免费模型 $defaultFishModel 重试');
          model = defaultFishModel;
          res = await send(model);
        }
      } catch (e) {
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          continue;
        }
        throw TtsFailure('Fish 请求异常：$e', retryable: true, cause: e);
      }
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        watch.stop();
        AppLogger.debug('Fish 合成完成 ${watch.elapsedMilliseconds}ms ${formatFileSize(res.bodyBytes.length)}（model=$model）');
        return res.bodyBytes;
      }
      final msg = _safeBody(res);
      if (res.statusCode == 429 || res.statusCode >= 500) {
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 700));
          continue;
        }
        throw TtsFailure('Fish 合成失败：HTTP ${res.statusCode} $msg', retryable: true);
      }
      AppLogger.error('Fish 合成失败 [HTTP ${res.statusCode}]', msg);
      if (res.statusCode == 402) {
        throw TtsFailure(
          'Fish 额度不足：当前账号对模型 $model 没有可用额度。可在设置里把模型改成 $defaultFishModel（免费），或到 fish.audio 充值后再用收费模型。服务器原文：$msg',
        );
      }
      throw TtsFailure('Fish 合成失败：HTTP ${res.statusCode} $msg');
    }
    throw TtsFailure('Fish 合成失败', retryable: true);
  }

  String _safeBody(http.Response res) {
    try {
      final s = utf8.decode(res.bodyBytes, allowMalformed: true);
      return s.length > 200 ? '${s.substring(0, 200)}…' : s;
    } catch (_) {
      return '';
    }
  }

  Future<List<Map<String, dynamic>>> fetchModels() async {
    if (config.fishKey.trim().isEmpty) return <Map<String, dynamic>>[];
    final client = await HttpClientFactory.create(config.route);
    final res = await client.get(
      Uri.parse('https://api.fish.audio/model?page_size=30&page_number=1'),
      headers: {'Authorization': 'Bearer ${config.fishKey.trim()}'},
    ).timeout(const Duration(seconds: 20));
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
    final data = asMap(jsonDecode(utf8.decode(res.bodyBytes)));
    final items = asList(data['items'] ?? data['data'] ?? data);
    return items.map((e) {
      final m = asMap(e);
      return {
        'id': asString(m['_id'] ?? m['id']),
        'title': asString(m['title'] ?? m['name'], '未命名模型'),
        'tags': asList(m['tags']).map((e) => asString(e)).join(' / '),
      };
    }).toList();
  }

  Future<Map<String, dynamic>> modelInfo(String id) async {
    final client = await HttpClientFactory.create(config.route);
    final res = await client.get(
      Uri.parse('https://api.fish.audio/model/$id'),
      headers: {'Authorization': 'Bearer ${config.fishKey.trim()}'},
    ).timeout(const Duration(seconds: 20));
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
    return asMap(jsonDecode(utf8.decode(res.bodyBytes)));
  }

  @override
  Future<EngineTestResult> test() async {
    final watch = Stopwatch()..start();
    // 用真实配置的音色测：官方示例能通 ≠ 你的 reference_id 可用
    final voice = config.voice.trim().isEmpty ? defaultFishVoiceId : config.voice.trim();
    try {
      final data = await synthesize(text: '连通性测试', voice: voice, speed: 1.0);
      watch.stop();
      return EngineTestResult(
        engineName: name,
        success: true,
        latencyMs: watch.elapsedMilliseconds,
        message: '合成成功（音色 $voice），返回 ${formatFileSize(data.length)}',
      );
    } catch (e) {
      watch.stop();
      return EngineTestResult(engineName: name, success: false, latencyMs: watch.elapsedMilliseconds, message: '$e');
    }
  }
}

// ────────────────────────────── 自定义 REST ──────────────────────────────
class EngineTemplate {
  final String name;
  final String description;
  final CustomRequest request;
  const EngineTemplate(this.name, this.description, this.request);
}

class EngineTemplates {
  static final List<EngineTemplate> all = <EngineTemplate>[
    EngineTemplate(
      'Fish 中转',
      '本地中转服务，返回裸 MP3 流',
      CustomRequest(
        method: 'POST',
        url: 'http://127.0.0.1:8080/v1/tts',
        headers: [
          HeaderPair(name: 'Content-Type', value: 'application/json'),
          HeaderPair(name: 'Authorization', value: 'Bearer {{api_key}}'),
        ],
        bodyMode: BodyMode.json,
        body: '{"text":"{{text}}","reference_id":"{{voice}}","format":"mp3",'
            '"latency":"normal","prosody":{"speed":{{speed}}}}',
        responseMode: ResponseMode.bytes,
      ),
    ),
    EngineTemplate(
      '小米 MiMo',
      'JSON + Base64 音频字段（端点请按官方文档替换）',
      CustomRequest(
        method: 'POST',
        url: 'http://127.0.0.1:9000/mimo/tts',
        headers: [
          HeaderPair(name: 'Content-Type', value: 'application/json'),
          HeaderPair(name: 'Authorization', value: 'Bearer {{api_key}}'),
        ],
        bodyMode: BodyMode.json,
        body: '{"text":"{{text}}","voice":"{{voice}}","speed":{{speed}},"format":"mp3"}',
        responseMode: ResponseMode.base64Json,
        fieldPath: 'data.audio',
      ),
    ),
    EngineTemplate(
      'OpenAI',
      '官方 /v1/audio/speech，返回裸 MP3',
      CustomRequest(
        method: 'POST',
        url: 'https://api.openai.com/v1/audio/speech',
        headers: [
          HeaderPair(name: 'Content-Type', value: 'application/json'),
          HeaderPair(name: 'Authorization', value: 'Bearer {{api_key}}'),
        ],
        bodyMode: BodyMode.json,
        body: '{"model":"gpt-4o-mini-tts","voice":"{{voice}}","input":"{{text}}",'
            '"speed":{{speed}},"response_format":"mp3"}',
        responseMode: ResponseMode.bytes,
      ),
    ),
    EngineTemplate(
      'Edge HTTP',
      '本地 Edge-TTS 桥接，JSON 请求 + 裸流返回',
      CustomRequest(
        method: 'POST',
        url: 'http://127.0.0.1:8080/edge/tts',
        headers: [HeaderPair(name: 'Content-Type', value: 'application/json')],
        bodyMode: BodyMode.json,
        body: '{"text":"{{text}}","voice":"{{voice}}","rate":"{{rate_value}}"}',
        responseMode: ResponseMode.bytes,
      ),
    ),
  ];
}

class TemplateRenderer {
  static final RegExp _varRe = RegExp(r'\{\{([a-zA-Z_][a-zA-Z0-9_]*)\}\}');

  /// 单遍替换：正文里若恰好含 "{{voice}}" 之类文本，不会被后续轮次二次替换
  static String render(String template, Map<String, String> vars) {
    return template.replaceAllMapped(_varRe, (m) {
      final key = m.group(1)!;
      return vars.containsKey(key) ? vars[key]! : m.group(0)!;
    });
  }

  /// 供 JSON 字符串内部使用的转义（含其余控制字符清理）
  static String jsonInner(String text) => text
      .replaceAll('\\', '\\\\')
      .replaceAll('"', '\\"')
      .replaceAll('\n', '\\n')
      .replaceAll('\r', '\\r')
      .replaceAll('\t', '\\t')
      .replaceAll('\b', '\\b')
      .replaceAll('\f', '\\f')
      .replaceAll(RegExp(r'[\x00-\x1F]'), '');

  /// jsonBody=true 用于 JSON 请求体（text/voice/api_key 做 JSON 内转义）；
  /// jsonBody=false 用于 URL / 请求头（原样，不做 JSON 转义）。
  static Map<String, String> vars({
    required String text,
    required String voice,
    required double speed,
    String apiKey = '',
    String format = 'mp3',
    int bitrate = 64,
    bool jsonBody = true,
  }) {
    final rate = ((speed - 1) * 100).round();
    return {
      'text': jsonBody ? jsonInner(text) : text,
      'text_json': jsonEncode(text),
      'text_url': Uri.encodeComponent(text),
      'voice': jsonBody ? jsonInner(voice) : voice,
      'speed': speed.toStringAsFixed(2),
      'rate_percent': '$rate',
      'rate_value': rate >= 0 ? '+$rate%' : '$rate%',
      'api_key': jsonBody ? jsonInner(apiKey) : apiKey,
      'format': format,
      'bitrate': '$bitrate',
    };
  }
}

class CustomEngine implements TtsEngine {
  @override
  String get audioFormat => 'mp3';
  final EngineConfig config;
  CustomEngine(this.config);
  @override
  String get name => config.name;
  @override
  String get defaultVoice => 'default';
  @override
  Future<Uint8List> synthesize({
    required String text,
    required String voice,
    required double speed,
  }) async {
    final req = config.custom;
    if (req.url.trim().isEmpty) throw TtsFailure('自定义引擎未配置 URL');
    // 两套变量：URL/请求头用原始值，JSON 体用转义值
    final rawVars = TemplateRenderer.vars(
      text: text,
      voice: voice,
      speed: speed,
      apiKey: config.fishKey,
      format: config.fishFormat,
      bitrate: normalizeBitrate(config.bitrate),
      jsonBody: false,
    );
    final bodyVars = TemplateRenderer.vars(
      text: text,
      voice: voice,
      speed: speed,
      apiKey: config.fishKey,
      format: config.fishFormat,
      bitrate: normalizeBitrate(config.bitrate),
      jsonBody: req.bodyMode == BodyMode.json,
    );
    final client = await HttpClientFactory.create(config.route,
        timeout: Duration(seconds: math.min(req.timeoutSec, 20)));
    final watch = Stopwatch()..start();
    final url = TemplateRenderer.render(req.url.trim(), rawVars);
    final headers = <String, String>{};
    for (final h in req.headers) {
      final k = TemplateRenderer.render(h.name, rawVars).trim();
      if (k.isEmpty) continue;
      headers[k] = TemplateRenderer.render(h.value, rawVars);
    }
    final body = req.bodyMode == BodyMode.none ? '' : TemplateRenderer.render(req.body, bodyVars);
    final uri = Uri.parse(url);
    final method = req.method.toUpperCase();
    final timeout = Duration(seconds: req.timeoutSec.clamp(5, 300).toInt());
    http.Response res;
    try {
      switch (method) {
        case 'GET':
          res = await client.get(uri, headers: headers).timeout(timeout);
          break;
        case 'PUT':
          res = await client.put(uri, headers: headers, body: body).timeout(timeout);
          break;
        default:
          res = await client.post(uri, headers: headers, body: body).timeout(timeout);
      }
    } catch (e) {
      throw TtsFailure('自定义引擎请求异常：$e', retryable: true, cause: e);
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = utf8.decode(res.bodyBytes, allowMalformed: true);
      AppLogger.error('自定义引擎失败 [HTTP ${res.statusCode}]', msg.length > 300 ? msg.substring(0, 300) : msg);
      throw TtsFailure(
        'HTTP ${res.statusCode} ${msg.length > 120 ? msg.substring(0, 120) : msg}',
        retryable: res.statusCode == 429 || res.statusCode >= 500,
      );
    }
    Uint8List audio;
    try {
      switch (req.responseMode) {
        case ResponseMode.bytes:
          audio = res.bodyBytes;
          break;
        case ResponseMode.base64Json:
          final json = jsonDecode(utf8.decode(res.bodyBytes));
          final field = _dig(json, req.fieldPath);
          audio = _decodeBase64Field(field);
          break;
        case ResponseMode.urlJson:
          final json = jsonDecode(utf8.decode(res.bodyBytes));
          final field = asString(_dig(json, req.fieldPath));
          if (field.isEmpty) throw TtsFailure('响应中找不到音频 URL（字段 ${req.fieldPath}）');
          if (!field.startsWith('http')) throw TtsFailure('音频 URL 非法：$field');
          // 音频地址通常不是同一台服务器：不能把 Authorization / api_key 带过去；
          // 但要走同一套代理路由，否则开了系统代理下载境外 CDN 会失败。
          final audioClient = await HttpClientFactory.create(config.route,
              timeout: Duration(seconds: math.min(req.timeoutSec, 20)));
          final http.Response audioRes;
          try {
            audioRes = await audioClient
                .get(Uri.parse(field), headers: const {'Accept': 'audio/*'})
                .timeout(timeout);
          } catch (e) {
            throw TtsFailure('音频下载异常：$e', retryable: true, cause: e);
          }
          if (audioRes.statusCode != 200) {
            throw TtsFailure('音频下载失败 HTTP ${audioRes.statusCode}',
                retryable: audioRes.statusCode == 429 || audioRes.statusCode >= 500);
          }
          audio = audioRes.bodyBytes;
          break;
      }
    } on TtsFailure {
      rethrow;
    } catch (e) {
      // 附上服务器返回片段，配置错时不用再盲猜字段路径
      final preview = utf8.decode(res.bodyBytes.take(200).toList(), allowMalformed: true);
      throw TtsFailure('响应解析失败（检查响应模式/字段路径）：$e；服务器返回片段：$preview');
    }
    if (audio.isEmpty) throw TtsFailure('响应音频为空');
    watch.stop();
    AppLogger.debug('自定义引擎合成完成 ${watch.elapsedMilliseconds}ms ${formatFileSize(audio.length)}');
    return audio;
  }

  dynamic _dig(dynamic json, String path) {
    if (path.trim().isEmpty) return json;
    dynamic cur = json;
    for (final rawToken in path.split('.')) {
      final token = rawToken.trim();
      if (token.isEmpty) continue;
      final idxMatch = RegExp(r'^([^\[]+)?\[(\d+)\]$').firstMatch(token);
      if (idxMatch != null) {
        final key = idxMatch.group(1);
        final idx = int.tryParse(idxMatch.group(2) ?? '') ?? 0;
        if (key != null && key.isNotEmpty) {
          if (cur is Map) cur = cur[key];
        }
        if (cur is List && idx < cur.length) {
          cur = cur[idx];
        } else {
          return null;
        }
        continue;
      }
      if (cur is Map) {
        cur = cur[token];
      } else if (cur is List) {
        final i = int.tryParse(token);
        if (i == null || i < 0 || i >= cur.length) return null;
        cur = cur[i];
      } else {
        return null;
      }
    }
    return cur;
  }

  Uint8List _decodeBase64Field(dynamic field) {
    var s = asString(field).trim();
    if (s.isEmpty) throw TtsFailure('响应中找不到 base64 音频字段');
    final comma = s.indexOf('base64,');
    if (s.startsWith('data:') && comma > 0) s = s.substring(comma + 7);
    s = s.replaceAll(RegExp(r'\s+'), '');
    while (s.length % 4 != 0) {
      s += '=';
    }
    return base64Decode(s);
  }

  @override
  Future<EngineTestResult> test() async {
    final watch = Stopwatch()..start();
    try {
      final bytes = await synthesize(text: '连通性测试', voice: config.voice, speed: 1.0);
      watch.stop();
      return EngineTestResult(
        engineName: name,
        success: bytes.isNotEmpty,
        latencyMs: watch.elapsedMilliseconds,
        message: '成功，返回 ${formatFileSize(bytes.length)}',
      );
    } catch (e) {
      watch.stop();
      return EngineTestResult(engineName: name, success: false, latencyMs: watch.elapsedMilliseconds, message: '$e');
    }
  }
}

// ────────────────────────────── cURL 导入 ──────────────────────────────
class CurlParser {
  static CustomRequest? parse(String input) {
    var text = input.trim();
    if (text.startsWith('&')) text = text.substring(1).trim(); // PowerShell: & curl.exe ...
    if (!text.toLowerCase().startsWith('curl')) return null;
    final tokens = _tokenize(text);
    String method = '';
    String url = '';
    final headers = <HeaderPair>[];
    var body = '';
    var hasBody = false;
    for (var i = 0; i < tokens.length; i++) {
      final t = tokens[i];
      if (i == 0) continue;
      switch (t) {
        case '-X':
        case '--request':
          if (i + 1 < tokens.length) method = tokens[++i].toUpperCase();
          break;
        case '-H':
        case '--header':
          if (i + 1 < tokens.length) {
            final raw = tokens[++i];
            final idx = raw.indexOf(':');
            if (idx > 0) {
              headers.add(HeaderPair(name: raw.substring(0, idx).trim(), value: raw.substring(idx + 1).trim()));
            }
          }
          break;
        case '-d':
        case '--data':
        case '--data-raw':
        case '--data-binary':
        case '--data-ascii':
          if (i + 1 < tokens.length) {
            final v = tokens[++i];
            // 多个 -d 按 curl 语义用 & 拼接
            body = hasBody ? '$body&$v' : v;
            hasBody = true;
          }
          break;
        case '--json':
          if (i + 1 < tokens.length) {
            body = tokens[++i];
            hasBody = true;
            headers.add(HeaderPair(name: 'Content-Type', value: 'application/json'));
            headers.add(HeaderPair(name: 'Accept', value: 'application/json'));
          }
          break;
        case '--url':
          if (i + 1 < tokens.length) url = tokens[++i];
          break;
        case '-A':
        case '--user-agent':
          if (i + 1 < tokens.length) headers.add(HeaderPair(name: 'User-Agent', value: tokens[++i]));
          break;
        case '-b':
        case '--cookie':
          if (i + 1 < tokens.length) headers.add(HeaderPair(name: 'Cookie', value: tokens[++i]));
          break;
        case '-u':
          if (i + 1 < tokens.length) {
            final auth = base64Encode(utf8.encode(tokens[++i]));
            headers.add(HeaderPair(name: 'Authorization', value: 'Basic $auth'));
          }
          break;
        case '-e':
        case '--referer':
        case '-o':
        case '--output':
        case '-m':
        case '--max-time':
        case '--connect-timeout':
        case '-x':
        case '--proxy':
        case '-F':
        case '--form':
          i++; // 跳过参数值
          break;
        default:
          if (t.startsWith('-')) break;
          if (url.isEmpty) url = t;
          break;
      }
    }
    if (url.isEmpty) return null;
    if (method.isEmpty) method = hasBody ? 'POST' : 'GET';
    var bodyMode = BodyMode.none;
    if (hasBody) {
      final ct = headers.firstWhere(
        (h) => h.name.toLowerCase() == 'content-type',
        orElse: () => HeaderPair(),
      ).value.toLowerCase();
      final looksJson = body.trimLeft().startsWith('{') || body.trimLeft().startsWith('[');
      bodyMode = (ct.contains('json') || (ct.isEmpty && looksJson)) ? BodyMode.json : BodyMode.text;
    }
    // 若响应不像二进制，尝试按 JSON Base64 处理
    var responseMode = ResponseMode.bytes;
    const fieldPath = 'data';
    if (body.toLowerCase().contains('base64')) {
      responseMode = ResponseMode.base64Json;
    }
    return CustomRequest(
      method: method,
      url: url,
      headers: headers,
      bodyMode: bodyMode,
      body: body,
      responseMode: responseMode,
      fieldPath: fieldPath,
      timeoutSec: 60,
    );
  }

  static List<String> _tokenize(String input) {
    final out = <String>[];
    final buf = StringBuffer();
    var quote = '';
    var hasToken = false;
    void flush() {
      if (hasToken) {
        out.add(buf.toString());
        buf.clear();
        hasToken = false;
      }
    }

    for (var i = 0; i < input.length; i++) {
      final c = input[i];
      if (quote.isNotEmpty) {
        if (c == quote) {
          quote = '';
        } else if (c == '\\' && quote == '"' && i + 1 < input.length) {
          buf.write(input[++i]);
        } else {
          buf.write(c);
        }
        continue;
      }
      if (c == '"' || c == "'") {
        quote = c;
        hasToken = true;
        continue;
      }
      // 续行：bash 的 \、cmd 的 ^、PowerShell 的反引号（兼容 \r\n）
      if ((c == '\\' || c == '^' || c == '`') && i + 1 < input.length) {
        var j = i + 1;
        if (input[j] == '\r' && j + 1 < input.length && input[j + 1] == '\n') j++;
        if (input[j] == '\n' || input[j] == '\r') {
          i = j;
          continue;
        }
      }
      if (c == '\n' || c == '\r' || c == ' ' || c == '\t') {
        flush();
        continue;
      }
      buf.write(c);
      hasToken = true;
    }
    flush();
    return out;
  }
}

// ────────────────────────────── 工厂 / 缓存指纹 / 连通性 ──────────────────────────────
class EngineFactory {
  static TtsEngine create(EngineConfig config) {
    switch (config.kind) {
      case EngineKind.microsoft:
        return MicrosoftEngine(route: config.route, bitrate: normalizeBitrate(config.bitrate));
      case EngineKind.fish:
        return FishEngine(config);
      case EngineKind.custom:
        return CustomEngine(config);
    }
  }

  /// 播放缓存 key 用的引擎指纹：URL / 请求体 / 模型 / 码率 / 路由不同的两个引擎，
  /// 绝不能命中彼此的音频（旧版只用 runtimeType）。不含 API Key，换 Key 仍可复用缓存。
  static String signatureOf(EngineConfig c) {
    final custom = c.custom;
    final headers = custom.headers.map((h) => '${h.name}:${h.value}').join('|');
    final raw = <Object>[
      c.kind.name, c.id, normalizeBitrate(c.bitrate), c.route.key,
      c.fishModel, c.fishFormat, c.fishLatency,
      custom.method, custom.url, headers, custom.bodyMode.name,
      custom.body, custom.responseMode.name, custom.fieldPath,
    ].join('§');
    return md5Hex(raw);
  }
}

/// 播放缓存指纹入口。
///
/// 为什么用 extension 而不是在 TtsEngine 里加接口成员：
/// Dart 的 `implements` 不继承抽象类的默认实现，加接口成员会逼着
/// MicrosoftEngine 也必须写一遍。这里按实际类型分派，
/// 三个引擎类本身一行都不用动，微软引擎保持原始实现。
extension TtsEngineSignature on TtsEngine {
  String get signature {
    final self = this;
    if (self is FishEngine) return EngineFactory.signatureOf(self.config);
    if (self is CustomEngine) return EngineFactory.signatureOf(self.config);
    // 微软这类无配置引擎：类型名就够（切码率时播放器会整体清缓存，不会串音频）
    return self.runtimeType.toString();
  }
}

class ConnectivityTester {
  static Future<List<EngineTestResult>> testAll(List<EngineConfig> configs) async {
    final enabled = configs.where((e) {
      if (e.enabled) return true;
      if (e.kind == EngineKind.fish && e.fishKey.trim().isNotEmpty) return true;
      if (e.kind == EngineKind.custom && e.custom.url.trim().isNotEmpty) return true;
      return false;
    }).toList();
    if (enabled.isEmpty) {
      return [
        EngineTestResult(engineName: '—', success: false, latencyMs: 0, message: '没有可测试的引擎')
      ];
    }
    // 逐个测：并发测会把正在朗读的 token 一起打掉，也更容易被限流
    final results = <EngineTestResult>[];
    for (final cfg in enabled) {
      try {
        results.add(await EngineFactory.create(cfg).test());
      } catch (e) {
        results.add(EngineTestResult(engineName: cfg.name, success: false, latencyMs: 0, message: '$e'));
      }
    }
    AppLogger.info('连通性测试：${results.map((r) => '${r.engineName}=${r.success}').join(', ')}');
    return results;
  }
}
