import 'dart:io' show Platform;

import 'app_resource_monitor.dart';
import 'resource_metrics.dart';
import 'windows/win_resource_monitor.dart';

/// The platform interface that all operating system monitors must implement.
///
/// Follows the standard platform interface pattern to decouple the public API
/// from native platform implementations and to enable mocking in tests.
abstract class AppResourceMonitorPlatform implements AppResourceMonitor {
  static AppResourceMonitorPlatform? _instance;
  static AppResourceMonitorPlatform? _defaultInstance;

  /// Whether this monitor instance has been disposed.
  bool get isDisposed => false;

  /// The active platform instance.
  ///
  /// Defaults to the native monitor for the current operating system.
  /// If the default singleton was disposed, a fresh instance is created automatically.
  /// Can be replaced with a mock or test double in unit tests:
  /// ```dart
  /// AppResourceMonitorPlatform.instance = MockResourceMonitorPlatform();
  /// ```
  static AppResourceMonitorPlatform get instance {
    if (_instance == null ||
        (identical(_instance, _defaultInstance) && _instance!.isDisposed)) {
      _defaultInstance = createNew();
      _instance = _defaultInstance;
    }
    return _instance!;
  }

  /// Sets the active platform instance (useful for unit testing).
  static set instance(AppResourceMonitorPlatform value) {
    _instance = value;
  }

  /// Creates a new platform-specific monitor instance for the current operating system.
  static AppResourceMonitorPlatform createNew() {
    if (Platform.isWindows) return WinResourceMonitor();
    throw UnsupportedError(
      'AppResourceMonitor is not supported on ${Platform.operatingSystem}.',
    );
  }

  @override
  bool get isGpuSupported => true;

  /// Captures a point-in-time [ResourceMetrics] snapshot.
  ResourceMetrics captureSnapshot() => ResourceMetrics(
    timestamp: DateTime.now(),
    cpuUsagePercent: cpuUsagePercent,
    gpu: isGpuSupported
        ? GpuSnapshot(
            usagePercent: gpuUsagePercent,
            vram: gpuVram,
            shared: gpuShared,
          )
        : null,
    memory: MemorySnapshot(
      private: private,
      rss: rss,
      committed: committed,
      totalSystem: totalSystemRam,
    ),
  );
}
