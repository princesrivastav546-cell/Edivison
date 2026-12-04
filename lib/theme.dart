import 'package:flutter/material.dart';

/// Edivison theme — VN's own light look: warm cream background, soft beige
/// cards, tan-brown accent, dark brown text. Clean and beginner friendly.
class EdivisonTheme {
  // Warm cream page background (from the VN reference mockup).
  static const Color background = Color(0xFFF6F1E9);
  static const Color surface = Colors.white;
  static const Color track = Color(0xFFEDE5D8);
  static const Color trackDark = Color(0xFFE3D8C6);

  // Tan-brown accent used for the active tool, buttons and highlights.
  static const Color accent = Color(0xFF9C7B54);
  static const Color accentDark = Color(0xFF7A5F3E);
  static const Color accentSoft = Color(0xFFF0E7D8);

  static const Color textDark = Color(0xFF2E2A26);
  static const Color textMuted = Color(0xFF8A7F72);
  static const Color textOnAccent = Colors.white;

  static ThemeData get light {
    return ThemeData(
      useMaterial3: true,
      scaffoldBackgroundColor: background,
      colorScheme: const ColorScheme.light(
        primary: accent,
        onPrimary: textOnAccent,
        surface: surface,
        onSurface: textDark,
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: background,
        elevation: 0,
        scrolledUnderElevation: 0,
        titleTextStyle: TextStyle(
          color: textDark,
          fontSize: 20,
          fontWeight: FontWeight.w700,
        ),
        iconTheme: IconThemeData(color: textDark),
      ),
      textTheme: const TextTheme(
        bodyMedium: TextStyle(color: textDark),
        bodyLarge: TextStyle(color: textDark),
        titleMedium: TextStyle(color: textDark, fontWeight: FontWeight.w600),
      ),
      sliderTheme: const SliderThemeData(
        activeTrackColor: accent,
        inactiveTrackColor: trackDark,
        thumbColor: accent,
        overlayColor: accentSoft,
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: accent,
          foregroundColor: textOnAccent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        ),
      ),
      snackBarTheme: const SnackBarThemeData(
        backgroundColor: textDark,
        contentTextStyle: TextStyle(color: Colors.white),
      ),
    );
  }
}
