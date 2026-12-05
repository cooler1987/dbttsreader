// ============================================================================
// main.dart —— 入口：初始化 → 读配置 → 启动；退出前强制落盘（位置/配置/日志）
// ============================================================================

import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';

import 'core.dart';
import 'player.dart';
import 'ui.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await AppPaths.init();
  await AppLogger.init();
  AppLogger.info(
    '启动 TtsReader · 数据目录 ${AppPaths.root.path} · ${AppPaths.portable ? '绿色版' : '用户目录回退'}',
  );

  FlutterError.onError = (details) {
    AppLogger.error('Flutter 异常', details.exception, details.stack);
    FlutterError.presentError(details);
  };
  // 不用 runZonedGuarded 包住 ensureInitialized，避免 zone mismatch 警告
  PlatformDispatcher.instance.onError = (error, stack) {
    AppLogger.error('未捕获异常', error, stack);
    return true;
  };

  final lock = await InstanceLock.acquire();
  if (lock == null) {
    AppLogger.info('检测到已有实例在运行，本次退出');
    runApp(const _SingleInstanceApp());
    return;
  }

  final config = await ConfigStore.instance.load();
  AppLogger.setLevel(AppLogger.levelFromName(config.logLevel));
  runApp(TtsReaderApp(controller: ReaderController()));
}

/// 单实例互斥：双开共享 config.json 会 last-write-wins 互相覆盖进度
class InstanceLock {
  static Future<RandomAccessFile?> acquire() async {
    try {
      final f = File('${AppPaths.configDir.path}${Platform.pathSeparator}instance.lock');
      final raf = await f.open(mode: FileMode.append);
      try {
        await raf.lock(FileLock.exclusive);
        return raf;
      } catch (_) {
        await raf.close();
        return null;
      }
    } catch (e) {
      AppLogger.debug('单实例锁创建失败，继续启动', '$e');
      return null;
    }
  }
}

class _SingleInstanceApp extends StatelessWidget {
  const _SingleInstanceApp();

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.info_outline, size: 42),
              const SizedBox(height: 12),
              const Text('已有一个 TTS 朗读器在运行', style: TextStyle(fontSize: 16)),
              const SizedBox(height: 6),
              const Text('为避免两份配置互相覆盖阅读进度，请先关闭另一个窗口。',
                  style: TextStyle(fontSize: 12.5, color: Colors.black54)),
              const SizedBox(height: 16),
              FilledButton(onPressed: () => exit(0), child: const Text('退出')),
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
    // 兜底：Windows 关闭窗口不一定会走生命周期回调，定时把位置/配置/日志刷下去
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
      AppLogger.flushNow();
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 失焦、隐藏、后台、即将退出时都先落盘，进程被杀也不丢断点
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _flush();
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TTS 朗读器',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFF6C7A89),
        visualDensity: VisualDensity.compact,
        splashFactory: InkRipple.splashFactory,
      ),
      home: HomePage(controller: widget.controller),
    );
  }
}
