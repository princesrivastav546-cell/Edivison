import 'package:flutter/material.dart';

import 'screens/home_screen.dart';
import 'theme.dart';

void main() {
  runApp(const EdivisonApp());
}

/// Edivison — a simple, VN-style video editor for Android.
/// Free, no account, no watermark. All editing happens on the phone.
class EdivisonApp extends StatelessWidget {
  const EdivisonApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Edivison',
      debugShowCheckedModeBanner: false,
      theme: EdivisonTheme.light,
      home: const HomeScreen(),
    );
  }
}
