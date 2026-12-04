import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import 'screens/home_screen.dart';
import 'theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Required once so the export foreground service can talk to the UI
  // isolate (see ExportForeground). Best-effort: exports still run if
  // the service itself fails to start.
  FlutterForegroundTask.initCommunicationPort();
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
