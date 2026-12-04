// ============================================================================
// main.dart —— 启动入口：便携目录 → 日志 → 配置 → 界面
// ============================================================================

import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';

import 'core.dart';
import 'player.dart';
import 'ui.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 日志必须最先可用，保证启动期崩溃也能落盘
  await AppPaths.init();
  await AppLogger.init();
  AppLogger.info('启动：${AppPaths.root.path}（${AppPaths.portable ? "绿色便携" : "用户目录"}）');

  FlutterError.onError = (details) {
    AppLogger.error('Flutter 异常', details.exception, details.stack);
    FlutterError.presentError(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    AppLogger.error('未捕获异常', error, stack);
    return true;
  };

  final config = await ConfigStore.instance.load();
  AppLogger.setLevel(AppLogger.levelFromName(config.logLevel));

  final controller = ReaderController(config);
  runApp(TtsReaderApp(controller: controller));
}

class TtsReaderApp extends StatelessWidget {
  final ReaderController controller;
  const TtsReaderApp({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    final seed = Color(controller.config.bgColor);
    return MaterialApp(
      title: 'TTS 朗读器',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed.computeLuminance() > 0.6 ? const Color(0xFF7A5B2E) : seed,
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: const Color(0xFFF3F1ED),
        fontFamilyFallback: const ['Microsoft YaHei', 'Segoe UI', 'PingFang SC'],
      ),
      home: HomePage(controller: controller),
    );
  }
}
//（注：内容由AI生成）
