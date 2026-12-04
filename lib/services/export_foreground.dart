import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// Runs the export inside a foreground service so Android does not kill
/// it when the app is backgrounded, and shows a progress notification
/// (P0-5). The actual export work still runs in [HardwareExporter]; this
/// class only owns the service + notification lifecycle.
///
/// Usage (from the export UI):
/// ```dart
/// await ExportForeground.start(title: 'Exporting video…');
/// try {
///   await HardwareExporter.export(project,
///       onProgress: (p) => ExportForeground.updateProgress(p));
/// } finally {
///   await ExportForeground.stop();
/// }
/// ```
///
/// NOTE: `FlutterForegroundTask.initCommunicationPort()` must be called
/// once in `main()` before the service is started (see the
/// flutter_foreground_task docs). If it was not called, [start] still
/// tries to start the service and swallows the failure so an export is
/// never blocked by the notification service.
class ExportForeground {
  ExportForeground._();

  static const _channelId = 'edivison_export';
  static const _channelName = 'Video export';
  static const _serviceId = 1001;

  static bool _started = false;
  static bool _initialised = false;
  static String _title = 'Exporting video…';
  static double _lastProgress = 0;

  /// Starts the foreground service with a 0% progress notification.
  static Future<void> start({required String title}) async {
    _title = title;
    _lastProgress = 0;
    if (_started) return;
    try {
      if (!_initialised) {
        FlutterForegroundTask.init(
          androidNotificationOptions: AndroidNotificationOptions(
            channelId: _channelId,
            channelName: _channelName,
            channelDescription: 'Shows video export progress.',
            channelImportance: NotificationChannelImportance.LOW,
            priority: NotificationPriority.LOW,
            onlyAlertOnce: true,
          ),
          iosNotificationOptions: const IOSNotificationOptions(
            showNotification: true,
            playSound: false,
          ),
          foregroundTaskOptions: ForegroundTaskOptions(
            eventAction: ForegroundTaskEventAction.nothing(),
            autoRunOnBoot: false,
            allowWakeLock: true,
            allowWifiLock: false,
          ),
        );
        _initialised = true;
      }
      final result = await FlutterForegroundTask.startService(
        serviceId: _serviceId,
        notificationTitle: title,
        notificationText: 'Exporting… 0%',
        callback: _startCallback,
      );
      _started = result is ServiceRequestSuccess;
    } catch (_) {
      // Never block an export because the notification service failed.
      _started = false;
    }
  }

  /// Updates the progress notification. Throttled to whole-percent
  /// changes so the notification is not rewritten on every frame.
  static Future<void> updateProgress(double p) async {
    if (!_started) return;
    final pct = (p.clamp(0.0, 1.0).toDouble() * 100).round();
    if (pct == (_lastProgress * 100).round()) return;
    _lastProgress = p.clamp(0.0, 1.0).toDouble();
    try {
      await FlutterForegroundTask.updateService(
        notificationTitle: _title,
        notificationText: 'Exporting… $pct%',
      );
    } catch (_) {
      // Notification updates are best-effort.
    }
  }

  /// Stops the foreground service and removes the notification.
  static Future<void> stop() async {
    if (!_started) return;
    _started = false;
    try {
      await FlutterForegroundTask.stopService();
    } catch (_) {
      // Already stopped.
    }
  }

  /// Whether the export foreground service is currently running.
  static bool get isRunning => _started;
}

/// Top-level entry point for the foreground task isolate. Required by
/// flutter_foreground_task; the export itself needs no background work,
/// so the handler is a no-op (the notification is updated from the UI
/// isolate via [ExportForeground.updateProgress]).
@pragma('vm:entry-point')
void _startCallback() {
  FlutterForegroundTask.setTaskHandler(_ExportTaskHandler());
}

class _ExportTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}
