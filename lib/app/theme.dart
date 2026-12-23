import 'package:flutter/material.dart';

ThemeData buildNoterrTheme(Brightness brightness) {
  final isDark = brightness == Brightness.dark;
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF007AFF),
    brightness: brightness,
    surface: isDark ? const Color(0xFF1C1C1E) : const Color(0xFFF5F5F7),
    surfaceContainerLowest: isDark ? const Color(0xFF29292C) : Colors.white,
    surfaceContainerLow:
        isDark ? const Color(0xFF242426) : const Color(0xFFFAFAFC),
    surfaceContainer:
        isDark ? const Color(0xFF303033) : const Color(0xFFEEEEF1),
    surfaceContainerHigh:
        isDark ? const Color(0xFF363639) : const Color(0xFFE8E8ED),
    surfaceContainerHighest:
        isDark ? const Color(0xFF404044) : const Color(0xFFE3E3E8),
    onSurface: isDark ? const Color(0xFFF5F5F7) : const Color(0xFF1D1D1F),
    onSurfaceVariant:
        isDark ? const Color(0xFFB6B6BD) : const Color(0xFF62626A),
    outline: isDark ? const Color(0xFF77777E) : const Color(0xFFA9A9B0),
    outlineVariant: isDark ? const Color(0xFF49494E) : const Color(0xFFDBDBE0),
    primary: isDark ? const Color(0xFF55A7FF) : const Color(0xFF006DDF),
    onPrimary: isDark ? const Color(0xFF05192C) : Colors.white,
    primaryContainer:
        isDark ? const Color(0xFF183556) : const Color(0xFFE7F2FF),
    onPrimaryContainer:
        isDark ? const Color(0xFFC6E3FF) : const Color(0xFF004A9A),
  );

  final baseText = TextTheme(
    displayLarge: TextStyle(
        color: scheme.onSurface,
        fontWeight: FontWeight.w300,
        letterSpacing: -1),
    displayMedium: TextStyle(
        color: scheme.onSurface,
        fontWeight: FontWeight.w300,
        letterSpacing: -0.5),
    headlineLarge:
        TextStyle(color: scheme.onSurface, fontWeight: FontWeight.w600),
    headlineMedium:
        TextStyle(color: scheme.onSurface, fontWeight: FontWeight.w600),
    titleLarge: TextStyle(
        color: scheme.onSurface, fontWeight: FontWeight.w600, fontSize: 21),
    titleMedium: TextStyle(
        color: scheme.onSurface, fontWeight: FontWeight.w500, fontSize: 15),
    titleSmall: TextStyle(
        color: scheme.onSurfaceVariant,
        fontWeight: FontWeight.w500,
        fontSize: 13),
    bodyLarge: TextStyle(color: scheme.onSurface, fontSize: 14, height: 1.6),
    bodyMedium: TextStyle(color: scheme.onSurface, fontSize: 14, height: 1.45),
    bodySmall:
        TextStyle(color: scheme.onSurfaceVariant, fontSize: 13, height: 1.45),
    labelLarge: TextStyle(
        color: scheme.primary, fontWeight: FontWeight.w600, fontSize: 13),
    labelMedium: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
    labelSmall: TextStyle(
        color: scheme.onSurfaceVariant, fontSize: 11, letterSpacing: 0.5),
  );

  return ThemeData(
    brightness: brightness,
    colorScheme: scheme,
    useMaterial3: true,
    scaffoldBackgroundColor: scheme.surface,
    textTheme: baseText,

    // ── AppBar ──────────────────────────────────────────────────────────────
    appBarTheme: AppBarTheme(
      backgroundColor: scheme.surfaceContainerLow,
      actionsPadding: const EdgeInsets.only(right: 12),
      centerTitle: false,
      foregroundColor: scheme.onSurface,
      elevation: 0,
      scrolledUnderElevation: 0,
      shadowColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      titleTextStyle: TextStyle(
        color: scheme.onSurface,
        fontSize: 16,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.2,
      ),
      iconTheme: IconThemeData(color: scheme.onSurfaceVariant, size: 20),
      actionsIconTheme: IconThemeData(color: scheme.onSurfaceVariant, size: 20),
      shape: Border(
        bottom: BorderSide(
          color: scheme.outlineVariant,
          width: 1,
        ),
      ),
    ),

    // ── Cards ────────────────────────────────────────────────────────────────
    cardTheme: CardThemeData(
      elevation: 0,
      color: scheme.surfaceContainerLow,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(9),
        side: BorderSide(color: scheme.outlineVariant, width: 1),
      ),
    ),

    // ── Inputs ───────────────────────────────────────────────────────────────
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: scheme.surfaceContainerLowest,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      hintStyle: TextStyle(
          color: scheme.onSurfaceVariant.withValues(alpha: 0.86), fontSize: 13),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(9),
        borderSide: BorderSide(color: scheme.outlineVariant),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(9),
        borderSide: BorderSide(color: scheme.outlineVariant),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(9),
        borderSide: BorderSide(color: scheme.primary, width: 1.5),
      ),
    ),

    // ── Buttons ──────────────────────────────────────────────────────────────
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: scheme.primary,
        foregroundColor: scheme.onPrimary,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: scheme.primary,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        textStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 13),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: scheme.primary,
        side: BorderSide(color: scheme.primary.withValues(alpha: 0.6)),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        textStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 13),
      ),
    ),

    // ── FAB ─────────────────────────────────────────────────────────────────
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: scheme.primary,
      foregroundColor: scheme.onPrimary,
      elevation: 2,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),

    // ── Dialogs ──────────────────────────────────────────────────────────────
    dialogTheme: DialogThemeData(
      backgroundColor: scheme.surfaceContainerLowest,
      constraints: const BoxConstraints(maxWidth: 520),
      surfaceTintColor: Colors.transparent,
      elevation: 18,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      titleTextStyle: TextStyle(
        color: scheme.onSurface,
        fontSize: 16,
        fontWeight: FontWeight.w600,
      ),
    ),

    // ── Snackbar ─────────────────────────────────────────────────────────────
    snackBarTheme: SnackBarThemeData(
      backgroundColor:
          isDark ? const Color(0xFF313244) : const Color(0xFF4c4f69),
      contentTextStyle: const TextStyle(color: Color(0xFFcdd6f4), fontSize: 13),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      actionTextColor: const Color(0xFF93CAFF),
    ),

    // ── ListTile ─────────────────────────────────────────────────────────────
    listTileTheme: ListTileThemeData(
      iconColor: scheme.onSurfaceVariant,
      textColor: scheme.onSurface,
      subtitleTextStyle:
          TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
    ),

    // ── Checkbox ─────────────────────────────────────────────────────────────
    checkboxTheme: CheckboxThemeData(
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return scheme.primary;
        return Colors.transparent;
      }),
      checkColor: WidgetStateProperty.all(scheme.onPrimary),
      side: BorderSide(color: scheme.outline, width: 1.5),
      shape: const CircleBorder(),
    ),

    // ── Divider ──────────────────────────────────────────────────────────────
    dividerTheme: DividerThemeData(
      color: scheme.outlineVariant,
      thickness: 1,
      space: 1,
    ),

    // ── BottomSheet ──────────────────────────────────────────────────────────
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: scheme.surfaceContainerLowest,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
      ),
      dragHandleColor: scheme.outlineVariant,
    ),

    // ── Switch ───────────────────────────────────────────────────────────────
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) =>
          states.contains(WidgetState.selected)
              ? scheme.primary
              : scheme.outline),
      trackColor: WidgetStateProperty.resolveWith((states) =>
          states.contains(WidgetState.selected)
              ? scheme.primary.withValues(alpha: 0.3)
              : scheme.outlineVariant),
    ),

    // ── Icon ─────────────────────────────────────────────────────────────────
    iconTheme: IconThemeData(color: scheme.onSurfaceVariant, size: 20),
  );
}
