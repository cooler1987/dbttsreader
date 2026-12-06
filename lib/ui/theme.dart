part of '../ui.dart';

// ============================================================================
// theme.dart —— 设计令牌 + 主题
// 目标：苹果 App 的观感（圆角、分组列表、发丝线、系统蓝、毛玻璃），
// 但不把交互换成 Cupertino：这是 Windows 桌面应用，右键/滚轮/悬停/快捷键都还要用。
// 所有颜色都从用户自选的阅读背景派生，避免"苹果风"和"自选背景/文字色"打架。
// ============================================================================

/// iOS 记法（近似）：页面背景 #F2F2F7 / 卡片 #FFFFFF / 分隔线 0.5px / 强调 #007AFF
class IosPalette {
  final bool dark;
  final Color page;
  final Color grouped;
  final Color card;
  final Color separator;
  final Color label;
  final Color secondary;
  final Color tertiary;
  final Color fill;
  final Color accent;
  final Color danger;
  final Color success;
  final Color shadow;

  const IosPalette({
    required this.dark,
    required this.page,
    required this.grouped,
    required this.card,
    required this.separator,
    required this.label,
    required this.secondary,
    required this.tertiary,
    required this.fill,
    required this.accent,
    required this.danger,
    required this.success,
    required this.shadow,
  });

  /// 从阅读背景色派生一整套令牌：背景越暗，卡片越亮；文字色始终保证对比度
  factory IosPalette.from(int bgArgb) {
    final dark = luminanceOf(bgArgb) < 0.42;
    final labelArgb = contrastTextOn(bgArgb);
    return IosPalette(
      dark: dark,
      page: Color(bgArgb),
      grouped: dark
          ? Color(blendColor(0xFF000000, bgArgb, 0.22))
          : Color(blendColor(0xFF000000, bgArgb, 0.05)),
      card: dark
          ? Color(blendColor(0xFFFFFFFF, bgArgb, 0.10))
          : Color(blendColor(0xFFFFFFFF, bgArgb, 0.94)),
      separator: Color(labelArgb).withAlpha(dark ? 46 : 28),
      label: Color(labelArgb),
      secondary: Color(labelArgb).withAlpha(dark ? 170 : 150),
      tertiary: Color(labelArgb).withAlpha(dark ? 120 : 110),
      fill: dark
          ? Color(blendColor(0xFFFFFFFF, bgArgb, 0.08))
          : Color(blendColor(0xFFFFFFFF, bgArgb, 0.86)),
      accent: const Color(0xFF0A84FF),
      danger: const Color(0xFFFF453A),
      success: const Color(0xFF32D74B),
      shadow: Colors.black.withAlpha(dark ? 70 : 26),
    );
  }

  static IosPalette of(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IosPalette.from(scheme.surface.computeLuminance() > 0.5
        ? 0xFFF6F1E7
        : 0xFF1C1C1E);
  }
}

TextStyle iosLargeTitle(IosPalette p) => TextStyle(
      fontSize: 26,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.4,
      color: p.label,
    );

TextStyle iosTitle(IosPalette p) => TextStyle(
      fontSize: 18,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.2,
      color: p.label,
    );

TextStyle iosHeadline(IosPalette p) => TextStyle(
      fontSize: 15,
      fontWeight: FontWeight.w600,
      color: p.label,
    );

TextStyle iosBody(IosPalette p) => TextStyle(fontSize: 13.5, height: 1.4, color: p.label);

TextStyle iosCaption(IosPalette p) => TextStyle(fontSize: 11.5, height: 1.35, color: p.secondary);

TextStyle iosFootnote(IosPalette p) => TextStyle(fontSize: 10.5, height: 1.35, color: p.tertiary);

/// 全局主题：Material 3 的骨架 + iOS 的配色/圆角/无墨水扩散
ThemeData iosThemeData(IosPalette p) {
  final base = ThemeData(
    useMaterial3: true,
    brightness: p.dark ? Brightness.dark : Brightness.light,
    colorScheme: ColorScheme.fromSeed(
      seedColor: p.accent,
      brightness: p.dark ? Brightness.dark : Brightness.light,
    ).copyWith(surface: p.card, error: p.danger),
    scaffoldBackgroundColor: p.page,
    splashFactory: NoSplash.splashFactory,
    visualDensity: VisualDensity.standard,
  );
  final text = base.textTheme.apply(
    bodyColor: p.label,
    displayColor: p.label,
    fontFamilyFallback: const <String>['SF Pro Text', 'SF Pro Display', 'PingFang SC', 'Segoe UI', 'Microsoft YaHei'],
  );
  return base.copyWith(
    textTheme: text,
    dividerTheme: DividerThemeData(color: p.separator, thickness: 0.5, space: 0.5),
    dialogTheme: DialogTheme(
      backgroundColor: p.grouped,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
    ),
    cardTheme: CardTheme(
      color: p.card,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: p.fill,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      hintStyle: TextStyle(fontSize: 12, color: p.tertiary),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: p.accent.withAlpha(120), width: 1),
      ),
    ),
    sliderTheme: SliderThemeData(
      trackHeight: 3,
      activeTrackColor: p.accent,
      inactiveTrackColor: p.separator,
      thumbColor: Colors.white,
      overlayShape: SliderComponentShape.noOverlay,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8, elevation: 2),
      valueIndicatorColor: p.accent,
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: p.card,
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      contentTextStyle: TextStyle(fontSize: 12.5, color: p.label),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thickness: WidgetStateProperty.all(5),
      radius: const Radius.circular(3),
      thumbColor: WidgetStateProperty.all(p.secondary.withAlpha(90)),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: p.card.withAlpha(240),
        borderRadius: BorderRadius.circular(8),
      ),
      textStyle: TextStyle(fontSize: 11, color: p.label),
    ),
    cupertinoOverrideTheme: CupertinoThemeData(
      brightness: p.dark ? Brightness.dark : Brightness.light,
      primaryColor: p.accent,
      textTheme: CupertinoTextThemeData(
        textStyle: TextStyle(fontSize: 13.5, color: p.label),
      ),
    ),
  );
}
