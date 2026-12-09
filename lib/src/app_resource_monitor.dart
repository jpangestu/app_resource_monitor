import 'dart:async';
import 'dart:math' as math;

import 'app_resource_monitor_platform_interface.dart';
import 'resource_metrics.dart';

/// Cross-platform interface for monitoring current process CPU, GPU, and memory usage.
abstract interface class AppResourceMonitor {
  /// The shared platform instance for app-wide monitoring.
  static AppResourceMonitor get instance => AppResourceMonitorPlatform.instance;

  /// Captures a snapshot of all current resource metrics from the shared [instance].
  static ResourceMetrics snapshot() => instance.snapshot();

  /// Returns a stream of [ResourceMetrics] emitted at the given [interval]
  /// from the shared [instance].
  ///
  /// If [emitImmediately] is `true` (default), an initial snapshot is emitted
  /// immediately upon subscription before starting periodic emissions.
  ///
  /// Throws an [ArgumentError] if [interval] is less than or equal to [Duration.zero].
  ///
  /// Note: Multiple listeners on the shared singleton stream share the same
  /// CPU/GPU sampling baseline. Create a dedicated `AppResourceMonitor()`
  /// instance when independent polling intervals are needed.
  static Stream<ResourceMetrics> stream({
    Duration interval = const Duration(seconds: 1),
    bool emitImmediately = true,
  }) => instance.stream(interval: interval, emitImmediately: emitImmediately);

  /// Creates a new platform-specific resource monitor instance for the current operating system.
  factory AppResourceMonitor() => AppResourceMonitorPlatform.createNew();

  /// The percentage of total system CPU capacity consumed by this process
  /// across all logical cores over the latest sampling window (0.0 to 100.0).
  ///
  /// Matches Windows Task Manager's default CPU column.
  double get cpuUsagePercent;

  /// The percentage of total GPU capacity actively utilized by this process (0.0 to 100.0).
  ///
  /// Aggregates execution time across all GPU hardware engines (such as 3D, Compute, Copy/DMA,
  /// and Video Decode) associated with this process via Windows Performance Data Helper (PDH).
  double get gpuUsagePercent;

  /// Dedicated video memory (VRAM) used by this process.
  int get gpuVramBytes;

  /// Shared system RAM allocated for GPU resources used by this process in bytes.
  int get gpuSharedBytes;

  /// Private working set.
  /// Active private physical RAM used exclusively by this process in bytes.
  int get privateBytes;

  /// Resident Set Size/Working Set.
  /// Total physical RAM used by this process and the shared libraries that this process used in bytes.
  int get rssBytes;

  /// Virtual memory committed by the OS memory manager for this process in bytes.
  int get committedBytes;

  /// Total physical RAM installed on the machine in bytes.
  int get totalSystemRamBytes;

  /// Whether GPU monitoring is supported and active on this monitor.
  bool get isGpuSupported;

  /// Resets the differential baseline for CPU and GPU usage calculation.
  void resetBaseline();

  /// Releases native FFI memory and OS handles immediately.
  void dispose();
}

/// Convenience [MemorySize] wrappers and percentage calculations on [AppResourceMonitor].
extension AppResourceMonitorConversions on AppResourceMonitor {
  /// Dedicated video memory (VRAM) used by your app.
  MemorySize get gpuVram => MemorySize(gpuVramBytes);

  /// Shared system RAM allocated for GPU resources used by your app
  /// (e.g. on integrated GPUs or VRAM overflow).
  MemorySize get gpuShared => MemorySize(gpuSharedBytes);

  /// Active private physical RAM used exclusively by your app (Windows Task Manager "Memory").
  MemorySize get private => MemorySize(privateBytes);

  /// Total physical RAM used by your app and the shared libraries that your app uses.
  MemorySize get rss => MemorySize(rssBytes);

  /// Virtual memory committed by the OS memory manager for this process.
  MemorySize get committed => MemorySize(committedBytes);

  /// Total physical RAM installed on the machine.
  MemorySize get totalSystemRam => MemorySize(totalSystemRamBytes);

  /// Percentage of total system RAM used by your app's active private memory (0.0 to 100.0).
  double get memoryUsagePercent {
    if (totalSystemRamBytes <= 0) return 0.0;
    return ((privateBytes / totalSystemRamBytes) * 100.0).clamp(0.0, 100.0);
  }

  /// Percentage of total system RAM represented by your app's committed memory.
  ///
  /// Because committed virtual memory is backed by both physical RAM and the OS
  /// pagefile, this value may exceed `100.0`.
  double get committedMemoryUsagePercent {
    if (totalSystemRamBytes <= 0) return 0.0;
    return math.max(0.0, (committedBytes / totalSystemRamBytes) * 100.0);
  }

  /// Captures a snapshot of all current resource metrics.
  ResourceMetrics snapshot() {
    if (this case final AppResourceMonitorPlatform platform) {
      return platform.captureSnapshot();
    }
    return ResourceMetrics(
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

  /// Returns a stream of [ResourceMetrics] emitted at the given [interval].
  ///
  /// If [emitImmediately] is `true` (default), the stream emits an initial snapshot
  /// immediately upon subscription before starting periodic emissions.
  ///
  /// Throws an [ArgumentError] if [interval] is less than or equal to [Duration.zero].
  ///
  /// Note: Multiple listeners on the shared singleton stream share the same
  /// CPU/GPU sampling baseline. Create a dedicated `AppResourceMonitor()`
  /// instance when independent polling intervals are needed.
  Stream<ResourceMetrics> stream({
    Duration interval = const Duration(seconds: 1),
    bool emitImmediately = true,
  }) {
    if (interval <= Duration.zero) {
      throw ArgumentError.value(
        interval,
        'interval',
        'Polling interval must be greater than Duration.zero.',
      );
    }
    return _streamInternal(
      interval: interval,
      emitImmediately: emitImmediately,
    );
  }

  Stream<ResourceMetrics> _streamInternal({
    required Duration interval,
    required bool emitImmediately,
  }) async* {
    if (emitImmediately) {
      yield snapshot();
    }
    yield* Stream.periodic(interval, (_) => snapshot());
  }
}

/// Represents a memory size in bytes with zero runtime heap overhead.
///
/// In Dart 3, this [extension type] compiles directly to a primitive 64-bit [int]
/// while providing ergonomic unit getters ([kb], [mb], [gb], [tb]), comparison
/// operators, and [format].
extension type const MemorySize(int bytes) {
  /// Memory size in kilobytes (KiB: bytes / 1,024).
  double get kb => bytes / 1024.0;

  /// Memory size in megabytes (MiB: bytes / 1,048,576).
  double get mb => bytes / (1024.0 * 1024.0);

  /// Memory size in gigabytes (GiB: bytes / 1,073,741,824).
  double get gb => bytes / (1024.0 * 1024.0 * 1024.0);

  /// Memory size in terabytes (TiB: bytes / 1,099,511,627,776).
  double get tb => bytes / (1024.0 * 1024.0 * 1024.0 * 1024.0);

  /// Compares this memory size to [other] by raw byte count.
  int compareTo(MemorySize other) => bytes.compareTo(other.bytes);

  /// Returns `true` if this memory size is strictly smaller than [other].
  bool operator <(MemorySize other) => bytes < other.bytes;

  /// Returns `true` if this memory size is smaller than or equal to [other].
  bool operator <=(MemorySize other) => bytes <= other.bytes;

  /// Returns `true` if this memory size is strictly larger than [other].
  bool operator >(MemorySize other) => bytes > other.bytes;

  /// Returns `true` if this memory size is larger than or equal to [other].
  bool operator >=(MemorySize other) => bytes >= other.bytes;

  /// Returns the sum of this memory size and [other].
  MemorySize operator +(MemorySize other) => MemorySize(bytes + other.bytes);

  /// Returns the difference between this memory size and [other].
  MemorySize operator -(MemorySize other) => MemorySize(bytes - other.bytes);

  /// Formats the memory size into an auto-scaled human-readable string
  /// using binary 1,024-based units (e.g. `512 B`, `25.0 KB`, `214.2 MB`, `16.0 GB`).
  ///
  /// Negative byte values format as `'0 B'`. [decimals] must be between 0 and 20.
  String format({int decimals = 1}) {
    RangeError.checkValueInInterval(decimals, 0, 20, 'decimals');
    if (bytes <= 0) return '0 B';
    const base = 1024.0;
    if (bytes < base) return '$bytes B';

    const suffixes = ['KB', 'MB', 'GB', 'TB', 'PB'];
    var value = bytes.toDouble();
    var suffixIndex = -1;

    while (value >= base && suffixIndex < suffixes.length - 1) {
      value /= base;
      suffixIndex++;
    }

    final factor = math.pow(10, decimals);
    if ((value * factor).round() >= base * factor &&
        suffixIndex < suffixes.length - 1) {
      value /= base;
      suffixIndex++;
    }

    return '${value.toStringAsFixed(decimals)} ${suffixes[suffixIndex]}';
  }
}
