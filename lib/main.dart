// ============================================================================
// main.dart —— 入口：单实例锁 → 初始化 → 读配置 → 启动；退出前强制落盘
// 异常捕获改用 PlatformDispatcher.onError，避免 zone mismatch
// ============================================================================
import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'core.dart';
import 'player.dart';
import 'ui.dart';

/// 单实例互斥：双开会互相覆盖 config.json、互删临时音频文件。
/// 用文件锁实现（Windows 上 dart:io 的 lock 走 LockFileEx），锁句柄保持到进程结束。
/// 这个字段只写不读，作用是端着锁句柄防止它被 GC 提前释放。
// ignore: unused_element
RandomAccessFile? _instanceLock;

Future<bool> _acquireSingleInstance() async {
  RandomAccessFile? raf;
  try {
    final f = File(p.join(AppPaths.configDir.path, '.lock'));
    if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
    raf = await f.open(mode: FileMode.write);
    await raf.lock(FileLock.exclusive);
    _instanceLock = raf;
    return true;
  } catch (_) {
    // 抢锁失败也要把句柄关掉，否则本次进程一直占着文件
    try {
      await raf?.close();
    } catch (_) {}
    return false;
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await AppPaths.init();
  } catch (_) {
    // 目录初始化失败也不能直接崩在启动前，后面按用户目录回退再试
  }
  await AppLogger.init();
  AppLogger.info(
    '启动 TtsReader · 数据目录 ${AppPaths.root.path} · ${AppPaths.portable ? '绿色版' : '用户目录回退'}',
  );
  FlutterError.onError = (details) {
    AppLogger.error('Flutter 异常', details.exception, details.stack);
    FlutterError.presentError(details);
  };
  WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
    AppLogger.error('未捕获异常', error, stack);
    return true;
  };
  if (!await _acquireSingleInstance()) {
    AppLogger.info('检测到已有实例在运行，本次启动退出');
    await AppLogger.shutdown();
    runApp(const _AlreadyRunningApp());
    return;
  }
  // 拿到锁才能确定没有别的实例在用临时文件：清干净上次崩溃遗留
  AppPaths.sweepTempAggressive();
  AppConfig config;
  try {
    config = await ConfigStore.instance.load();
  } catch (e, st) {
    AppLogger.error('配置初始化失败，使用默认配置', e, st);
    config = AppConfig();
  }
  // 开关 / 级别 / 「关闭后仍保留错误」都来自配置，启动即生效
  AppLogger.configure(
    on: config.logEnabled,
    level: logLevelFromName(config.logLevel),
    keepErrors: config.logKeepErrors,
  );
  runApp(TtsReaderApp(controller: ReaderController()));
}

class _AlreadyRunningApp extends StatelessWidget {
  const _AlreadyRunningApp();
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: iosThemeData(IosPalette.from(0xFFF6F1E7)),
      home: Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: const [
              Icon(Icons.info_outline, size: 40),
              SizedBox(height: 12),
              Text('TTS Reader 已经在运行了', style: TextStyle(fontSize: 15)),
              SizedBox(height: 6),
              Text('请切换到已打开的窗口；本窗口可直接关闭。', style: TextStyle(fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }
}

class TtsReaderApp extends StatefulWidget {
  final ReaderController controller;
  const TtsReaderApp({super.key, required this.controller});
  @override
  State<TtsReaderApp> createState() => _TtsReaderAppState();
}

class _TtsReaderAppState extends State<TtsReaderApp> with WidgetsBindingObserver {
  Timer? _flushTimer;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 兜底：Windows 关闭窗口不一定会走生命周期回调，定时把位置/配置/日志刷下去。
    // ConfigStore 内部有脏检查，内容没变不会真的写盘。
    _flushTimer = Timer.periodic(const Duration(seconds: 10), (_) => _flush());
  }

  @override
  void dispose() {
    _flushTimer?.cancel();
    _flush();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _flush() {
    try {
      widget.controller.flushPosition();
      unawaited(AppLogger.flushNow());
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _flush();
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = IosPalette.from(widget.controller.config.bgColor);
    return MaterialApp(
      title: 'TTS 朗读器',
      debugShowCheckedModeBanner: false,
      theme: iosThemeData(palette),
      home: HomePage(controller: widget.controller),
    );
  }
}
