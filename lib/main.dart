// ============================================================================
// main.dart —— 入口：初始化 → 读配置 → 启动；退出前强制落盘（位置/配置/日志）
// ============================================================================

import 'dart:async';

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

  runZonedGuarded(() async {
    final config = await ConfigStore.instance.load();
    AppLogger.setLevel(AppLogger.levelFromName(config.logLevel));
    runApp(TtsReaderApp(controller: ReaderController()));
  }, (error, stack) {
    AppLogger.error('未捕获异常', error, stack);
  });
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
