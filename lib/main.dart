// ============================================================================
// main.dart —— 入口：初始化 → 读配置 → 启动；退出前强制落盘（位置/配置/日志）
// ============================================================================

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused) {
      // 切到后台/失焦时先把断点与配置刷下去，进程被杀也不丢
      widget.controller.flushPosition();
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    try {
      widget.controller.flushPosition();
      await ConfigStore.instance.saveNow();
      await AppLogger.flushNow();
      await AppLogger.shutdown();
    } catch (_) {}
    return AppExitResponse.exit;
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
