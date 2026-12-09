import 'package:app_resource_monitor/app_resource_monitor.dart';
import 'package:test/test.dart';

final class _MockPlatformMonitor extends AppResourceMonitorPlatform {
  _MockPlatformMonitor({this.gpuSupported = true});

  final bool gpuSupported;

  @override
  bool get isGpuSupported => gpuSupported;

  @override
  double get cpuUsagePercent => 42.0;

  @override
  double get gpuUsagePercent => 17.5;

  @override
  int get gpuVramBytes => 64 * 1024 * 1024; // 64 MB

  @override
  int get gpuSharedBytes => 32 * 1024 * 1024; // 32 MB

  @override
  int get privateBytes => 100 * 1024 * 1024; // 100 MB

  @override
  int get rssBytes => 150 * 1024 * 1024; // 150 MB

  @override
  int get committedBytes => 120 * 1024 * 1024; // 120 MB

  @override
  int get totalSystemRamBytes => 1024 * 1024 * 1024 * 16; // 16 GB

  @override
  void resetBaseline() {}

  @override
  void dispose() {}
}

int _busySpin(int durationMs) {
  final sw = Stopwatch()..start();
  var acc = 0;
  while (sw.elapsedMilliseconds < durationMs) {
    for (var i = 0; i < 10000; i++) {
      acc = (acc + i * 7) & 0xFFFFFF;
    }
  }
  return acc;
}

void main() {
  group('MemorySize (Extension Type)', () {
    test('calculates correct conversions and formats', () {
      const size = MemorySize(1024 * 1024 * 512); // 512 MB
      expect(size.bytes, equals(536870912));
      expect(size.kb, equals(524288.0));
      expect(size.mb, equals(512.0));
      expect(size.gb, equals(0.5));
      expect(size.tb, equals(0.5 / 1024.0));
      expect(size.format(), equals('512.0 MB'));
      expect(size.format(decimals: 0), equals('512 MB'));
      expect(size.format(decimals: 2), equals('512.00 MB'));
    });

    test('formats across different scales in binary 1024 units', () {
      expect(const MemorySize(0).format(), equals('0 B'));
      expect(const MemorySize(500).format(), equals('500 B'));
      expect(const MemorySize(1024 * 25).format(), equals('25.0 KB'));
      expect(const MemorySize(1024 * 1024 * 150).format(), equals('150.0 MB'));
      expect(
        const MemorySize(1024 * 1024 * 1024 * 16).format(),
        equals('16.0 GB'),
      );
      expect(
        const MemorySize(1024 * 1024 * 1024 * 1024 * 2).format(),
        equals('2.0 TB'),
      );
      expect(
        const MemorySize(1024 * 1024 * 1024 * 1024 * 1024 * 3).format(),
        equals('3.0 PB'),
      );
    });

    test(
      'handles rounding boundaries, negative values, and decimals validation',
      () {
        expect(const MemorySize(1023).format(), equals('1023 B'));
        expect(const MemorySize(1024).format(), equals('1.0 KB'));
        expect(const MemorySize(1024 * 1024 - 1).format(), equals('1.0 MB'));
        expect(const MemorySize(-500).format(), equals('0 B'));
        expect(
          () => const MemorySize(1024).format(decimals: -1),
          throwsRangeError,
        );
        expect(
          () => const MemorySize(1024).format(decimals: 21),
          throwsRangeError,
        );
      },
    );

    test(
      'supports compareTo, sorting, and arithmetic/comparison operators',
      () {
        const a = MemorySize(1024);
        const b = MemorySize(2048);
        const c = MemorySize(1024);

        expect(a < b, isTrue);
        expect(a <= c, isTrue);
        expect(b > a, isTrue);
        expect(b >= a, isTrue);
        expect(a + b, equals(const MemorySize(3072)));
        expect(b - a, equals(const MemorySize(1024)));
        expect(a.compareTo(b), lessThan(0));
        expect(b.compareTo(a), greaterThan(0));
        expect(a.compareTo(c), equals(0));

        final list = [b, a, const MemorySize(512)];
        list.sort((x, y) => x.compareTo(y));
        expect(
          list,
          equals(const [MemorySize(512), MemorySize(1024), MemorySize(2048)]),
        );
      },
    );
  });

  group('ResourceMetrics, MemorySnapshot & GpuSnapshot', () {
    test('creates models with accurate metrics and percentages', () {
      final now = DateTime.now();
      final memory = MemorySnapshot(
        private: const MemorySize(1024 * 1024 * 100),
        rss: const MemorySize(1024 * 1024 * 150),
        committed: const MemorySize(1024 * 1024 * 120),
        totalSystem: const MemorySize(1024 * 1024 * 1024 * 16),
      );
      const gpu = GpuSnapshot(
        usagePercent: 12.0,
        vram: MemorySize(1024 * 1024 * 64),
        shared: MemorySize(1024 * 1024 * 32),
      );

      final snapshot = ResourceMetrics(
        timestamp: now,
        cpuUsagePercent: 25.5,
        gpu: gpu,
        memory: memory,
      );

      // Verify ResourceMetrics properties
      expect(snapshot.timestamp, equals(now));
      expect(snapshot.cpuUsagePercent, equals(25.5));
      expect(snapshot.gpu?.usagePercent, equals(12.0));
      expect(snapshot.gpu?.vram.mb, equals(64.0));
      expect(snapshot.gpu?.shared.mb, equals(32.0));
      expect(snapshot.gpu?.total.mb, equals(96.0));
      expect(snapshot.toString(), startsWith('ResourceMetrics('));
      expect(snapshot.toString(), contains('cpu: 25.5%'));
      expect(snapshot.toString(), contains('gpu: 12.0%'));
      expect(snapshot.toString(), contains('vram: 64.0 MB'));
      expect(gpu.toString(), contains('vram: 64.0 MB'));

      // Verify MemorySnapshot properties & percentages
      expect(memory.private.mb, equals(100.0));
      expect(memory.rss.mb, equals(150.0));
      expect(memory.committed.mb, equals(120.0));
      expect(memory.totalSystem.gb, equals(16.0));
      expect(memory.usagePercent, closeTo(0.61, 0.01));
      expect(memory.committedUsagePercent, closeTo(0.73, 0.01));
      expect(memory.toString(), contains('private: 100.0 MB'));

      // Value equality & inequality
      final sameSnapshot = ResourceMetrics(
        timestamp: now,
        cpuUsagePercent: 25.5,
        gpu: gpu,
        memory: memory,
      );
      expect(snapshot, equals(sameSnapshot));
      expect(snapshot.hashCode, equals(sameSnapshot.hashCode));

      expect(
        snapshot,
        isNot(
          equals(
            ResourceMetrics(
              timestamp: now,
              cpuUsagePercent: 30.0,
              gpu: gpu,
              memory: memory,
            ),
          ),
        ),
      );
      expect(
        gpu,
        isNot(
          equals(
            const GpuSnapshot(
              usagePercent: 15.0,
              vram: MemorySize(1024 * 1024 * 64),
              shared: MemorySize(1024 * 1024 * 32),
            ),
          ),
        ),
      );
      expect(
        memory,
        isNot(
          equals(
            const MemorySnapshot(
              private: MemorySize(1024 * 1024 * 200),
              rss: MemorySize(1024 * 1024 * 150),
              committed: MemorySize(1024 * 1024 * 120),
              totalSystem: MemorySize(1024 * 1024 * 1024 * 16),
            ),
          ),
        ),
      );
    });

    test(
      'committedUsagePercent can exceed 100% when committed exceeds RAM',
      () {
        const memory = MemorySnapshot(
          private: MemorySize(1024 * 1024 * 1024 * 8),
          rss: MemorySize(1024 * 1024 * 1024 * 10),
          committed: MemorySize(1024 * 1024 * 1024 * 24),
          totalSystem: MemorySize(1024 * 1024 * 1024 * 16),
        );
        expect(memory.committedUsagePercent, closeTo(150.0, 0.001));
      },
    );

    test('handles null GPU gracefully', () {
      final snapshot = ResourceMetrics(
        timestamp: DateTime.now(),
        cpuUsagePercent: 5.0,
        gpu: null,
        memory: const MemorySnapshot(
          private: MemorySize(0),
          rss: MemorySize(0),
          committed: MemorySize(0),
          totalSystem: MemorySize(0),
        ),
      );

      expect(snapshot.gpu, isNull);
      expect(snapshot.toString(), contains('gpu: N/A'));
      expect(snapshot.toString(), contains('vram: N/A'));
      expect(snapshot.memory.usagePercent, equals(0.0));
    });
  });

  group('AppResourceMonitor', () {
    test(
      'provides accurate process resources and memory invariants on platform',
      () {
        final monitor = AppResourceMonitor();
        addTearDown(monitor.dispose);

        // Verify system RAM
        expect(monitor.totalSystemRamBytes, greaterThan(0));
        expect(monitor.totalSystemRam.format(), isNotEmpty);
        expect(monitor.totalSystemRam.gb, greaterThan(0.0));

        // Verify memory properties & invariants
        expect(monitor.privateBytes, greaterThan(0));
        expect(monitor.private.format(), isNotEmpty);
        expect(monitor.private.mb, greaterThan(0.0));

        expect(monitor.rssBytes, greaterThanOrEqualTo(monitor.privateBytes));
        expect(monitor.rss.format(), isNotEmpty);
        expect(monitor.rss.mb, greaterThan(0.0));

        expect(
          monitor.privateBytes,
          lessThanOrEqualTo(monitor.totalSystemRamBytes),
        );

        expect(monitor.committedBytes, greaterThan(0));
        expect(monitor.committed.format(), isNotEmpty);

        // Verify percentages
        expect(monitor.memoryUsagePercent, inInclusiveRange(0.0, 100.0));
        expect(monitor.committedMemoryUsagePercent, greaterThanOrEqualTo(0.0));

        // Verify CPU & GPU percentages
        expect(monitor.cpuUsagePercent, inInclusiveRange(0.0, 100.0));
        expect(monitor.gpuUsagePercent, inInclusiveRange(0.0, 100.0));

        // Verify VRAM getters
        expect(monitor.gpuVramBytes, greaterThanOrEqualTo(0));
        expect(monitor.gpuVram.bytes, greaterThanOrEqualTo(0));
        expect(monitor.gpuSharedBytes, greaterThanOrEqualTo(0));
        expect(monitor.gpuShared.bytes, greaterThanOrEqualTo(0));

        // Verify snapshot()
        final snapshot = monitor.snapshot();
        expect(snapshot.cpuUsagePercent, inInclusiveRange(0.0, 100.0));
        if (monitor.isGpuSupported) {
          expect(snapshot.gpu, isNotNull);
          expect(snapshot.gpu!.usagePercent, inInclusiveRange(0.0, 100.0));
        } else {
          expect(snapshot.gpu, isNull);
        }
        expect(snapshot.memory.private.bytes, greaterThan(0));
        expect(snapshot.memory.totalSystem.bytes, greaterThan(0));
      },
    );

    test(
      'measures real CPU load and clears cached metrics on resetBaseline()',
      () {
        final monitor = AppResourceMonitor();
        addTearDown(monitor.dispose);

        monitor.resetBaseline();
        final result = _busySpin(150);
        expect(result, greaterThanOrEqualTo(0));

        final cpu = monitor.cpuUsagePercent;
        expect(cpu, greaterThan(0.0));
        expect(cpu, lessThanOrEqualTo(100.0));

        monitor.resetBaseline();
        expect(monitor.cpuUsagePercent, equals(0.0));
        expect(monitor.gpuUsagePercent, equals(0.0));
      },
    );

    test('dispose() is idempotent and clears getters cleanly', () {
      final monitor = AppResourceMonitor();
      monitor.dispose();
      monitor.dispose();

      expect(monitor.isGpuSupported, isFalse);
      expect(monitor.cpuUsagePercent, equals(0.0));
      expect(monitor.gpuUsagePercent, equals(0.0));
      expect(monitor.gpuVramBytes, equals(0));
      expect(monitor.gpuSharedBytes, equals(0));
      expect(monitor.privateBytes, equals(0));
      expect(monitor.rssBytes, equals(0));
      expect(monitor.committedBytes, equals(0));
      expect(monitor.totalSystemRamBytes, equals(0));

      final postDisposeSnapshot = monitor.snapshot();
      expect(postDisposeSnapshot.gpu, isNull);
      expect(postDisposeSnapshot.cpuUsagePercent, equals(0.0));
      expect(postDisposeSnapshot.memory.private.bytes, equals(0));
    });

    test('independent instances do not interfere with each other', () {
      final first = AppResourceMonitor();
      final second = AppResourceMonitor();
      addTearDown(() {
        first.dispose();
        second.dispose();
      });

      final spin = _busySpin(150);
      expect(spin, greaterThanOrEqualTo(0));
      expect(first.cpuUsagePercent, greaterThan(0.0));
      expect(second.cpuUsagePercent, greaterThan(0.0));

      first.resetBaseline();
      expect(first.cpuUsagePercent, equals(0.0));
      expect(second.cpuUsagePercent, greaterThan(0.0));

      first.dispose();
      expect(second.totalSystemRamBytes, greaterThan(0));
    });

    test(
      'shared AppResourceMonitor.instance returns valid resources and recovers if disposed',
      () {
        final instance = AppResourceMonitor.instance;
        expect(instance.totalSystemRamBytes, greaterThan(0));
        expect(instance.totalSystemRam.format(), isNotEmpty);
        expect(instance.privateBytes, greaterThan(0));
        expect(instance.private.format(), isNotEmpty);
        expect(instance.rss.format(), isNotEmpty);
        expect(instance.cpuUsagePercent, inInclusiveRange(0.0, 100.0));

        // Verify static AppResourceMonitor.snapshot()
        final snapshot = AppResourceMonitor.snapshot();
        expect(snapshot.memory.private.bytes, greaterThan(0));

        // Disposing the default singleton should transparently recover on next access
        AppResourceMonitor.instance.dispose();
        final recovered = AppResourceMonitor.snapshot();
        expect(recovered.memory.totalSystem.bytes, greaterThan(0));
        expect(recovered.memory.private.bytes, greaterThan(0));
      },
    );

    test(
      'stream emits snapshots periodically and immediately by default',
      () async {
        final snapshots = await AppResourceMonitor.stream(
          interval: const Duration(milliseconds: 50),
        ).take(3).toList();

        expect(snapshots.length, equals(3));
        for (final snapshot in snapshots) {
          expect(snapshot.memory.totalSystem.bytes, greaterThan(0));
        }
      },
    );

    test('stream with emitImmediately: false waits for interval', () async {
      final stopwatch = Stopwatch()..start();
      final snapshots = await AppResourceMonitor.stream(
        interval: const Duration(milliseconds: 60),
        emitImmediately: false,
      ).take(1).toList();

      stopwatch.stop();
      expect(snapshots.length, equals(1));
      expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(45));
    });

    test(
      'stream throws ArgumentError synchronously for non-positive interval',
      () {
        expect(
          () => AppResourceMonitor.stream(interval: Duration.zero),
          throwsArgumentError,
        );
        expect(
          () => AppResourceMonitor.stream(
            interval: const Duration(milliseconds: -10),
          ),
          throwsArgumentError,
        );
      },
    );

    test('supports mocking via AppResourceMonitorPlatform.instance', () {
      final defaultPlatform = AppResourceMonitorPlatform.instance;
      addTearDown(() => AppResourceMonitorPlatform.instance = defaultPlatform);

      final mock = _MockPlatformMonitor();
      AppResourceMonitorPlatform.instance = mock;

      expect(AppResourceMonitor.instance.cpuUsagePercent, equals(42.0));
      expect(AppResourceMonitor.instance.gpuUsagePercent, equals(17.5));
      expect(
        AppResourceMonitor.instance.gpuVramBytes,
        equals(64 * 1024 * 1024),
      );
      expect(
        AppResourceMonitor.instance.gpuSharedBytes,
        equals(32 * 1024 * 1024),
      );
      expect(AppResourceMonitor.instance.gpuShared.format(), equals('32.0 MB'));
      expect(
        AppResourceMonitor.instance.privateBytes,
        equals(100 * 1024 * 1024),
      );
      expect(AppResourceMonitor.instance.private.format(), equals('100.0 MB'));
      expect(AppResourceMonitor.instance.rss.format(), equals('150.0 MB'));
      expect(
        AppResourceMonitor.instance.committed.format(),
        equals('120.0 MB'),
      );
      expect(
        AppResourceMonitor.instance.totalSystemRam.format(),
        equals('16.0 GB'),
      );
      expect(AppResourceMonitor.instance.totalSystemRam.gb, equals(16.0));
      expect(
        AppResourceMonitor.instance.memoryUsagePercent,
        closeTo(0.61, 0.01),
      );

      final snapshot = AppResourceMonitor.snapshot();
      expect(snapshot.cpuUsagePercent, equals(42.0));
      expect(snapshot.gpu?.usagePercent, equals(17.5));
      expect(snapshot.gpu?.vram.mb, equals(64.0));
      expect(snapshot.gpu?.shared.mb, equals(32.0));
      expect(snapshot.gpu?.total.mb, equals(96.0));
      expect(snapshot.memory.private.mb, equals(100.0));
      expect(snapshot.memory.totalSystem.gb, equals(16.0));

      // Verify mock with GPU unsupported produces null gpu in snapshot
      AppResourceMonitorPlatform.instance = _MockPlatformMonitor(
        gpuSupported: false,
      );
      expect(AppResourceMonitor.snapshot().gpu, isNull);
    });
  });
}
