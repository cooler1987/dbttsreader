// ============================================================================
// ui.dart —— 界面层入口（library）
// 只保留 import 与 part 声明；具体界面按「屏幕区域 / 对话框」拆到 ui/ 目录下。
// 拆分原则：单文件只放一类内容，超过 700 行再拆，不按类拆成碎文件。
// 依赖：core / engine / parser / player
// ============================================================================
library ui;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import 'core.dart';
import 'engine.dart';
import 'parser.dart';
import 'player.dart';

part 'ui/theme.dart';
part 'ui/kit.dart';
part 'ui/home_page.dart';
part 'ui/voice_center.dart';
part 'ui/settings.dart';
part 'ui/engine_editor.dart';
part 'ui/export_sheet.dart';
