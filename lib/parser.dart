// ============================================================================
// parser.dart —— 多格式解析：编码探测 / TXT / Markdown / EPUB / 断句 / 缓存
// 所有重活都在 Isolate 中执行（decode、解压、切句）
// ============================================================================

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:archive/archive.dart';
import 'package:charset/charset.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'core.dart';

// ────────────────────────────── 数据模型 ──────────────────────────────

class DecodedText {
  final String text;
  final String encoding;
  DecodedText(this.text, this.encoding);
}

class ChapterRef {
  String title;
  int start;
  int end;
  int level;

  ChapterRef({required this.title, required this.start, this.end = 0, this.level = 1});

  factory ChapterRef.fromJson(dynamic raw) {
    final m = asMap(raw);
    return ChapterRef(
      title: asString(m['title'], '未命名章节'),
      start: asInt(m['start']),
      end: asInt(m['end']),
      level: asInt(m['level'], 1),
    );
  }

  Map<String, dynamic> toJson() => {'title': title, 'start': start, 'end': end, 'level': level};
}

class Sentence {
  final int start;
  final int end;
  final int para;
  final String text;

  const Sentence({required this.start, required this.end, required this.para, required this.text});

  factory Sentence.fromJson(dynamic raw) {
    final m = asMap(raw);
    return Sentence(
      start: asInt(m['start']),
      end: asInt(m['end']),
      para: asInt(m['para']),
      text: asString(m['text']),
    );
  }

  Map<String, dynamic> toJson() => {'start': start, 'end': end, 'para': para, 'text': text};
}

class ParsedBook {
  String id;
  String title;
  String format;
  String sourcePath;
  String fullText;
  List<int> paragraphStarts;
  List<ChapterRef> chapters;
  List<Sentence> sentences;
  String ruleSign;
  String encoding;

  /// 临时文本（剪贴板导入）：不写书架、不写断点、不落缓存
  bool ephemeral;

  ParsedBook({
    required this.id,
    required this.title,
    required this.format,
    required this.sourcePath,
    required this.fullText,
    required this.paragraphStarts,
    required this.chapters,
    this.sentences = const <Sentence>[],
    this.ruleSign = '',
    this.encoding = 'utf-8',
    this.ephemeral = false,
  });

  int get totalChars => fullText.length;
  int get paragraphCount => paragraphStarts.length;

  String paragraphText(int index) {
    if (index < 0 || index >= paragraphStarts.length) return '';
    final start = paragraphStarts[index];
    final end = index + 1 < paragraphStarts.length ? paragraphStarts[index + 1] : fullText.length;
    return fullText.substring(start, end).trim();
  }

  int chapterIndexAt(int offset) {
    if (chapters.isEmpty) return 0;
    for (var i = chapters.length - 1; i >= 0; i--) {
      if (offset >= chapters[i].start) return i;
    }
    return 0;
  }

  int sentenceIndexAt(int offset) {
    if (sentences.isEmpty) return 0;
    var lo = 0;
    var hi = sentences.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (sentences[mid].start <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  factory ParsedBook.fromJson(dynamic raw) {
    final m = asMap(raw);
    return ParsedBook(
      id: asString(m['id']),
      title: asString(m['title'], '未命名'),
      format: asString(m['format'], 'txt'),
      sourcePath: asString(m['sourcePath']),
      fullText: asString(m['fullText']),
      paragraphStarts: asList(m['paragraphStarts']).map((e) => asInt(e)).toList(),
      chapters: asList(m['chapters']).map((e) => ChapterRef.fromJson(e)).toList(),
      sentences: asList(m['sentences']).map((e) => Sentence.fromJson(e)).toList(),
      ruleSign: asString(m['ruleSign']),
      encoding: asString(m['encoding'], 'utf-8'),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'format': format,
        'sourcePath': sourcePath,
        'fullText': fullText,
        'paragraphStarts': paragraphStarts,
        'chapters': chapters.map((e) => e.toJson()).toList(),
        'sentences': sentences.map((e) => e.toJson()).toList(),
        'ruleSign': ruleSign,
        'encoding': encoding,
      };
}

// ────────────────────────────── 编码探测 ──────────────────────────────

bool _isSpace(int c) => c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x3000 || c == 0xA0;

String _decodeUtf16Bytes(List<int> bytes, bool littleEndian) {
  final sb = StringBuffer();
  for (var i = 0; i + 1 < bytes.length; i += 2) {
    final unit = littleEndian ? (bytes[i] | (bytes[i + 1] << 8)) : ((bytes[i] << 8) | bytes[i + 1]);
    if (unit == 0 && i > 8) continue;
    sb.writeCharCode(unit);
  }
  return sb.toString();
}

DecodedText decodeBytes(List<int> bytes) {
  if (bytes.isEmpty) return DecodedText('', 'utf-8');
  final len = bytes.length;

  // 1. BOM
  if (len >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
    return DecodedText(utf8.decode(bytes.sublist(3), allowMalformed: true), 'utf-8-bom');
  }
  if (len >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    return DecodedText(_decodeUtf16Bytes(bytes.sublist(2), true), 'utf-16le');
  }
  if (len >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
    return DecodedText(_decodeUtf16Bytes(bytes.sublist(2), false), 'utf-16be');
  }

  // 2. 无 BOM 的 UTF-16 启发式：ASCII 文本会出现大量 0x00
  final sample = math.min(len, 4000);
  if (sample > 200) {
    var zeroEven = 0;
    var zeroOdd = 0;
    for (var i = 0; i < sample; i++) {
      if (bytes[i] == 0) {
        if (i.isEven) {
          zeroEven++;
        } else {
          zeroOdd++;
        }
      }
    }
    final half = sample / 2;
    if (zeroOdd > half * 0.35 && zeroEven < half * 0.05) {
      return DecodedText(_decodeUtf16Bytes(bytes, true), 'utf-16le(guess)');
    }
    if (zeroEven > half * 0.35 && zeroOdd < half * 0.05) {
      return DecodedText(_decodeUtf16Bytes(bytes, false), 'utf-16be(guess)');
    }
  }

  // 3. 严格 UTF-8
  try {
    return DecodedText(utf8.decode(bytes, allowMalformed: false), 'utf-8');
  } catch (_) {}

  // 4. GBK
  try {
    final text = gbk.decode(bytes);
    // 少量替换符说明可能是别的编码，但仍可用
    return DecodedText(text, 'gbk');
  } catch (e) {
    AppLogger.debug('GBK 解码失败，回退 latin1', '$e');
  }

  return DecodedText(latin1.decode(bytes, allowInvalid: true), 'latin1');
}

// ────────────────────────────── 断句 ──────────────────────────────

int _paraOf(List<int> starts, int pos) {
  if (starts.isEmpty) return 0;
  var lo = 0;
  var hi = starts.length - 1;
  while (lo < hi) {
    final mid = (lo + hi + 1) >> 1;
    if (starts[mid] <= pos) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  return lo;
}

List<Sentence> splitSentences(String text, List<int> paraStarts, SentenceRule rule) {
  final out = <Sentence>[];
  if (text.isEmpty) return out;
  final n = text.length;
  final terms = rule.terminators;
  final closers = rule.closers;
  final maxLen = rule.maxLen;
  final minLen = rule.minLen;
  final softBreaks = '，,、：: 　';

  var start = 0;
  var i = 0;
  var para = 0;

  void emit(int s, int e) {
    var a = s;
    var b = e;
    if (b > n) b = n;
    while (a < b && _isSpace(text.codeUnitAt(a))) {
      a++;
    }
    while (b > a && _isSpace(text.codeUnitAt(b - 1))) {
      b--;
    }
    if (b <= a) return;
    para = _paraOf(paraStarts, a) > para ? _paraOf(paraStarts, a) : para;
    out.add(Sentence(start: a, end: b, para: para, text: text.substring(a, b)));
  }

  while (i < n) {
    final c = text[i];
    if (terms.contains(c)) {
      var e = i + 1;
      while (e < n && closers.contains(text[e])) {
        e++;
      }
      if (rule.mergeShort && e - start < minLen) {
        // 太短，继续累积（但遇换行就断开）
        if (e < n && (text[e] == '\n' || text[e] == '\r')) {
          emit(start, e);
          start = e;
          i = e;
          continue;
        }
        i = e;
        continue;
      }
      emit(start, e);
      start = e;
      i = e;
      continue;
    }
    if (c == '\n' || c == '\r') {
      if (start < i) emit(start, i);
      var e = i + 1;
      while (e < n && (text[e] == '\n' || text[e] == '\r')) {
        e++;
      }
      start = e;
      i = e;
      continue;
    }
    if (i - start >= maxLen) {
      var cut = -1;
      final floor = start + (maxLen ~/ 3);
      for (var k = i; k > floor; k--) {
        if (softBreaks.contains(text[k])) {
          cut = k + 1;
          break;
        }
      }
      if (cut > start) {
        emit(start, cut);
        start = cut;
        i = cut;
        continue;
      }
      emit(start, i);
      start = i;
      continue;
    }
    i++;
  }
  if (start < n) emit(start, n);
  return out;
}

// ────────────────────────────── TXT / Markdown ──────────────────────────────

final List<RegExp> _chapterPatterns = [
  RegExp(r'^\s{0,6}第[0-9零一二三四五六七八九十百千万两〇]{1,10}[章节回卷篇部集幕]\s*[、.:：]?\s*.{0,40}$'),
  RegExp(r'^\s{0,6}Chapter\s+[0-9IVXLCivxlc]+[.:：]?\s*.{0,40}$', caseSensitive: false),
  RegExp(r'^\s{0,6}(序章|序言|楔子|引子|前言|后记|尾声|终章|番外)[\s、.:：]?.{0,30}$'),
  RegExp(r'^\s{0,6}(Prologue|Epilogue)\b.{0,40}$', caseSensitive: false),
];

class _ChapterHit {
  final String title;
  final int level;
  _ChapterHit(this.title, this.level);
}

_ChapterHit? _detectHeading(String line, {bool markdown = false}) {
  final t = line.trim();
  if (t.length > 60) return null;
  if (markdown) {
    final m = RegExp(r'^(#{1,6})\s+(.+)$').firstMatch(t);
    if (m != null) {
      return _ChapterHit(m.group(2)!.trim(), m.group(1)!.length);
    }
  }
  for (final re in _chapterPatterns) {
    if (re.hasMatch(t)) {
      var level = 1;
      if (RegExp(r'[章节回卷篇部集幕]').hasMatch(t)) {
        if (RegExp(r'第[0-9零一二三四五六七八九十百千万两〇]{1,10}[卷部集]').hasMatch(t)) {
          level = 1;
        } else if (RegExp(r'第[0-9零一二三四五六七八九十百千万两〇]{1,10}[章节回篇]').hasMatch(t)) {
          level = 2;
        } else if (RegExp(r'第[0-9零一二三四五六七八九十百千万两〇]{1,10}[节幕]').hasMatch(t)) {
          level = 3;
        }
      }
      return _ChapterHit(t, level);
    }
  }
  return null;
}

String _stripMarkdownInline(String line) {
  var s = line;
  s = s.replaceAll(RegExp(r'^#{1,6}\s+'), '');
  s = s.replaceAll(RegExp(r'!\[[^\]]*\]\([^)]*\)'), '');
  s = s.replaceAll(RegExp(r'\[([^\]]+)\]\([^)]*\)'), r'$1');
  s = s.replaceAll(RegExp(r'`{1,3}'), '');
  s = s.replaceAll(RegExp(r'(\*\*|__)(.*?)\1'), r'$2');
  s = s.replaceAll(RegExp(r'(\*|_)(.*?)\1'), r'$2');
  s = s.replaceAll(RegExp(r'^\s*>+\s*'), '');
  s = s.replaceAll(RegExp(r'^\s*[-*+]\s+'), '');
  s = s.replaceAll(RegExp(r'^\s*\d+\.\s+'), '');
  s = s.replaceAll(RegExp(r'^\s*[-=]{3,}\s*$'), '');
  return s.trim();
}

ParsedBook _parsePlainText({
  required String id,
  required String title,
  required String format,
  required String sourcePath,
  required String rawText,
  required SentenceRule rule,
  required String encoding,
}) {
  final text = rawText.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final paras = <String>[];
  final chapters = <ChapterRef>[];
  final isMd = format.toLowerCase() == 'md' || format.toLowerCase() == 'markdown';

  for (final rawLine in text.split('\n')) {
    var line = rawLine;
    if (isMd) {
      line = _stripMarkdownInline(line);
    } else {
      line = line.replaceAll(RegExp(r'[\u0000-\u0008\u000B\u000C\u000E-\u001F]'), '');
    }
    if (line.trim().isEmpty) {
      continue;
    }
    final hit = _detectHeading(rawLine, markdown: isMd);
    if (hit != null && !isMd) {
      chapters.add(ChapterRef(title: hit.title, start: paras.length, level: hit.level));
    } else if (hit != null && isMd) {
      chapters.add(ChapterRef(title: hit.title, start: paras.length, level: hit.level));
    }
    paras.add(line.trim());
  }

  // 拼装全文，paragraphStarts 记录每段在全文中的起点
  final buf = StringBuffer();
  final starts = <int>[];
  for (final para in paras) {
    starts.add(buf.length);
    buf.write(para);
    buf.write('\n');
  }
  final full = buf.toString();

  // 章节 start/end 用字符偏移表示
  final chapterList = <ChapterRef>[];
  for (final c in chapters) {
    if (c.start >= starts.length) continue;
    chapterList.add(ChapterRef(
      title: c.title,
      start: starts[c.start],
      level: c.level,
    ));
  }
  if (chapterList.isEmpty && paras.length > 30) {
    // 没有可识别标题时，按段落切出伪章节，保证大纲可用
    final chunk = (paras.length / 120).ceil().clamp(20, 400);
    for (var p = 0; p < paras.length; p += chunk) {
      final head = paras[p].length > 18 ? '${paras[p].substring(0, 18)}…' : paras[p];
      chapterList.add(ChapterRef(
        title: '第 ${chapterList.length + 1} 节 · $head',
        start: starts[p],
        level: 1,
      ));
    }
  }
  if (chapterList.isEmpty) {
    chapterList.add(ChapterRef(title: title, start: 0, level: 1));
  }
  chapterList.sort((a, b) => a.start.compareTo(b.start));
  for (var i = 0; i < chapterList.length; i++) {
    chapterList[i].end = i + 1 < chapterList.length ? chapterList[i + 1].start : full.length;
  }

  final sentences = splitSentences(full, starts, rule);
  return ParsedBook(
    id: id,
    title: title,
    format: format,
    sourcePath: sourcePath,
    fullText: full,
    paragraphStarts: starts,
    chapters: chapterList,
    sentences: sentences,
    ruleSign: rule.signature,
    encoding: encoding,
  );
}

// ────────────────────────────── EPUB ──────────────────────────────

const Set<String> _blockTags = {
  'p', 'div', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'li', 'ul', 'ol',
  'blockquote', 'section', 'article', 'aside', 'header', 'footer', 'nav',
  'td', 'th', 'tr', 'table', 'figure', 'figcaption', 'dd', 'dt', 'pre',
  'hr', 'br', 'body',
};

String _cleanText(String input) => input.replaceAll(RegExp(r'[\u0000-\u0008\u000B\u000C\u000E-\u001F]'), '');

/// 把单个 XHTML 拆成「段落文本 + 段落在该项内的起点 + id 锚点偏移」
class _XhtmlExtractor {
  final StringBuffer _full = StringBuffer();
  final StringBuffer _cur = StringBuffer();
  final List<int> paraStarts = <int>[];
  final Map<String, int> anchorOffsets = <String, int>{};
  int _base = 0;

  void walk(XmlNode node) {
    if (node is XmlText) {
      final raw = node.value;
      if (raw.trim().isEmpty) return;
      _cur.write(_cleanText(raw.replaceAll(RegExp(r'\s+'), ' ')));
      return;
    }
    if (node is XmlElement) {
      final tag = node.name.local.toLowerCase();
      if (tag == 'script' || tag == 'style' || tag == 'head' || tag == 'title') return;
      if (tag == 'br') {
        _flush();
        return;
      }
      if (tag == 'img') {
        _flush();
        return;
      }
      final isBlock = _blockTags.contains(tag);
      if (isBlock) _flush();
      final id = node.getAttribute('id');
      if (id != null && id.trim().isNotEmpty) {
        anchorOffsets.putIfAbsent(id.trim(), () => _base + _full.length + _cur.length);
      }
      for (final child in node.children) {
        walk(child);
      }
      if (isBlock) _flush();
      return;
    }
    if (node is XmlDocument) {
      for (final child in node.children) {
        walk(child);
      }
      return;
    }
    for (final child in node.children) {
      walk(child);
    }
  }

  void _flush() {
    final text = _cur.toString().replaceAll(RegExp(r'[ \t]+'), ' ').trim();
    _cur.clear();
    if (text.isEmpty) return;
    paraStarts.add(_full.length);
    _full.write(text);
    _full.write('\n');
  }

  String get text {
    _flush();
    return _full.toString();
  }

  int get baseOffset => _base;

  set baseOffset(int v) => _base = v;
}

class _TocNode {
  String title;
  String href;
  int level;
  List<_TocNode> children = <_TocNode>[];
  _TocNode({required this.title, required this.href, this.level = 1});
}

class _EpubParser {
  late Archive _archive;
  late Map<String, ArchiveFile> _files;
  String _opfPath = '';
  String _opfDir = '';
  final Map<String, String> _manifestHref = <String, String>{};
  final Map<String, String> _manifestType = <String, String>{};
  final Map<String, String> _manifestProps = <String, String>{};
  final List<String> _spineIds = <String>[];
  final Map<String, int> _fileBase = <String, int>{};

  ParsedBook parse(List<int> bytes, String sourcePath, String fallbackTitle, SentenceRule rule) {
    _archive = ZipDecoder().decodeBytes(bytes, verify: false);
    _files = <String, ArchiveFile>{};
    for (final f in _archive.files) {
      if (!f.isFile) continue;
      final name = f.name.replaceAll('\\', '/');
      _files[name] = f;
    }

    _readContainer();
    _readOpf();

    final full = StringBuffer();
    final starts = <int>[];
    final chapters = <ChapterRef>[];
    final anchors = <String, int>{};
    final spineTitles = <String, String>{};

    for (var i = 0; i < _spineIds.length; i++) {
      final idref = _spineIds[i];
      final href = _manifestHref[idref];
      if (href == null) continue;
      final type = _manifestType[idref] ?? '';
      if (!type.contains('html') && !type.contains('xml')) continue;
      final path = _resolve(_opfDir, href);
      final file = _files[path] ?? _files[path.toLowerCase()];
      if (file == null) {
        AppLogger.debug('EPUB 条目缺失: $path');
        continue;
      }
      final xhtml = utf8.decode(_content(file), allowMalformed: true);
      _fileBase.putIfAbsent(path, () => full.length);
      final extractor = _XhtmlExtractor()..baseOffset = full.length;
      try {
        extractor.walk(XmlDocument.parse(xhtml));
      } catch (e) {
        // 解析失败用正则兜底
        extractor.walk(XmlDocument.parse('<body><p>${_stripTags(xhtml)}</p></body>'));
        AppLogger.debug('XHTML 解析失败，已降级: $path', '$e');
      }
      var text = extractor.text;
      if (text.isEmpty) continue;
      for (final ps in extractor.paraStarts) {
        starts.add(full.length + ps);
      }
      for (final entry in extractor.anchorOffsets.entries) {
        anchors.putIfAbsent('$path#${entry.key}', () => entry.value);
      }
      full.write(text);
      // 记录该项的标题（取第一个 h1-h3 或文件名），用于无目录时的兜底
      spineTitles[path] = _guessItemTitle(text, path);
    }

    // 目录
    final toc = _readToc();
    if (toc.isNotEmpty) {
      for (final node in toc) {
        _flattenToc(node, chapters, anchors, 0);
      }
    }
    chapters.sort((a, b) => a.start.compareTo(b.start));
    // 去掉重复与非法偏移
    final cleaned = <ChapterRef>[];
    for (final c in chapters) {
      if (c.start < 0 || c.start > full.length) continue;
      if (cleaned.isNotEmpty && (c.start - cleaned.last.start).abs() < 2) {
        continue;
      }
      cleaned.add(c);
    }
    if (cleaned.isEmpty) {
      var cursor = 0;
      for (final ps in starts) {
        if (ps > cursor) {
          final t = full.toString().substring(ps, math.min(ps + 20, full.length)).trim();
          cleaned.add(ChapterRef(title: t.isEmpty ? '正文' : t, start: ps, level: 1));
          cursor = ps;
        }
      }
    }
    if (cleaned.isEmpty) {
      cleaned.add(ChapterRef(title: fallbackTitle, start: 0, level: 1));
    }
    for (var i = 0; i < cleaned.length; i++) {
      cleaned[i].end = i + 1 < cleaned.length ? cleaned[i + 1].start : full.length;
    }

    final text = full.toString();
    return ParsedBook(
      id: '',
      title: fallbackTitle,
      format: 'epub',
      sourcePath: sourcePath,
      fullText: text,
      paragraphStarts: starts,
      chapters: cleaned,
      sentences: splitSentences(text, starts, rule),
      ruleSign: rule.signature,
      encoding: 'utf-8',
    );
  }

  String _guessItemTitle(String text, String path) {
    final firstLine = text.split('\n').firstWhere((e) => e.trim().isNotEmpty, orElse: () => '');
    if (firstLine.trim().length >= 2 && firstLine.trim().length <= 40) return firstLine.trim();
    return p.url.basenameWithoutExtension(path);
  }

  void _flattenToc(_TocNode node, List<ChapterRef> out, Map<String, int> anchors, int depth) {
    final href = node.href;
    if (href.isNotEmpty) {
      final hash = href.indexOf('#');
      final rawPath = hash >= 0 ? href.substring(0, hash) : href;
      final frag = hash >= 0 ? href.substring(hash + 1) : '';
      var filePath = rawPath.isEmpty ? _opfDir : _resolve(_opfDir, rawPath);
      if (rawPath.isEmpty && _spineIds.isNotEmpty) {
        final firstHref = _manifestHref[_spineIds.first];
        if (firstHref != null) filePath = _resolve(_opfDir, firstHref);
      }
      final key = frag.isNotEmpty ? '$filePath#$frag' : null;
      int? offset = key != null ? anchors[key] : null;
      if (offset == null) {
        // 找该文件下最近的锚点；仍找不到就退回该文件起点
        offset = _nearestAnchor(filePath, anchors);
      }
      offset ??= _fileBase[filePath];
      if (offset != null) {
        out.add(ChapterRef(
          title: node.title.isEmpty ? '未命名' : node.title,
          start: offset,
          level: node.level > 0 ? node.level : depth + 1,
        ));
      }
    }
    for (final child in node.children) {
      _flattenToc(child, out, anchors, depth + 1);
    }
  }

  int? _nearestAnchor(String path, Map<String, int> anchors) {
    int? best;
    for (final entry in anchors.entries) {
      if (entry.key.startsWith('$path#')) {
        if (best == null || entry.value < best) best = entry.value;
      }
    }
    return best;
  }

  List<_TocNode> _readToc() {
    // EPUB3 NAV
    for (final entry in _manifestProps.entries) {
      if (entry.value.contains('nav')) {
        final href = _manifestHref[entry.key];
        if (href == null) continue;
        final path = _resolve(_opfDir, href);
        final file = _files[path];
        if (file == null) continue;
        try {
          final doc = XmlDocument.parse(utf8.decode(_content(file), allowMalformed: true));
          final navs = doc.findAllElements('nav');
          XmlElement? tocNav;
          for (final nav in navs) {
            final typeAttr = nav.attributes
                .where((a) => a.name.local == 'type')
                .map((a) => a.value)
                .join(' ');
            if (typeAttr.contains('toc')) {
              tocNav = nav;
              break;
            }
          }
          tocNav ??= navs.isEmpty ? null : navs.first;
          if (tocNav != null) {
            final ol = tocNav.findAllElements('ol').isEmpty ? null : tocNav.findAllElements('ol').first;
            if (ol != null) {
              final list = _parseNavList(ol, path, 1);
              if (list.isNotEmpty) return list;
            }
          }
        } catch (e) {
          AppLogger.debug('NAV 目录解析失败', '$e');
        }
      }
    }

    // EPUB2 NCX
    for (final entry in _manifestType.entries) {
      if (entry.value.contains('dtbncx') || entry.value.contains('ncx')) {
        final href = _manifestHref[entry.key];
        if (href == null) continue;
        final path = _resolve(_opfDir, href);
        final file = _files[path];
        if (file == null) continue;
        try {
          final doc = XmlDocument.parse(utf8.decode(_content(file), allowMalformed: true));
          final map = doc.findAllElements('navMap');
          if (map.isEmpty) continue;
          final nodes = <_TocNode>[];
          for (final np in map.first.findElements('navPoint')) {
            final n = _parseNavPoint(np, path, 1);
            if (n != null) nodes.add(n);
          }
          if (nodes.isNotEmpty) return nodes;
        } catch (e) {
          AppLogger.debug('NCX 目录解析失败', '$e');
        }
      }
    }
    return const <_TocNode>[];
  }

  List<_TocNode> _parseNavList(XmlElement ol, String basePath, int level) {
    final nodes = <_TocNode>[];
    for (final li in ol.findElements('li')) {
      final a = li.findElements('a').isEmpty ? null : li.findElements('a').first;
      final title = a?.innerText.trim() ?? '';
      final href = a?.getAttribute('href') ?? '';
      final node = _TocNode(title: title, href: href, level: level);
      final sub = li.findElements('ol');
      if (sub.isNotEmpty) {
        node.children = _parseNavList(sub.first, basePath, level + 1);
      }
      if (title.isNotEmpty || node.children.isNotEmpty) nodes.add(node);
    }
    return nodes;
  }

  _TocNode? _parseNavPoint(XmlElement np, String basePath, int level) {
    final label = np.findElements('navLabel').isEmpty ? '' : np.findElements('navLabel').first.innerText.trim();
    final content = np.findElements('content').isEmpty ? null : np.findElements('content').first;
    final href = content?.getAttribute('src') ?? '';
    final node = _TocNode(title: label, href: href, level: level);
    for (final child in np.findElements('navPoint')) {
      final c = _parseNavPoint(child, basePath, level + 1);
      if (c != null) node.children.add(c);
    }
    if (label.isEmpty && node.children.isEmpty) return null;
    return node;
  }

  void _readContainer() {
    final file = _files['META-INF/container.xml'] ?? _files['meta-inf/container.xml'];
    if (file == null) throw const FormatException('EPUB 缺少 container.xml');
    final doc = XmlDocument.parse(utf8.decode(_content(file), allowMalformed: true));
    final rootfiles = doc.findAllElements('rootfile');
    if (rootfiles.isEmpty) throw const FormatException('EPUB 缺少 rootfile');
    _opfPath = rootfiles.first.getAttribute('full-path') ?? '';
    _opfDir = p.url.dirname(_opfPath);
    if (_opfDir == '.') _opfDir = '';
  }

  void _readOpf() {
    final file = _files[_opfPath];
    if (file == null) throw FormatException('EPUB 缺少 OPF: $_opfPath');
    final doc = XmlDocument.parse(utf8.decode(_content(file), allowMalformed: true));
    for (final item in doc.findAllElements('item')) {
      final id = item.getAttribute('id') ?? '';
      if (id.isEmpty) continue;
      _manifestHref[id] = item.getAttribute('href') ?? '';
      _manifestType[id] = (item.getAttribute('media-type') ?? '').toLowerCase();
      _manifestProps[id] = (item.getAttribute('properties') ?? '').toLowerCase();
    }
    final spine = doc.findAllElements('spine');
    if (spine.isEmpty) throw const FormatException('EPUB 缺少 spine');
    for (final itemref in spine.first.findElements('itemref')) {
      final linear = (itemref.getAttribute('linear') ?? 'yes').toLowerCase();
      if (linear == 'no') continue;
      final idref = itemref.getAttribute('idref');
      if (idref != null && idref.isNotEmpty) _spineIds.add(idref);
    }
  }

  String _resolve(String dir, String href) {
    var h = href;
    try {
      h = Uri.decodeComponent(h);
    } catch (_) {}
    final hash = h.indexOf('#');
    if (hash >= 0) h = h.substring(0, hash);
    final joined = dir.isEmpty ? h : p.url.join(dir, h);
    return p.url.normalize(joined).replaceFirst(RegExp(r'^\./'), '');
  }

  List<int> _content(ArchiveFile f) {
    final c = f.content;
    if (c is List<int>) return c;
    if (c is List) return c.cast<int>();
    return const <int>[];
  }
}

String _stripTags(String html) {
  var s = html;
  s = s.replaceAll(RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), ' ');
  s = s.replaceAll(RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), ' ');
  s = s.replaceAll(RegExp(r'<[^>]+>'), ' ');
  s = s
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'");
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}

// ────────────────────────────── 解析调度 ──────────────────────────────

class ParseInput {
  final String path;
  final String title;
  final String format;
  final List<int>? bytes;
  final String id;
  final SentenceRule rule;

  ParseInput({
    required this.path,
    required this.title,
    required this.format,
    required this.id,
    required this.rule,
    this.bytes,
  });
}

ParsedBook parseBookSync(ParseInput input) {
  final lower = input.format.toLowerCase();
  if (lower == 'epub') {
    final bytes = input.bytes ?? File(input.path).readAsBytesSync();
    final book = _EpubParser().parse(bytes, input.path, input.title, input.rule);
    book.id = input.id;
    return book;
  }
  final bytes = input.bytes ?? File(input.path).readAsBytesSync();
  final decoded = decodeBytes(bytes);
  return _parsePlainText(
    id: input.id,
    title: input.title,
    format: lower == 'md' || lower == 'markdown' ? 'md' : 'txt',
    sourcePath: input.path,
    rawText: decoded.text,
    rule: input.rule,
    encoding: decoded.encoding,
  );
}

ParsedBook resegmentSync(String fullText, List<int> paragraphStarts, SentenceRule rule) {
  final sentences = splitSentences(fullText, paragraphStarts, rule);
  return ParsedBook(
    id: '',
    title: '',
    format: 'txt',
    sourcePath: '',
    fullText: fullText,
    paragraphStarts: paragraphStarts,
    chapters: const <ChapterRef>[],
    sentences: sentences,
    ruleSign: rule.signature,
  );
}

// ────────────────────────────── JSON 磁盘缓存（LRU 5 本） ──────────────────────────────

class BookCache {
  static const int maxBooks = 5;

  static File _file(String id) => File(p.join(AppPaths.cacheBooks.path, '$id.json'));

  static Future<List<Map<String, dynamic>>> readIndex() async {
    try {
      final f = AppPaths.cacheIndex;
      if (!f.existsSync()) return <Map<String, dynamic>>[];
      final raw = jsonDecode(await f.readAsString());
      return asList(raw).map((e) => asMap(e)).toList();
    } catch (_) {
      return <Map<String, dynamic>>[];
    }
  }

  static Future<void> _writeIndex(List<Map<String, dynamic>> items) async {
    final f = AppPaths.cacheIndex;
    if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
    await f.writeAsString(jsonEncode(items), flush: true);
  }

  static Future<void> save(ParsedBook book) async {
    try {
      final f = _file(book.id);
      if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
      final payload = jsonEncode(book.toJson());
      await f.writeAsString(payload, flush: true);
      final index = await readIndex();
      index.removeWhere((e) => asString(e['id']) == book.id);
      index.add({
        'id': book.id,
        'title': book.title,
        'savedAt': DateTime.now().toIso8601String(),
        'chars': book.totalChars,
        'size': payload.length,
      });
      await _evict(index);
    } catch (e, st) {
      AppLogger.error('书籍缓存写入失败', e, st);
    }
  }

  static Future<void> _evict(List<Map<String, dynamic>> index) async {
    index.sort((a, b) => asString(a['savedAt']).compareTo(asString(b['savedAt'])));
    while (index.length > maxBooks) {
      final victim = index.removeAt(0);
      final id = asString(victim['id']);
      try {
        final f = _file(id);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
      AppLogger.info('缓存淘汰（LRU）: ${asString(victim['title'])}');
    }
    await _writeIndex(index);
  }

  static Future<ParsedBook?> load(String id) async {
    try {
      final f = _file(id);
      if (!f.existsSync()) return null;
      final raw = jsonDecode(await f.readAsString());
      final book = ParsedBook.fromJson(raw);
      if (book.fullText.isEmpty) return null;
      return book;
    } catch (e) {
      AppLogger.debug('缓存读取失败: $id', '$e');
      return null;
    }
  }

  static Future<void> touch(String id) async {
    final index = await readIndex();
    for (final e in index) {
      if (asString(e['id']) == id) e['savedAt'] = DateTime.now().toIso8601String();
    }
    await _writeIndex(index);
  }

  static Future<void> clear() async {
    try {
      if (AppPaths.cacheBooks.existsSync()) {
        for (final f in AppPaths.cacheBooks.listSync().whereType<File>()) {
          f.deleteSync();
        }
      }
      if (AppPaths.cacheIndex.existsSync()) AppPaths.cacheIndex.deleteSync();
    } catch (e) {
      AppLogger.error('清理缓存失败', e);
    }
  }
}

// ────────────────────────────── 对外入口（Isolate） ──────────────────────────────

class BookParser {
  /// 打开本地文件：指纹 → 缓存命中 → Isolate 解析 → 落盘
  static Future<ParsedBook> parseFile(String path, SentenceRule rule) async {
    final file = File(path);
    if (!file.existsSync()) throw FileSystemException('文件不存在', path);
    final size = file.lengthSync();
    final id = BookFingerprint.ofFile(path, size);
    final title = p.basenameWithoutExtension(path);
    final ext = p.extension(path).replaceFirst('.', '').toLowerCase();
    final format = ext == 'epub' ? 'epub' : (ext == 'md' || ext == 'markdown' ? 'md' : 'txt');

    final cached = await BookCache.load(id);
    if (cached != null) {
      AppLogger.info('命中解析缓存：$title (${formatFileSize(size)})');
      cached.title = cached.title.isEmpty ? title : cached.title;
      if (cached.ruleSign != rule.signature) {
        return resegment(cached, rule, save: true);
      }
      await BookCache.touch(id);
      return cached;
    }

    AppLogger.info('开始解析：$title [$format] ${formatFileSize(size)}');
    final stopwatch = Stopwatch()..start();
    final book = await Isolate.run(() => parseBookSync(ParseInput(
          path: path,
          title: title,
          format: format,
          id: id,
          rule: rule,
        )));
    stopwatch.stop();
    AppLogger.info(
      '解析完成：${book.totalChars} 字 / ${book.paragraphCount} 段 / ${book.chapters.length} 章 '
      '(${book.encoding}, ${stopwatch.elapsedMilliseconds}ms)',
    );
    await BookCache.save(book);
    return book;
  }

  /// 剪贴板临时文本
  static Future<ParsedBook> parseClipboard(String text, SentenceRule rule) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) throw const FormatException('剪贴板没有可用文本');
    final id = BookFingerprint.ofText(trimmed);
    final book = await Isolate.run(() => _parsePlainText(
          id: id,
          title: '剪贴板 · ${DateTime.now().month}/${DateTime.now().day} '
              '${DateTime.now().hour}:${DateTime.now().minute.toString().padLeft(2, '0')}',
          format: 'clip',
          sourcePath: 'clipboard://$id',
          rawText: trimmed,
          rule: rule,
          encoding: 'utf-8',
        ));
    book.ephemeral = true;
    AppLogger.info('临时阅读（剪贴板）：${book.totalChars} 字');
    return book;
  }

  /// 仅重建断句（切换断句规则时使用，不重新解码/解压）
  static Future<ParsedBook> resegment(ParsedBook book, SentenceRule rule, {bool save = false}) async {
    final stopwatch = Stopwatch()..start();
    final sentences = await Isolate.run(
      () => splitSentences(book.fullText, book.paragraphStarts, rule),
    );
    book.sentences = sentences;
    book.ruleSign = rule.signature;
    stopwatch.stop();
    AppLogger.info('重新断句：${sentences.length} 句 (${stopwatch.elapsedMilliseconds}ms)');
    if (save) await BookCache.save(book);
    return book;
  }
}
