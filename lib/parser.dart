// ============================================================================
// parser.dart —— 解析层：EPUB / TXT / MD / DOCX 统一走「全文 + 字符区间」
// 章节识别：MD 标题级别（#~######、setext）/ TXT 章回体（卷-章-节）/ EPUB 目录
// 解析与缓存编解码全部在 isolate 里执行，不占用 UI 线程；
// isolate 内的警告收集到 warnings，回到主 isolate 再落日志。
// ============================================================================
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:charset/charset.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart' as xml;
import 'core.dart';

// ────────────────────────────── 数据模型 ──────────────────────────────
class Sentence {
  /// 全文中的起止字符区间（左闭右开）
  final int start;
  final int end;
  final int para;

  /// 运行期从全文切出来的文本；缓存里不存，避免体积翻倍
  final String text;
  const Sentence({required this.start, required this.end, required this.para, this.text = ''});
  Sentence withText(String value) => Sentence(start: start, end: end, para: para, text: value);
  factory Sentence.fromJson(dynamic raw) {
    if (raw is List) {
      return Sentence(
        start: asInt(raw.isNotEmpty ? raw[0] : 0),
        end: asInt(raw.length > 1 ? raw[1] : 0),
        para: asInt(raw.length > 2 ? raw[2] : 0),
      );
    }
    final m = asMap(raw);
    return Sentence(
      start: asInt(m['start']),
      end: asInt(m['end']),
      para: asInt(m['para']),
      text: asString(m['text']),
    );
  }
  List<int> toCompact() => [start, end, para];
  Map<String, dynamic> toJson() => {'start': start, 'end': end, 'para': para, 'text': text};
}

/// 标题提示：只记「标题 + 级别 + 字符偏移」，重新断句时不用重读源文件
class ChapterHint {
  final String title;
  final int level;
  final int offset;
  const ChapterHint({required this.title, required this.level, required this.offset});
  factory ChapterHint.fromJson(dynamic raw) {
    final m = asMap(raw);
    return ChapterHint(
      title: asString(m['title']),
      level: asInt(m['level'], 2),
      offset: asInt(m['offset']),
    );
  }
  Map<String, dynamic> toJson() => {'title': title, 'level': level, 'offset': offset};
}

class ChapterRef {
  final String title;
  final int start; // 段落下标
  final int end; // 段落下标（不含）
  final int level; // 1=卷/部  2=章/回  3=节 …… 最多 6 级
  const ChapterRef({required this.title, required this.start, required this.end, this.level = 2});
}

class ParsedBook {
  final String id;
  final String title;
  final String format;
  final String fullText;
  final String path;
  final List<Sentence> sentences;
  final List<int> paragraphStarts;
  final List<ChapterRef> chapters;
  final List<ChapterHint> chapterHints;
  final SentenceRule rule;
  final String ruleSign;
  final String fingerprint;
  final bool cached;
  final bool ephemeral;

  /// isolate 内不能写主日志，警告先攒在这里，回主 isolate 再输出
  final List<String> warnings;
  ParsedBook({
    required this.id,
    required this.title,
    required this.format,
    required this.fullText,
    required this.sentences,
    required this.paragraphStarts,
    required this.chapters,
    this.chapterHints = const <ChapterHint>[],
    required this.rule,
    required this.ruleSign,
    required this.fingerprint,
    this.path = '',
    this.cached = false,
    this.ephemeral = false,
    this.warnings = const <String>[],
  });
  int get totalChars => fullText.length;
  int get paragraphCount => paragraphStarts.length;

  /// 标题段落集合：正文加粗判断 O(1)，不再每段扫一遍 chapters/hints
  Set<int>? _titleParaCache;
  Set<int> get titleParagraphs => _titleParaCache ??= <int>{
        for (final ch in chapters)
          if (ch.title.length <= 60) ch.start,
      };
  bool isChapterTitleParagraph(int para) => titleParagraphs.contains(para);
  int sentenceIndexAt(int offset) {
    if (sentences.isEmpty) return 0;
    var lo = 0;
    var hi = sentences.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (sentences[mid].start <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  int charOffsetOf(int index) {
    if (sentences.isEmpty) return 0;
    return sentences[index.clamp(0, sentences.length - 1).toInt()].start;
  }

  int paragraphOfSentence(int index) {
    if (sentences.isEmpty) return 0;
    return sentences[index.clamp(0, sentences.length - 1).toInt()].para;
  }

  int paragraphIndexAtOffset(int offset) => _paragraphIndexAtOffset(offset);

  /// 段落原文区间（含段尾换行）：UI 用它渲染句间空白，点击映射也走同一套偏移
  int paragraphCharStart(int index) {
    if (paragraphStarts.isEmpty) return 0;
    return paragraphStarts[index.clamp(0, paragraphStarts.length - 1).toInt()];
  }

  int paragraphCharEnd(int index) {
    if (paragraphStarts.isEmpty) return 0;
    final i = index.clamp(0, paragraphStarts.length - 1).toInt();
    return i + 1 < paragraphStarts.length ? paragraphStarts[i + 1] : fullText.length;
  }

  /// 章节定位改二分：千章书不再每帧线性扫
  int chapterIndexAt(int offset) {
    if (chapters.isEmpty) return -1;
    final para = _paragraphIndexAtOffset(offset);
    var lo = 0;
    var hi = chapters.length - 1;
    var best = -1;
    while (lo <= hi) {
      final mid = (lo + hi) ~/ 2;
      if (chapters[mid].start <= para) {
        best = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return best;
  }

  int chapterCharStart(int index) {
    if (chapters.isEmpty) return 0;
    return _paraOffset(chapters[index.clamp(0, chapters.length - 1).toInt()].start);
  }

  int chapterCharEnd(int index) {
    if (chapters.isEmpty) return fullText.length;
    return _paraOffset(chapters[index.clamp(0, chapters.length - 1).toInt()].end);
  }

  /// 章节 → 可朗读/可导出的句子区间（闭区间）
  (int, int) chapterSentenceRange(int index) {
    if (sentences.isEmpty) return (0, 0);
    final i = index.clamp(0, math.max(0, chapters.length - 1)).toInt();
    if (chapters.isEmpty) return (0, sentences.length - 1);
    final from = sentenceIndexAt(chapterCharStart(i));
    final endChar = chapterCharEnd(i);
    var to = endChar <= 0 ? sentences.length - 1 : sentenceIndexAt(math.max(0, endChar - 1));
    if (chapters.length > 1 && i == chapters.length - 1) to = sentences.length - 1;
    if (to < from) to = from;
    return (from, to.clamp(0, sentences.length - 1).toInt());
  }

  int chapterOfSentence(int index) {
    if (sentences.isEmpty) return -1;
    return chapterIndexAt(sentences[index.clamp(0, sentences.length - 1).toInt()].start);
  }

  int _paraOffset(int paraIndex) {
    if (paragraphStarts.isEmpty) return 0;
    if (paraIndex >= paragraphStarts.length) return fullText.length;
    return paragraphStarts[paraIndex];
  }

  int _paragraphIndexAtOffset(int offset) {
    if (paragraphStarts.isEmpty) return 0;
    var lo = 0;
    var hi = paragraphStarts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (paragraphStarts[mid] <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  Map<String, dynamic> toCacheJson() => {
        'v': BookCache.schema,
        'id': id,
        'title': title,
        'format': format,
        'path': path,
        'fingerprint': fingerprint,
        'sign': ruleSign,
        'rule': rule.toJson(),
        'text': fullText,
        'paras': paragraphStarts,
        'hints': chapterHints.map((e) => e.toJson()).toList(),
        'sent': sentences.map((e) => e.toCompact()).toList(),
      };
  static ParsedBook fromCacheJson(dynamic raw) {
    final m = asMap(raw);
    if (asInt(m['v']) != BookCache.schema) throw Exception('缓存版本不匹配');
    final text = asString(m['text']);
    if (text.isEmpty) throw Exception('缓存正文为空');
    final rawSentences = asList(m['sent']);
    final sentences = <Sentence>[];
    for (final item in rawSentences) {
      final s = Sentence.fromJson(item);
      final a = s.start.clamp(0, text.length).toInt();
      final b = s.end.clamp(a, text.length).toInt();
      sentences.add(s.withText(text.substring(a, b)));
    }
    final paras = asList(m['paras']).map((e) => asInt(e)).toList();
    final hints = asList(m['hints']).map((e) => ChapterHint.fromJson(e)).toList();
    final rule = SentenceRule.fromJson(m['rule']);
    return ParsedBook(
      id: asString(m['id']),
      title: asString(m['title'], '未命名'),
      format: asString(m['format'], 'txt'),
      fullText: text,
      sentences: sentences,
      paragraphStarts: paras,
      chapters: buildChapters(hints, paras, text.length),
      chapterHints: hints,
      rule: rule,
      ruleSign: asString(m['sign'], rule.signature),
      fingerprint: asString(m['fingerprint']),
      path: asString(m['path']),
      cached: true,
    );
  }

  /// 章节提示 → 段落区间（同一段落命中多个标题时保留层级更浅的）
  static List<ChapterRef> buildChapters(List<ChapterHint> hints, List<int> paras, int textLen) {
    if (hints.isEmpty || paras.isEmpty) return const <ChapterRef>[];
    final sorted = List<ChapterHint>.from(hints)..sort((a, b) => a.offset.compareTo(b.offset));
    final starts = <int>[];
    final titles = <String>[];
    final levels = <int>[];
    for (final h in sorted) {
      if (h.offset < 0 || h.offset >= textLen) continue;
      var lo = 0;
      var hi = paras.length - 1;
      while (lo < hi) {
        final mid = (lo + hi + 1) ~/ 2;
        if (paras[mid] <= h.offset) {
          lo = mid;
        } else {
          hi = mid - 1;
        }
      }
      if (starts.isNotEmpty && starts.last == lo) {
        if (levels.last > h.level) {
          titles[titles.length - 1] = h.title;
          levels[levels.length - 1] = h.level;
        }
        continue;
      }
      starts.add(lo);
      titles.add(h.title);
      levels.add(h.level.clamp(1, 6).toInt());
    }
    if (starts.isEmpty) return const <ChapterRef>[];
    // 层级归一化：只有「章」的纯章回体不能因为最小层级是 2 就整体挂在空节点下，
    // 统一把最外层压到 1，保证大纲永远有根。
    var minLevel = 99;
    for (final l in levels) {
      if (l < minLevel) minLevel = l;
    }
    final out = <ChapterRef>[];
    for (var i = 0; i < starts.length; i++) {
      out.add(ChapterRef(
        title: titles[i],
        start: starts[i],
        end: i + 1 < starts.length ? starts[i + 1] : paras.length,
        level: (levels[i] - minLevel + 1).clamp(1, 6).toInt(),
      ));
    }
    return out;
  }
}

// ────────────────────────────── 编码识别 ──────────────────────────────
String decodeBytes(Uint8List bytes) {
  if (bytes.isEmpty) return '';
  try {
    return _stripBom(utf8.decode(bytes));
  } catch (_) {}
  if (bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
    try {
      return utf8.decode(bytes.sublist(3));
    } catch (_) {}
  }
  if (bytes.length >= 2) {
    if (bytes[0] == 0xFF && bytes[1] == 0xFE) return _decodeUtf16Bytes(bytes, 2, true);
    if (bytes[0] == 0xFE && bytes[1] == 0xFF) return _decodeUtf16Bytes(bytes, 2, false);
  }
  // 无 BOM 的 UTF-16：看奇偶位的 0x00 分布
  if (bytes.length > 16) {
    var evenZero = 0;
    var oddZero = 0;
    for (var i = 0; i < math.min(64, bytes.length); i++) {
      if (bytes[i] == 0) {
        if (i.isEven) {
          evenZero++;
        } else {
          oddZero++;
        }
      }
    }
    if (oddZero > 12 && evenZero < 4) return _decodeUtf16Bytes(bytes, 0, true);
    if (evenZero > 12 && oddZero < 4) return _decodeUtf16Bytes(bytes, 0, false);
  }
  try {
    return gbk.decode(bytes);
  } catch (_) {}
  try {
    return latin1.decode(bytes);
  } catch (_) {}
  return utf8.decode(bytes, allowMalformed: true);
}

String _stripBom(String s) => s.startsWith('\uFEFF') ? s.substring(1) : s;

String _decodeUtf16Bytes(Uint8List bytes, int offset, bool littleEndian) {
  final codes = <int>[];
  for (var i = offset; i + 1 < bytes.length; i += 2) {
    final unit = littleEndian ? (bytes[i] | (bytes[i + 1] << 8)) : ((bytes[i] << 8) | bytes[i + 1]);
    if (unit == 0 && i > 8) continue;
    codes.add(unit);
  }
  final buf = StringBuffer();
  for (var i = 0; i < codes.length; i++) {
    final unit = codes[i];
    if (unit >= 0xD800 && unit <= 0xDBFF && i + 1 < codes.length) {
      final low = codes[i + 1];
      if (low >= 0xDC00 && low <= 0xDFFF) {
        buf.writeCharCode(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00));
        i++;
        continue;
      }
    }
    buf.writeCharCode(unit);
  }
  return _stripBom(buf.toString());
}

// ────────────────────────────── 断句 ──────────────────────────────
List<Sentence> splitSentences(String text, List<int> paragraphStarts, SentenceRule rule) {
  final out = <Sentence>[];
  // 旧版默认终止符不含英文句号：静默迁移一次；用户自定义过的规则不动
  var terminators = rule.terminators;
  if (terminators == '。！？!?；;…') terminators = SentenceRule.defaultTerminators;
  final closers = rule.closers;
  final softBreaks = '，,、：: ';
  final minLen = rule.minLen;
  final maxLen = math.max(rule.maxLen, 20);
  int paraOf(int offset) {
    if (paragraphStarts.isEmpty) return 0;
    var lo = 0;
    var hi = paragraphStarts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (paragraphStarts[mid] <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  var start = -1;
  var i = 0;
  var lastPara = 0;
  void emit(int a, int b) {
    final s = _trimLeft(text, a, b);
    final e = _trimRight(text, a, b);
    if (e <= s) return;
    final para = math.max(paraOf(s), lastPara);
    lastPara = para;
    out.add(Sentence(start: s, end: e, para: para, text: text.substring(s, e)));
  }

  bool isDigit(String c) {
    final u = c.codeUnitAt(0);
    return u >= 0x30 && u <= 0x39;
  }

  bool isAlpha(String c) {
    final u = c.codeUnitAt(0);
    return (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A);
  }

  const abbrevs = <String>{
    'mr', 'mrs', 'ms', 'dr', 'prof', 'sr', 'jr', 'st', 'vs', 'etc', 'eg', 'ie',
    'inc', 'ltd', 'co', 'corp', 'dept', 'univ', 'approx', 'fig', 'no', 'vol',
    'pp', 'ed', 'trans', 'rev', 'gen', 'capt', 'lt', 'sgt',
  };
  // 英文句号保护：小数 3.14 / URL example.com / 缩写 Mr. / 单字母 initials J. R. R.
  bool periodBreaks(int idx) {
    if (idx + 1 < text.length) {
      final n = text[idx + 1];
      if (isDigit(n)) return false;
      if (!_isWhitespace(n) &&
          !closers.contains(n) &&
          n != '"' &&
          n != '\'' &&
          !terminators.contains(n)) {
        return false;
      }
    }
    var k = idx - 1;
    final sb = StringBuffer();
    while (k >= 0 && sb.length < 8) {
      final c = text[k];
      if (isAlpha(c)) {
        sb.write(c);
        k--;
      } else {
        break;
      }
    }
    final word = sb.toString().split('').reversed.join().toLowerCase();
    if (word.length == 1) return false;
    if (abbrevs.contains(word)) return false;
    return true;
  }

  while (i < text.length) {
    // 代理对（emoji / CJK 扩展字）整体前进，绝不从中间切开
    final unit = text.codeUnitAt(i);
    if (unit >= 0xD800 && unit <= 0xDBFF && i + 1 < text.length) {
      final low = text.codeUnitAt(i + 1);
      if (low >= 0xDC00 && low <= 0xDFFF) {
        if (start < 0) start = i;
        i += 2;
        continue;
      }
    }
    final ch = text[i];
    // 段落硬换行才是句子边界；普通空格/Tab 不再把英文切成单词
    if (ch == '\n' || ch == '\r') {
      if (start >= 0) {
        emit(start, i);
        start = -1;
      }
      i++;
      continue;
    }
    if (_isWhitespace(ch)) {
      i++;
      continue;
    }
    if (start < 0) start = i;
    if (terminators.contains(ch)) {
      if (ch == '.' && !periodBreaks(i)) {
        i++;
        continue;
      }
      var e = i + 1;
      // 收尾符不吞 whitespace：否则 "He said. \"Hello\"" 的开头引号会被粘到上一句
      while (e < text.length &&
          !_isWhitespace(text[e]) &&
          (terminators.contains(text[e]) || closers.contains(text[e]) || text[e] == '"' || text[e] == '\'')) {
        e++;
      }
      if (rule.mergeShort && e - start < minLen) {
        i = e;
        continue;
      }
      emit(start, e);
      start = -1;
      i = e;
      continue;
    }
    if (i - start >= maxLen) {
      final floor = start + maxLen ~/ 3;
      var cut = -1;
      for (var k = i; k > floor; k--) {
        if (softBreaks.contains(text[k])) {
          cut = k + 1;
          break;
        }
      }
      if (cut > start && cut < text.length) {
        final cu = text.codeUnitAt(cut);
        if (cu >= 0xDC00 && cu <= 0xDFFF) cut--; // 切点落在低代理项上，回退一格
      }
      if (cut > start) {
        emit(start, cut);
        start = -1;
        i = cut;
        continue;
      }
      emit(start, i);
      start = -1;
      continue;
    }
    i++;
  }
  if (start >= 0) emit(start, text.length);
  return out;
}

bool _isWhitespace(String ch) {
  final code = ch.codeUnitAt(0);
  return code == 0x20 || code == 0x09 || code == 0x0A || code == 0x0D || code == 0x3000 || code == 0xA0;
}

int _trimLeft(String text, int a, int b) {
  var s = a;
  while (s < b && _isWhitespace(text[s])) {
    s++;
  }
  return s;
}

int _trimRight(String text, int a, int b) {
  var e = b;
  while (e > a && _isWhitespace(text[e - 1])) {
    e--;
  }
  return e;
}

// ────────────────────────────── 标题识别 ──────────────────────────────
class HeadingHit {
  final String title;
  final int level;
  const HeadingHit(this.title, this.level);
}

const String _num = r'[一二三四五六七八九十百千零〇两0-9]';
// 标题允许三种写法：留空、空格/冒号分隔、或标题紧贴编号（"第一章起点"）
const String _tail = r'(?:$|[\s\u3000：:、.．][^\r\n]{0,35}|[^\r\n，。！？；,：:里中内的是]{1,10})';
final RegExp _reVolume = RegExp('^(正文[\\s\\u3000]*)?第[\\s\\u3000]*$_num+[\\s\\u3000]*[卷部篇集册分]$_tail');
final RegExp _reChapter = RegExp('^(正文[\\s\\u3000]*)?第[\\s\\u3000]*$_num+[\\s\\u3000]*[章回]$_tail');
final RegExp _reSection = RegExp('^(正文[\\s\\u3000]*)?第[\\s\\u3000]*$_num+[\\s\\u3000]*[节幕]$_tail');
final RegExp _reChapterWord = RegExp(r'^(chapter|part)\s+[0-9ivxlcdm]+\s*[：:.\-—]?\s*[^\r\n]{0,35}$', caseSensitive: false);
final RegExp _reSpecial = RegExp(
  r'^(序章|序言|楔子|引子|前言|后记|尾声|终章|大结局|番外(?:[一二三四五六七八九十0-9]+|[\s\u3000]+[^\r\n]{0,20})?|附录(?:[一二三四五六七八九十0-9]+|[\s\u3000]+[^\r\n]{0,20})?|作者的话|内容简介|简介)$',
);
final RegExp _reMdHeading = RegExp(r'^(#{1,6})[\s\u3000]*(.+)$');

HeadingHit? detectHeading(String rawLine, {bool markdown = false}) {
  final line = rawLine.trim();
  if (line.isEmpty || line.length > 60) return null;
  if (markdown) {
    final m = _reMdHeading.firstMatch(line);
    if (m != null) {
      final title = _stripInlineMarkdown(m.group(2) ?? '').trim();
      if (title.isEmpty) return null;
      // MD 的 # ~ ###### 六档全部保留，大纲按 6 级缩进
      return HeadingHit(title, m.group(1)!.length.clamp(1, 6).toInt());
    }
  }
  final plain = _stripInlineMarkdown(line).trim();
  if (plain.isEmpty) return null;
  // 句子中间带句末标点的，一律按正文处理，避免把正文首行误判成章节
  if (RegExp(r'[。！？!?]').hasMatch(plain) && !_reSpecial.hasMatch(plain)) return null;
  if (_reVolume.hasMatch(plain)) return HeadingHit(plain, 1);
  if (_reChapter.hasMatch(plain)) return HeadingHit(plain, 2);
  if (_reSection.hasMatch(plain)) return HeadingHit(plain, 3);
  if (_reChapterWord.hasMatch(plain)) return HeadingHit(plain, 2);
  if (_reSpecial.hasMatch(plain)) return HeadingHit(plain, 2);
  return null;
}

bool _endsWithTerminator(String line) {
  if (line.isEmpty) return false;
  const tail = '。！？!?；;…，,、：:';
  return tail.contains(line[line.length - 1]);
}

String _stripInlineMarkdown(String text) {
  var s = text;
  s = s.replaceAll(RegExp(r'^\s{0,3}>\s?'), '');
  s = s.replaceAll(RegExp(r'^\s{0,3}[-*+]\s+'), '');
  s = s.replaceAll(RegExp(r'^\s{0,3}\d+[.)]\s+'), '');
  s = s.replaceAll(RegExp(r'!\[[^\]]*\]\([^)]*\)'), '');
  s = s.replaceAll(RegExp(r'\[([^\]]*)\]\([^)]*\)'), r'$1');
  s = s.replaceAll(RegExp(r'`+'), '');
  s = s.replaceAll(RegExp(r'<[^>]+>'), '');
  s = s.replaceAll(RegExp(r'\*\*|__|~~'), '');
  return s.trim();
}

// ────────────────────────────── 文本解析（TXT / MD） ──────────────────────────────
class TextParseResult {
  final String text;
  final List<int> paragraphStarts;
  final List<ChapterHint> hints;
  TextParseResult(this.text, this.paragraphStarts, this.hints);
}

TextParseResult parsePlainText(String raw, SentenceRule rule, {required bool markdown}) {
  final buf = StringBuffer();
  final starts = <int>[];
  final hints = <ChapterHint>[];
  void addParagraph(String text) {
    final t = text.trim();
    if (t.isEmpty) return;
    if (starts.isNotEmpty) buf.write('\n');
    starts.add(buf.length);
    buf.write(t);
  }

  final lines = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
  final pending = StringBuffer();
  var inCode = false;
  var inFront = false;
  var frontDone = !markdown;
  void flushPending() {
    if (pending.isEmpty) return;
    addParagraph(pending.toString());
    pending.clear();
  }

  for (var i = 0; i < lines.length; i++) {
    final rawLine = lines[i];
    final line = rawLine.trim();
    // YAML front matter：首个非空行是 --- 就一直跳到下一个 ---
    if (!frontDone) {
      if (line.isEmpty) continue;
      if (line == '---') {
        inFront = true;
        frontDone = true;
        continue;
      }
      frontDone = true;
    }
    if (inFront) {
      if (line == '---') inFront = false;
      continue;
    }
    if (markdown && line.startsWith('```')) {
      inCode = !inCode;
      continue;
    }
    if (inCode) continue;
    if (line.isEmpty) {
      flushPending();
      continue;
    }
    // setext 标题：文字 + ===/--- 下划线
    if (markdown && i + 1 < lines.length) {
      final next = lines[i + 1].trim();
      if (next.length >= 2 && RegExp(r'^[=\-]{2,}$').hasMatch(next) && !_isMarkdownBlockStart(rawLine)) {
        flushPending();
        final title = _stripInlineMarkdown(line);
        if (title.isNotEmpty) {
          addParagraph(title);
          hints.add(ChapterHint(title: title, level: next.startsWith('=') ? 1 : 2, offset: starts.last));
        }
        i++;
        continue;
      }
    }
    final hit = detectHeading(rawLine, markdown: markdown);
    if (hit != null) {
      flushPending();
      addParagraph(hit.title);
      hints.add(ChapterHint(title: hit.title, level: hit.level, offset: starts.last));
      continue;
    }
    // 表格分隔线
    if (line.startsWith('|') && RegExp(r'^\|[\s:\-|]+\|?$').hasMatch(line)) continue;
    final cleaned = markdown ? _stripInlineMarkdown(line) : line;
    if (cleaned.isEmpty) continue;
    if (pending.isEmpty) {
      pending.write(cleaned);
      continue;
    }
    final prev = pending.toString();
    final isBlockStart = markdown && _isMarkdownBlockStart(rawLine);
    // 没有终止符且两行都不算短 → 认为是同一个段落的硬换行，接上
    final bool continued = markdown
        ? (!isBlockStart && !_endsWithTerminator(prev))
        : (!_endsWithTerminator(prev) && prev.length > 12 && cleaned.length > 8);
    if (continued) {
      pending.write(_joinText(prev, cleaned));
    } else {
      flushPending();
      pending.write(cleaned);
    }
  }
  flushPending();
  return TextParseResult(buf.toString(), starts, hints);
}

bool _isMarkdownBlockStart(String rawLine) {
  final t = rawLine.trimLeft();
  if (t.startsWith('- ') || t.startsWith('* ') || t.startsWith('+ ')) return true;
  if (t.startsWith('>') || t.startsWith('|') || t.startsWith('#')) return true;
  return RegExp(r'^\d+[.)]\s').hasMatch(t);
}

String _joinText(String prev, String next) {
  if (prev.isEmpty) return next;
  final last = prev.codeUnitAt(prev.length - 1);
  final first = next.codeUnitAt(0);
  final asciiLast = last >= 0x30 && last <= 0x7A && last != 0x5F;
  final asciiFirst = first >= 0x30 && first <= 0x7A && first != 0x5F;
  if (asciiLast && asciiFirst) return '$prev $next';
  return '$prev$next';
}

// ────────────────────────────── EPUB ──────────────────────────────
class _XhtmlExtractor {
  final StringBuffer _full = StringBuffer();
  final StringBuffer _cur = StringBuffer();
  final int baseOffset;
  final List<int> paraStarts = [];
  final List<ChapterHint> headings = [];
  final Map<String, int> anchors = {};
  int _headingLevel = 0;
  bool _lastWasHeading = false;
  _XhtmlExtractor(this.baseOffset);
  int get offsetNow => baseOffset + _full.length + _cur.length;
  void _flush() {
    final text = _cur.toString().trim();
    _cur.clear();
    if (text.isEmpty) {
      _lastWasHeading = false;
      _headingLevel = 0;
      return;
    }
    final start = baseOffset + _full.length;
    paraStarts.add(start);
    _full.write(text);
    _full.write('\n');
    if (_lastWasHeading) {
      headings.add(ChapterHint(title: text, level: _headingLevel.clamp(1, 6).toInt(), offset: start));
    }
    _lastWasHeading = false;
    _headingLevel = 0;
  }

  void walk(xml.XmlNode node) {
    // XmlDocument 不是 XmlElement，直接 return 会让整本 EPUB 变成空书
    if (node is xml.XmlDocument) {
      for (final child in node.children) {
        walk(child);
      }
      return;
    }
    if (node is xml.XmlText) {
      final raw = node.value;
      if (raw.isEmpty) return;
      _cur.write(raw.replaceAll(RegExp(r'[\r\n\t]+'), ' '));
      return;
    }
    if (node is! xml.XmlElement) return;
    final tag = node.name.local.toLowerCase();
    if (tag == 'script' || tag == 'style') return;
    // 目录锚点：给每个带 id 的元素打点
    final id = node.getAttribute('id');
    if (id != null && id.isNotEmpty) {
      anchors.putIfAbsent(id, () => offsetNow);
    }
    final headingMatch = RegExp(r'^h([1-6])$').firstMatch(tag);
    if (headingMatch != null) {
      _flush();
      _headingLevel = int.tryParse(headingMatch.group(1) ?? '2') ?? 2;
      _lastWasHeading = true;
      for (final child in node.children) {
        walk(child);
      }
      _flush();
      return;
    }
    if (tag == 'br') {
      _flush();
      return;
    }
    const blockTags = {
      'p', 'div', 'li', 'section', 'article', 'blockquote', 'tr', 'td', 'dd', 'dt', 'title', 'hgroup'
    };
    if (blockTags.contains(tag)) {
      _flush();
      for (final child in node.children) {
        walk(child);
      }
      _flush();
      return;
    }
    for (final child in node.children) {
      walk(child);
    }
  }

  String get text {
    _flush();
    return _full.toString();
  }
}

class _TocEntry {
  final String title;
  final String href; // 'chapter.xhtml#sec1' 或 'chapter.xhtml'
  final int level;
  const _TocEntry(this.title, this.href, this.level);
}

class _EpubParser {
  final Archive archive;
  final Map<String, String> manifestHref = {}; // id -> 已解析路径
  final Map<String, Map<String, dynamic>> manifestAttrs = {};
  final List<String> spine = [];
  final List<_TocEntry> toc = [];
  final Map<String, int> anchorOffsets = {}; // 'path#frag' -> 全局偏移
  final Map<String, int> fileBase = {}; // path -> 全局偏移
  final List<String> warnings = [];
  String opfDir = '';
  _EpubParser(Uint8List bytes) : archive = ZipDecoder().decodeBytes(bytes, verify: false);
  ArchiveFile? _find(String path) {
    for (final f in archive.files) {
      if (f.name.toLowerCase() == path.toLowerCase()) return f;
    }
    return null;
  }

  bool _isAudioPath(String href) {
    final lower = href.toLowerCase();
    return lower.endsWith('.mp3') ||
        lower.endsWith('.m4a') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.ogg') ||
        lower.endsWith('.flac');
  }

  String _resolve(String dir, String href) {
    final h = href.split('#').first.trim();
    String decoded;
    try {
      decoded = Uri.decodeFull(h);
    } catch (_) {
      decoded = h; //  malformed % 序列不能拖垮整本书
    }
    final joined = p.url.join(dir, decoded);
    final normalized = p.url.normalize(joined);
    return normalized.startsWith('/') ? normalized.substring(1) : normalized;
  }

  /// 标准做法：先读 META-INF/container.xml 的 rootfile，避免包里多个 .opf 时选错
  String? _opfFromContainer() {
    final f = _find('META-INF/container.xml');
    if (f == null) return null;
    try {
      final doc = xml.XmlDocument.parse(decodeBytes(f.content));
      for (final e in doc.descendants.whereType<xml.XmlElement>()) {
        if (e.name.local != 'rootfile') continue;
        final full = (e.getAttribute('full-path') ?? '').trim();
        if (full.isEmpty) continue;
        final path = full.startsWith('/') ? full.substring(1) : full;
        final hit = _find(path);
        if (hit != null) return hit.name;
      }
    } catch (e) {
      warnings.add('container.xml 解析失败：$e');
    }
    return null;
  }

  ParsedBook parse(SentenceRule rule, String id, String title, String fingerprint, String path) {
    String? opfPath = _opfFromContainer();
    if (opfPath == null) {
      for (final file in archive.files) {
        if (file.isFile && file.name.toLowerCase().endsWith('.opf')) {
          opfPath = file.name;
          break;
        }
      }
      if (opfPath != null) warnings.add('未找到 container.xml，按第一个 .opf 兜底：$opfPath');
    }
    if (opfPath == null) throw Exception('EPUB 缺少 OPF 文件（不是有效的 EPUB）');
    opfDir = p.url.dirname(opfPath);
    final opfFile = _archiveFile(archive, opfPath);
    if (opfFile == null) throw Exception('OPF 读取失败');
    final root = xml.XmlDocument.parse(decodeBytes(opfFile.content)).rootElement;
    String? coverId;
    for (final meta in root.findAllElements('meta')) {
      if (meta.getAttribute('name') == 'cover') coverId = meta.getAttribute('content');
    }
    for (final item in root.findAllElements('item')) {
      final mid = item.getAttribute('id') ?? '';
      final href = item.getAttribute('href') ?? '';
      if (mid.isEmpty || href.isEmpty) continue;
      manifestHref[mid] = _resolve(opfDir, href);
      manifestAttrs[mid] = {
        'properties': item.getAttribute('properties') ?? '',
        'media-type': item.getAttribute('media-type') ?? '',
      };
      if (mid == coverId) {
        // 封面只记录，不参与朗读
      }
    }
    final spineNodes = root.findAllElements('itemref');
    for (final ref in spineNodes) {
      final idref = ref.getAttribute('idref');
      if (idref == null || idref.isEmpty) continue;
      final href = manifestHref[idref];
      if (href == null) continue;
      if (_isAudioPath(href)) continue;
      if (!spine.contains(href)) spine.add(href);
    }
    if (spine.isEmpty) throw Exception('EPUB spine 为空，无法定位正文');
    _readToc(root);
    final buffer = StringBuffer();
    final paraStarts = <int>[];
    final docHeadings = <ChapterHint>[];
    final tocTitlesByFile = <String, String>{};
    for (final entry in toc) {
      final path = entry.href.split('#').first;
      tocTitlesByFile.putIfAbsent(path, () => entry.title);
    }
    for (final path in spine) {
      final file = _find(path);
      if (file == null) continue;
      // 解压体积保护：异常/恶意章节文件不能把内存拖死（不影响 200MB 源文件上限）
      if (file.size > 64 * 1024 * 1024) {
        warnings.add('章节解压后过大（${formatFileSize(file.size)}），已跳过：$path');
        continue;
      }
      final base = buffer.length;
      fileBase[path] = base;
      final extractor = _XhtmlExtractor(base);
      final xhtml = decodeBytes(file.content);
      try {
        extractor.walk(xml.XmlDocument.parse(xhtml));
      } catch (e) {
        // 违例 XHTML 不能拖垮整本书：清洗 + 转义后再兜底一次
        warnings.add('XHTML 解析失败，转纯文本兜底：$path :: $e');
        try {
          final plain = _escapeXml(_stripTags(xhtml));
          extractor.walk(xml.XmlDocument.parse('<body><p>$plain</p></body>'));
        } catch (e2) {
          warnings.add('兜底解析依旧失败，跳过该文件：$path :: $e2');
          continue;
        }
      }
      final textOut = extractor.text;
      for (final ps in extractor.paraStarts) {
        paraStarts.add(base + ps);
      }
      for (final h in extractor.headings) {
        docHeadings.add(ChapterHint(title: h.title, level: h.level, offset: h.offset));
      }
      for (final a in extractor.anchors.entries) {
        anchorOffsets.putIfAbsent('$path#${a.key}', () => a.value);
      }
      buffer.write(textOut);
      if (textOut.isNotEmpty && !textOut.endsWith('\n')) buffer.write('\n');
    }
    final text = buffer.toString();
    if (text.trim().isEmpty) throw Exception('EPUB 正文为空（可能全是图片）');
    final hints = _collectHints(docHeadings, tocTitlesByFile);
    final sentences = splitSentences(text, paraStarts, rule);
    return ParsedBook(
      id: id,
      title: title,
      format: 'epub',
      fullText: text,
      sentences: sentences,
      paragraphStarts: paraStarts,
      chapters: ParsedBook.buildChapters(hints, paraStarts, text.length),
      chapterHints: hints,
      rule: rule,
      ruleSign: rule.signature,
      fingerprint: fingerprint,
      path: path,
      warnings: warnings,
    );
  }

  /// 本文档标题 > 目录 > 每个 XHTML 一刀，保证大纲不会空
  List<ChapterHint> _collectHints(List<ChapterHint> docHeadings, Map<String, String> tocTitlesByFile) {
    final result = <ChapterHint>[];
    if (toc.isNotEmpty) {
      for (final entry in toc) {
        final path = entry.href.split('#').first;
        final frag = entry.href.contains('#') ? entry.href.split('#').last : '';
        var offset = -1;
        if (frag.isNotEmpty) offset = anchorOffsets['$path#$frag'] ?? -1;
        if (offset < 0) offset = anchorOffsets[path] ?? fileBase[path] ?? -1;
        if (offset < 0) continue;
        result.add(ChapterHint(title: entry.title, level: entry.level.clamp(1, 6).toInt(), offset: offset));
      }
    }
    if (result.length < 2 && docHeadings.length >= 2) {
      result
        ..clear()
        ..addAll(docHeadings);
    }
    if (result.isEmpty) {
      for (final path in spine) {
        final base = fileBase[path];
        if (base == null) continue;
        final title = tocTitlesByFile[path] ?? p.url.basenameWithoutExtension(path);
        result.add(ChapterHint(title: title, level: 2, offset: base));
      }
    }
    return result;
  }

  void _readToc(xml.XmlElement root) {
    String? navPath;
    String? ncxPath;
    for (final entry in manifestAttrs.entries) {
      final attrs = entry.value;
      if (asString(attrs['properties']).contains('nav')) navPath = manifestHref[entry.key];
      if (asString(attrs['media-type']).contains('ncx')) ncxPath = manifestHref[entry.key];
    }
    if (navPath != null) _parseNav(navPath);
    if (toc.isEmpty && ncxPath != null) _parseNcx(ncxPath);
  }

  void _parseNav(String path) {
    final file = _find(path);
    if (file == null) return;
    xml.XmlElement? tocNav;
    try {
      final doc = xml.XmlDocument.parse(decodeBytes(file.content));
      for (final nav in doc.findAllElements('nav')) {
        final isToc = nav.attributes.any((a) =>
            a.name.local == 'type' && a.value.toLowerCase().split(RegExp(r'\s+')).contains('toc'));
        if (isToc) {
          tocNav = nav;
          break;
        }
      }
    } catch (e) {
      warnings.add('导航目录解析失败：$e');
      return;
    }
    if (tocNav == null) return;
    final dir = p.url.dirname(path);
    for (final listChild in tocNav.children) {
      // 从 0 起算：遇到 ol/ul 才 +1，顶层列表即第 1 级
      if (listChild is xml.XmlElement && _walkNav(listChild, dir, 0)) break;
    }
  }

  /// 修复：旧版递归时 level 原样传递，多层目录全被拍成一级。
  /// 现在每进入一层 ol/ul 深度 +1，a 按当前深度记录。
  bool _walkNav(xml.XmlElement element, String dir, int level) {
    final tag = element.name.local.toLowerCase();
    if (tag == 'a') {
      final href = element.getAttribute('href');
      final title = element.innerText.trim();
      if (href != null && title.isNotEmpty) {
        final resolved = _resolve(dir, href);
        final full = href.contains('#') ? '$resolved#${href.split('#').last}' : resolved;
        toc.add(_TocEntry(title, full, level.clamp(1, 6).toInt()));
      }
      return false;
    }
    final nextLevel = (tag == 'ol' || tag == 'ul') ? level + 1 : level;
    for (final child in element.children) {
      if (child is xml.XmlElement) {
        if (_walkNav(child, dir, nextLevel)) return true;
      }
    }
    return false;
  }

  void _parseNcx(String path) {
    final file = _find(path);
    if (file == null) return;
    try {
      final doc = xml.XmlDocument.parse(decodeBytes(file.content));
      final dir = p.url.dirname(path);
      final navMaps = doc.descendants
          .whereType<xml.XmlElement>()
          .where((e) => e.name.local == 'navMap')
          .toList();
      if (navMaps.isEmpty) {
        // 兜底：没有 navMap 就按文档顺序拍平
        for (final np in doc.descendants.whereType<xml.XmlElement>().where((e) => e.name.local == 'navPoint')) {
          _addNcxEntry(np, dir, 1);
        }
        return;
      }
      for (final navMap in navMaps) {
        for (final np in navMap.children.whereType<xml.XmlElement>().where((e) => e.name.local == 'navPoint')) {
          _walkNcx(np, dir, 1);
        }
      }
    } catch (e) {
      warnings.add('NCX 解析失败：$e');
    }
  }

  /// 修复：旧版 findAllElements('navPoint') 把嵌套拍平、全部记 level 2。
  /// 现在递归遍历，子 navPoint 深度 +1，保留卷/章/节层级。
  void _walkNcx(xml.XmlElement np, String dir, int level) {
    _addNcxEntry(np, dir, level);
    for (final child in np.children.whereType<xml.XmlElement>().where((e) => e.name.local == 'navPoint')) {
      _walkNcx(child, dir, level + 1);
    }
  }

  void _addNcxEntry(xml.XmlElement np, String dir, int level) {
    final texts = np.children.whereType<xml.XmlElement>().where((e) => e.name.local == 'text');
    final contents = np.children.whereType<xml.XmlElement>().where((e) => e.name.local == 'content');
    if (texts.isEmpty || contents.isEmpty) return;
    final label = texts.first.innerText.trim();
    final src = contents.first.getAttribute('src');
    if (label.isEmpty || src == null) return;
    final resolved = _resolve(dir, src);
    final full = src.contains('#') ? '$resolved#${src.split('#').last}' : resolved;
    toc.add(_TocEntry(label, full, level.clamp(1, 6).toInt()));
  }
}

String _escapeXml(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

String _stripTags(String xhtml) {
  var s = xhtml
      .replaceAll(RegExp(r'<(script|style)[\s\S]*?</\1>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'</(p|div|h[1-6]|li|tr|blockquote|section)>', caseSensitive: false), '\n\n')
      .replaceAll(RegExp(r'<[^>]+>'), ' ');
  s = s
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&');
  return s;
}

/// OOXML 的属性都带 w: 前缀，xml 包的 getAttribute('val') 取不到，必须按 localName 找
String _localAttr(xml.XmlElement e, String local) {
  for (final a in e.attributes) {
    if (a.name.local == local) return a.value;
  }
  return '';
}

ArchiveFile? _archiveFile(Archive archive, String name) {
  for (final f in archive.files) {
    if (f.name == name) return f;
  }
  return null;
}

// ────────────────────────────── DOCX ──────────────────────────────
class _DocxParser {
  ParsedBook parse(Uint8List bytes, SentenceRule rule, String id, String title, String fingerprint, String path) {
    final archive = ZipDecoder().decodeBytes(bytes, verify: false);
    final file = _archiveFile(archive, 'word/document.xml');
    if (file == null) throw Exception('DOCX 缺少 word/document.xml');
    // 解压体积保护：高压缩比的异常文档不能把内存拖死
    if (file.size > 96 * 1024 * 1024) {
      throw Exception('DOCX 正文解压后 ${formatFileSize(file.size)}，过大无法解析，请先拆分文档');
    }
    final doc = xml.XmlDocument.parse(decodeBytes(file.content));
    final buf = StringBuffer();
    final paraStarts = <int>[];
    final hints = <ChapterHint>[];
    // w:p 的限定名是 "w:p"，findAllElements('p') 永远匹配不到，必须按 localName 过滤
    for (final para in doc.descendants.whereType<xml.XmlElement>().where((e) => e.name.local == 'p')) {
      final sb = StringBuffer();
      var styleLevel = 0;
      for (final child in para.descendants.whereType<xml.XmlElement>()) {
        switch (child.name.local) {
          case 't':
            sb.write(child.innerText);
            break;
          case 'br':
            sb.write('\n');
            break;
          case 'pStyle':
            final v = _localAttr(child, 'val');
            final m = RegExp(r'(?:Heading|标题)\s*(\d)', caseSensitive: false).firstMatch(v);
            if (m != null) styleLevel = int.tryParse(m.group(1) ?? '') ?? 0;
            break;
          case 'outlineLvl':
            final v = asInt(_localAttr(child, 'val'), 9);
            if (v < 9) styleLevel = v + 1;
            break;
        }
      }
      final t = sb.toString().trim();
      if (t.isEmpty) continue;
      if (buf.isNotEmpty) buf.write('\n');
      paraStarts.add(buf.length);
      buf.write(t);
      final hit = styleLevel > 0 ? HeadingHit(t, styleLevel.clamp(1, 6).toInt()) : detectHeading(t);
      if (hit != null) {
        hints.add(ChapterHint(title: hit.title, level: hit.level, offset: paraStarts.last));
      }
    }
    final text = buf.toString();
    return ParsedBook(
      id: id,
      title: title,
      format: 'docx',
      fullText: text,
      sentences: splitSentences(text, paraStarts, rule),
      paragraphStarts: paraStarts,
      chapters: ParsedBook.buildChapters(hints, paraStarts, text.length),
      chapterHints: hints,
      rule: rule,
      ruleSign: rule.signature,
      fingerprint: fingerprint,
      path: path,
    );
  }
}

// ────────────────────────────── 缓存 ──────────────────────────────
class BookCache {
  /// schema 3：断句规则（英文句号/空格不切词）与目录层级修复后，旧缓存一律失效
  static const int schema = 3;
  static const int maxBooks = 6;
  static const int maxTotalBytes = 120 * 1024 * 1024;
  static File fileOf(String id) => File(p.join(AppPaths.cacheBooks.path, '$id.json'));
  static List<Map<String, dynamic>> readIndex() {
    try {
      final f = AppPaths.cacheIndex;
      if (!f.existsSync()) return <Map<String, dynamic>>[];
      return asList(jsonDecode(f.readAsStringSync())).map((e) => asMap(e)).toList();
    } catch (_) {
      return <Map<String, dynamic>>[];
    }
  }

  static int totalBytes() {
    try {
      var total = 0;
      for (final f in AppPaths.cacheBooks.listSync().whereType<File>()) {
        if (f.path.endsWith('.json')) total += f.lengthSync();
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// 版本 + 断句规则 + 文件指纹三者一致才算有效缓存
  static bool isFresh(String id, String ruleSign, String fingerprint) {
    try {
      final f = fileOf(id);
      if (!f.existsSync()) return false;
      final raf = f.openSync(mode: FileMode.read);
      try {
        final head = raf.readSync(math.min(8192, f.lengthSync()));
        final text = utf8.decode(head, allowMalformed: true);
        if (!text.contains('"v":$schema')) return false;
        if (!text.contains('"sign":"${_esc(ruleSign)}"')) return false;
        if (fingerprint.isNotEmpty && !text.contains('"fingerprint":"$fingerprint"')) return false;
        return true;
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      return false;
    }
  }

  static String _esc(String s) => s.replaceAll('\\', '\\\\').replaceAll('"', '\\"');

  static Future<ParsedBook?> load(String id) async {
    final f = fileOf(id);
    if (!f.existsSync()) return null;
    try {
      return await Isolate.run(() {
        final text = f.readAsStringSync();
        return ParsedBook.fromCacheJson(jsonDecode(text));
      });
    } catch (e) {
      AppLogger.debug('缓存读取失败，删除后重新解析', '$id :: $e');
      try {
        f.deleteSync();
      } catch (_) {}
      return null;
    }
  }

  static Future<void> save(ParsedBook book) async {
    try {
      final target = fileOf(book.id);
      await Isolate.run(() {
        final json = jsonEncode(book.toCacheJson());
        target.writeAsStringSync(json, flush: true);
      });
      _writeIndex(book, target);
      _evict();
    } catch (e) {
      AppLogger.debug('缓存写入失败', '$e');
    }
  }

  static void _writeIndex(ParsedBook book, File target) {
    try {
      final index = readIndex();
      index.removeWhere((e) => asString(e['id']) == book.id);
      index.add({
        'id': book.id,
        'title': book.title,
        'format': book.format,
        'path': book.path,
        'bytes': target.lengthSync(),
        'chars': book.totalChars,
        'savedAt': DateTime.now().toIso8601String(),
      });
      AppPaths.cacheIndex.writeAsStringSync(jsonEncode(index), flush: true);
    } catch (_) {}
  }

  static void touch(String id) {
    try {
      final index = readIndex();
      for (final item in index) {
        if (asString(item['id']) == id) item['savedAt'] = DateTime.now().toIso8601String();
      }
      AppPaths.cacheIndex.writeAsStringSync(jsonEncode(index), flush: true);
    } catch (_) {}
  }

  static void _evict() {
    try {
      final index = readIndex();
      index.sort((a, b) => asString(a['savedAt']).compareTo(asString(b['savedAt'])));
      var total = totalBytes();
      while ((index.length > maxBooks || total > maxTotalBytes) && index.isNotEmpty) {
        final victim = index.removeAt(0);
        final f = fileOf(asString(victim['id']));
        try {
          if (f.existsSync()) {
            total -= f.lengthSync();
            f.deleteSync();
          }
        } catch (_) {}
      }
      AppPaths.cacheIndex.writeAsStringSync(jsonEncode(index), flush: true);
    } catch (_) {}
  }

  static int clear() {
    var removed = 0;
    try {
      for (final f in AppPaths.cacheBooks.listSync().whereType<File>()) {
        if (f.path.endsWith('.json')) {
          try {
            f.deleteSync();
            removed++;
          } catch (_) {}
        }
      }
      final idx = AppPaths.cacheIndex;
      if (idx.existsSync()) {
        try {
          idx.deleteSync();
        } catch (_) {}
      }
    } catch (e) {
      AppLogger.error('清理缓存失败', e);
    }
    return removed;
  }
}

// ────────────────────────────── 解析入口 ──────────────────────────────
class BookParser {
  /// 直接读取真实路径的源文件，绝不复制图书本体；
  /// 本地只存「解析缓存 JSON」（全文 + 句子区间 + 章节提示），可随时清理。
  static Future<ParsedBook> parseFile(String path, SentenceRule rule) async {
    final id = BookId.ofPath(path);
    final file = File(path);
    if (!file.existsSync()) throw Exception('文件不存在：$path');
    final size = file.lengthSync();
    // 整本读进内存解析：超过 200MB 直接拒绝，避免绿色版在小内存机器上被一个大文件拖死
    if (size > 200 * 1024 * 1024) {
      throw Exception('文件 ${formatFileSize(size)} 超过 200MB，请先拆分或转成 EPUB');
    }
    final fingerprint = BookFingerprint.ofFile(path, size);
    final watch = Stopwatch()..start();
    if (BookCache.isFresh(id, rule.signature, fingerprint)) {
      final cached = await BookCache.load(id);
      if (cached != null) {
        BookCache.touch(id);
        AppLogger.info('命中解析缓存 ${cached.title}（${cached.sentences.length} 句 / ${formatFileSize(size)}）');
        return cached;
      }
    }
    final title = _titleOf(path);
    final book = await Isolate.run(() => _parseFileSync(path, rule, fingerprint, id, title));
    // isolate 里攒的警告回到主 isolate 再写日志，排查 EPUB 兜底时能看到
    for (final w in book.warnings) {
      AppLogger.debug('解析提示[${book.format}]', w);
    }
    watch.stop();
    AppLogger.info(
      '解析完成 ${book.title} · ${book.format} · ${book.totalChars} 字 / '
      '${book.sentences.length} 句 / ${book.chapters.length} 章 · ${watch.elapsedMilliseconds}ms',
    );
    await BookCache.save(book);
    return book;
  }

  static ParsedBook parseText(String text, SentenceRule rule, {String title = '剪贴板内容'}) {
    final result = parsePlainText(text, rule, markdown: false);
    return ParsedBook(
      id: BookId.ofText(text),
      title: title,
      format: 'clip',
      fullText: result.text,
      sentences: splitSentences(result.text, result.paragraphStarts, rule),
      paragraphStarts: result.paragraphStarts,
      chapters: ParsedBook.buildChapters(result.hints, result.paragraphStarts, result.text.length),
      chapterHints: result.hints,
      rule: rule,
      ruleSign: rule.signature,
      fingerprint: BookFingerprint.ofText(text),
      ephemeral: true,
    );
  }

  /// 只重新断句，不重读源文件（章节提示原样保留）
  static ParsedBook resegment(ParsedBook book, SentenceRule rule) {
    return ParsedBook(
      id: book.id,
      title: book.title,
      format: book.format,
      fullText: book.fullText,
      sentences: splitSentences(book.fullText, book.paragraphStarts, rule),
      paragraphStarts: book.paragraphStarts,
      chapters: book.chapters,
      chapterHints: book.chapterHints,
      rule: rule,
      ruleSign: rule.signature,
      fingerprint: book.fingerprint,
      path: book.path,
      ephemeral: book.ephemeral,
      warnings: book.warnings,
    );
  }

  static String _titleOf(String path) {
    final base = p.basenameWithoutExtension(path).trim();
    if (base.isEmpty) return '未命名';
    return base.replaceAll(RegExp(r'[_]+'), ' ').replaceAll(RegExp(r'\s{2,}'), ' ').trim();
  }

  static ParsedBook _parseFileSync(
    String path,
    SentenceRule rule,
    String fingerprint,
    String id,
    String title,
  ) {
    final ext = p.extension(path).toLowerCase();
    final bytes = File(path).readAsBytesSync();
    if (ext == '.epub') {
      return _EpubParser(bytes).parse(rule, id, title, fingerprint, path);
    }
    if (ext == '.docx') {
      return _DocxParser().parse(bytes, rule, id, title, fingerprint, path);
    }
    final markdown = ext == '.md' || ext == '.markdown';
    final text = decodeBytes(bytes);
    if (text.trim().isEmpty) throw Exception('文件内容为空');
    final result = parsePlainText(text, rule, markdown: markdown);
    return ParsedBook(
      id: id,
      title: title,
      format: markdown ? 'md' : 'txt',
      fullText: result.text,
      sentences: splitSentences(result.text, result.paragraphStarts, rule),
      paragraphStarts: result.paragraphStarts,
      chapters: ParsedBook.buildChapters(result.hints, result.paragraphStarts, result.text.length),
      chapterHints: result.hints,
      rule: rule,
      ruleSign: rule.signature,
      fingerprint: fingerprint,
      path: path,
    );
  }
}
