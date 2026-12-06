// 核心逻辑回归测试：断句 / 章节 / 配置迁移 / 发音人 / MP3 拼接 / cURL / 并发闸门
// 全部是纯函数或内存逻辑，不依赖文件系统与网络，CI 上可直接跑。
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:tts_reader/core.dart';
import 'package:tts_reader/engine.dart';
import 'package:tts_reader/parser.dart';
import 'package:tts_reader/player.dart';

void main() {
  group('断句', () {
    test('基本切分', () {
      final r = SentenceRule(minLen: 2, maxLen: 140);
      final s = splitSentences('你好。世界！', [0], r);
      expect(s.length, 2);
      expect(s.first.text, '你好。');
      expect(s.last.text, '世界！');
    });
    test('小数不切', () {
      final s = splitSentences('价格是3.14元。', [0], SentenceRule(minLen: 2, maxLen: 140));
      expect(s.length, 1);
    });
    test('英文缩写不切', () {
      final s = splitSentences('Mr. Smith went home. He slept.', [0], SentenceRule(minLen: 2, maxLen: 200));
      expect(s.length, 2);
    });
    test('段落换行是硬边界', () {
      final s = splitSentences('第一段内容\n第二段内容', [0, 6], SentenceRule(minLen: 2, maxLen: 140));
      expect(s.length, 2);
      expect(s[1].para, 1);
    });
    test('emoji 不被切成两半', () {
      const text = '😀😀😀。你好世界。';
      final s = splitSentences(text, [0], SentenceRule(minLen: 2, maxLen: 140));
      expect(s.map((e) => e.text).join(), text);
      for (final e in s) {
        expect(text.substring(e.start, e.end), e.text);
      }
    });
  });

  group('章节', () {
    test('章回体识别', () {
      expect(detectHeading('第一章 起点')?.level, 2);
      expect(detectHeading('第一卷 风起')?.level, 1);
      expect(detectHeading('这是正文。不是标题'), null);
    });
    test('Markdown 六级保留', () {
      expect(detectHeading('### 小标题', markdown: true)?.level, 3);
    });
    test('层级归一化到根', () {
      final hints = <ChapterHint>[
        const ChapterHint(title: '第一章', level: 2, offset: 0),
        const ChapterHint(title: '第二章', level: 2, offset: 6),
      ];
      final ch = ParsedBook.buildChapters(hints, [0, 6], 12);
      expect(ch.length, 2);
      expect(ch.first.level, 1);
      expect(ch.first.end, 1);
      expect(ch.last.end, 2);
    });
  });

  group('配置', () {
    test('旧进度用书架 charOffset 兜底', () {
      final cfg = AppConfig.fromJson(<String, dynamic>{
        'version': 5,
        'shelf': [
          {'id': 'b1', 'title': 't', 'path': 'p', 'format': 'txt', 'charOffset': 120},
        ],
      });
      expect(cfg.positions['b1'], 120);
      expect(cfg.version, 6);
    });
    test('旧书签 note 迁移到 snippet', () {
      final b = Bookmark.fromJson({'id': 'x', 'bookId': 'b', 'note': '旧版整句'});
      expect(b.snippet, '旧版整句');
      expect(b.note, '');
    });
    test('备份可选抹掉密钥', () {
      final cfg = AppConfig();
      cfg.engines[1].fishKey = 'sk-secret';
      expect(BackupService.export(cfg, includeSecrets: false).contains('sk-secret'), false);
      expect(BackupService.export(cfg, includeSecrets: true).contains('sk-secret'), true);
    });
  });

  group('发音人', () {
    test('同作用域重复被拒绝，跨作用域允许', () {
      final cfg = AppConfig();
      expect(VoiceStore.add(cfg, scope: '*', name: 'a', voiceId: 'v1'), null);
      expect(VoiceStore.add(cfg, scope: '*', name: 'b', voiceId: 'v1'), isNotNull);
      expect(VoiceStore.add(cfg, scope: 'ms', name: 'c', voiceId: 'v1'), null);
    });
    test('删引擎后专属转通用', () {
      final cfg = AppConfig();
      VoiceStore.add(cfg, scope: 'fish', name: 'x', voiceId: 'vv');
      VoiceStore.pruneEngine(cfg, 'fish');
      expect(cfg.voices.any((v) => v.voiceId == 'vv' && v.universal), true);
    });
  });

  group('MP3 拼接', () {
    test('去 ID3v2 头', () {
      final data = Uint8List.fromList([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, 0, 1, 2, 3]);
      expect(Mp3Exporter.stripId3Tags(data), [1, 2, 3]);
    });
    test('去 Xing 首帧', () {
      final frameLen = 144 * 128000 ~/ 44100;
      final data = Uint8List(frameLen + 8);
      data[0] = 0xFF;
      data[1] = 0xFB;
      data[2] = 0x90;
      data[3] = 0x00;
      const tag = [0x58, 0x69, 0x6E, 0x67];
      for (var i = 0; i < 4; i++) {
        data[36 + i] = tag[i];
      }
      expect(Mp3Exporter.stripXingInfo(data).length, 8);
    });
  });

  group('cURL 导入', () {
    test('基本导入', () {
      final r = CurlParser.parse(
        "curl -X POST 'https://a.com/tts' -H 'Content-Type: application/json' -d '{\"text\":\"hi\"}'",
      );
      expect(r, isNotNull);
      expect(r!.method, 'POST');
      expect(r.url, 'https://a.com/tts');
      expect(r.bodyMode, BodyMode.json);
    });
    test('多行续行 + curl.exe', () {
      final cmd = <String>[
        'curl.exe "https://a.com/tts" \\',
        '  -H "Content-Type: application/json" \\',
        '  --data-raw \'{"text":"hi"}\'',
      ].join('\n');
      final r = CurlParser.parse(cmd);
      expect(r, isNotNull);
      expect(r!.url, 'https://a.com/tts');
      expect(r.headers.length, 1);
    });
  });

  group('并发闸门', () {
    test('取消的等待者立刻返回 false', () async {
      final gate = Semaphore(1);
      await gate.acquire();
      var cancelled = false;
      final f = gate.acquire(isCancelled: () => cancelled);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      cancelled = true;
      expect(await f, false);
      gate.release();
      expect(gate.running, 0);
    });
    test('正常排队能拿到名额', () async {
      final gate = Semaphore(1);
      await gate.acquire();
      final f = gate.acquire();
      gate.release();
      expect(await f, true);
      gate.release();
      expect(gate.running, 0);
    });
  });

  group('解析缓存', () {
    test('句子区间往返一致', () {
      const text = '第一句。第二句。';
      final rule = SentenceRule();
      final s = splitSentences(text, [0], SentenceRule(minLen: 2, maxLen: 140));
      final book = ParsedBook(
        id: 'x',
        title: 't',
        format: 'txt',
        fullText: text,
        sentences: s,
        paragraphStarts: [0],
        chapters: const [],
        rule: rule,
        ruleSign: rule.signature,
        fingerprint: 'fp',
      );
      final back = ParsedBook.fromCacheJson(book.toCacheJson());
      expect(back.sentences.length, s.length);
      expect(back.sentences.first.text, s.first.text);
    });
  });
}
