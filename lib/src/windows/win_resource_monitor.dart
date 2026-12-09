import 'dart:ffi';
import 'dart:io' show Platform, ProcessInfo, pid;
import 'dart:math' as math;

import '../app_resource_monitor.dart';
import '../app_resource_monitor_platform_interface.dart';
import '../resource_metrics.dart';
import 'win_binding.dart';

// Internal CRT Helpers (Calling-convention-safe __cdecl allocation/free)
typedef _CallocNative = Pointer<NativeType> Function(Size count, Size size);
typedef _CallocDart = Pointer<NativeType> Function(int count, int size);

typedef _FreeNative = Void Function(Pointer<NativeType> ptr);
typedef _FreeDart = void Function(Pointer<NativeType> ptr);

/// Windows implementation of [AppResourceMonitor] using Kernel32 and PDH via `dart:ffi`.
final class WinResourceMonitor extends AppResourceMonitorPlatform
    implements Finalizable {
  /// Creates a Windows resource monitor backed by Kernel32 and PDH FFI bindings.
  WinResourceMonitor() {
    _init();
  }

  static const int _minSampleWindowUs = 50000; // 50 ms
  static const int _pdhFmtDouble = 0x00000200;
  static const int _pdhFmtLarge = 0x00000400;
  static const int _pdhMoreData = 0x800007D2;
  static const int _maxGpuItemBufferBytes = 4 * 1024 * 1024; // 4 MB safety cap

  final int _processorCount = math.max(1, Platform.numberOfProcessors);
  final Stopwatch _stopwatch = Stopwatch();

  bool _initialized = false;
  bool _disposed = false;
  int _currentProcessHandle = 0;
  int _totalSystemRamBytes = 0;

  // Memory counter struct capability probing (EX2 on Win11/10-22H2+, EX fallback)
  int _memCountersCbSize = sizeOf<PROCESS_MEMORY_COUNTERS_EX2>();
  bool _supportsMemCountersEx2 = true;

  // CRT allocator & __cdecl finalizer
  _CallocDart? _calloc;
  _FreeDart? _free;
  NativeFinalizer? _memFinalizer;

  // Native buffers for CPU times & Memory counters
  Pointer<Uint64>? _cpuTimesPtr;
  final Object _cpuTimesToken = Object();

  Pointer<PROCESS_MEMORY_COUNTERS_EX2>? _memCountersPtr;
  final Object _memCountersToken = Object();

  // Kernel32 function pointers
  GetProcessTimesDart? _getProcessTimes;
  GetProcessMemoryInfoDart? _getProcessMemoryInfo;

  // CPU timing state
  int _lastCpuTimeUs = 0;
  int _lastCpuSampleTimeUs = 0;
  double _lastCpuUsage = 0.0;

  // GPU state (PDH)
  bool _gpuInitialized = false;
  int _lastGpuSampleTimeUs = 0;
  double _lastGpuUsage = 0.0;
  int _lastGpuDedicatedBytes = 0;
  int _lastGpuSharedBytes = 0;

  int _hQuery = 0;
  int _hCounterUsage = 0;
  int _hCounterDedicated = 0;
  int _hCounterShared = 0;

  Pointer<Uint32>? _pdhCountsPtr;
  final Object _pdhCountsToken = Object();

  Finalizer<int>? _pdhQueryFinalizer;
  final Object _pdhQueryToken = Object();

  Pointer<PDH_FMT_COUNTERVALUE_ITEM_W>? _gpuItemBuffer;
  Object _gpuItemBufferToken = Object();
  int _gpuItemBufferBytes = 65536; // 64 KB initial buffer

  PdhCollectQueryDataDart? _pdhCollectQueryData;
  PdhGetFormattedCounterArrayWDart? _pdhGetFormattedCounterArray;
  PdhCloseQueryDart? _pdhCloseQuery;

  @override
  bool get isDisposed => _disposed;

  @override
  bool get isGpuSupported => !_disposed && _gpuInitialized;

  DynamicLibrary _openCrt() {
    try {
      return DynamicLibrary.open('ucrtbase.dll');
    } catch (_) {
      return DynamicLibrary.open('msvcrt.dll');
    }
  }

  void _init() {
    if (!Platform.isWindows) return;
    try {
      final crt = _openCrt();
      final calloc = crt.lookupFunction<_CallocNative, _CallocDart>('calloc');
      final freePtr = crt.lookup<NativeFinalizerFunction>('free');
      final free = crt.lookupFunction<_FreeNative, _FreeDart>('free');
      _calloc = calloc;
      _free = free;
      _memFinalizer = NativeFinalizer(freePtr);

      final kernel32 = DynamicLibrary.open('kernel32.dll');

      final getCurrentProcess = kernel32
          .lookupFunction<GetCurrentProcessNative, GetCurrentProcessDart>(
            'GetCurrentProcess',
          );
      _getProcessTimes = kernel32
          .lookupFunction<GetProcessTimesNative, GetProcessTimesDart>(
            'GetProcessTimes',
          );
      _getProcessMemoryInfo = kernel32
          .lookupFunction<GetProcessMemoryInfoNative, GetProcessMemoryInfoDart>(
            'K32GetProcessMemoryInfo',
          );
      final globalMemoryStatusEx = kernel32
          .lookupFunction<GlobalMemoryStatusExNative, GlobalMemoryStatusExDart>(
            'GlobalMemoryStatusEx',
          );

      _currentProcessHandle = getCurrentProcess();

      // Allocate CPU times buffer (4 x Uint64 = 32 bytes)
      final cpuTimesSize = sizeOf<Uint64>() * 4;
      final cpuTimes = calloc(4, sizeOf<Uint64>()).cast<Uint64>();
      if (cpuTimes.address == 0) {
        dispose();
        return;
      }
      _cpuTimesPtr = cpuTimes;
      _memFinalizer!.attach(
        this,
        cpuTimes.cast(),
        detach: _cpuTimesToken,
        externalSize: cpuTimesSize,
      );

      // Allocate memory counters buffer
      final memSize = sizeOf<PROCESS_MEMORY_COUNTERS_EX2>();
      final memCounters = calloc(
        1,
        memSize,
      ).cast<PROCESS_MEMORY_COUNTERS_EX2>();
      if (memCounters.address == 0) {
        dispose();
        return;
      }
      _memCountersPtr = memCounters;
      _memFinalizer!.attach(
        this,
        memCounters.cast(),
        detach: _memCountersToken,
        externalSize: memSize,
      );

      // Query total physical RAM once using a dedicated temporary MEMORYSTATUSEX buffer
      final memStatusPtr = calloc(
        1,
        sizeOf<MEMORYSTATUSEX>(),
      ).cast<MEMORYSTATUSEX>();
      if (memStatusPtr.address != 0) {
        try {
          memStatusPtr.ref.dwLength = sizeOf<MEMORYSTATUSEX>();
          if (globalMemoryStatusEx(memStatusPtr) != 0) {
            _totalSystemRamBytes = memStatusPtr.ref.ullTotalPhys;
          }
        } finally {
          free(memStatusPtr.cast());
        }
      }

      // Probe PROCESS_MEMORY_COUNTERS_EX2 vs PROCESS_MEMORY_COUNTERS_EX support
      memCounters.ref.cb = memSize;
      if (_getProcessMemoryInfo!(_currentProcessHandle, memCounters, memSize) ==
          0) {
        final exSize = sizeOf<PROCESS_MEMORY_COUNTERS_EX>();
        memCounters.ref.cb = exSize;
        if (_getProcessMemoryInfo!(
              _currentProcessHandle,
              memCounters,
              exSize,
            ) !=
            0) {
          _memCountersCbSize = exSize;
          _supportsMemCountersEx2 = false;
        }
      }

      _stopwatch.start();

      // Initialize GPU monitoring via PDH
      _initGpu();

      _initialized = true;

      // Prime memory counters and CPU baseline
      _updateMemoryCounters(force: true);

      if (!_resetCpu()) {
        dispose();
      }
    } catch (_) {
      dispose();
    }
  }

  Pointer<Uint16> _toUtf16(String s) {
    final calloc = _calloc;
    if (calloc == null) return nullptr;
    final units = s.codeUnits;
    final ptr = calloc(units.length + 1, sizeOf<Uint16>()).cast<Uint16>();
    if (ptr.address == 0) return nullptr;
    for (int i = 0; i < units.length; i++) {
      ptr[i] = units[i];
    }
    return ptr;
  }

  int _addPdhCounter(
    PdhAddEnglishCounterWDart addCounter,
    int hQuery,
    String path,
    Pointer<IntPtr> outHandle,
  ) {
    final free = _free;
    if (free == null) return 0;
    final utf16Path = _toUtf16(path);
    if (utf16Path.address == 0) return 0;
    try {
      outHandle.value = 0;
      final status = addCounter(hQuery, utf16Path, 0, outHandle);
      return status == 0 ? outHandle.value : 0;
    } finally {
      free(utf16Path.cast());
    }
  }

  void _initGpu() {
    final calloc = _calloc;
    final free = _free;
    final finalizer = _memFinalizer;
    if (calloc == null || free == null || finalizer == null) return;

    Pointer<IntPtr> outHandle = nullptr;
    try {
      final pdh = DynamicLibrary.open('pdh.dll');

      final pdhOpenQuery = pdh
          .lookupFunction<PdhOpenQueryWNative, PdhOpenQueryWDart>(
            'PdhOpenQueryW',
          );
      final pdhAddEnglishCounter = pdh
          .lookupFunction<
            PdhAddEnglishCounterWNative,
            PdhAddEnglishCounterWDart
          >('PdhAddEnglishCounterW');
      _pdhCollectQueryData = pdh
          .lookupFunction<PdhCollectQueryDataNative, PdhCollectQueryDataDart>(
            'PdhCollectQueryData',
          );
      _pdhGetFormattedCounterArray = pdh
          .lookupFunction<
            PdhGetFormattedCounterArrayWNative,
            PdhGetFormattedCounterArrayWDart
          >('PdhGetFormattedCounterArrayW');
      final pdhCloseQuery = pdh
          .lookupFunction<PdhCloseQueryNative, PdhCloseQueryDart>(
            'PdhCloseQuery',
          );
      _pdhCloseQuery = pdhCloseQuery;
      _pdhQueryFinalizer = Finalizer<int>((hQuery) => pdhCloseQuery(hQuery));

      // Allocate scratch buffer for dwBufferSize & dwItemCount (2 x Uint32)
      final countsSize = sizeOf<Uint32>() * 2;
      final countsPtr = calloc(2, sizeOf<Uint32>()).cast<Uint32>();
      if (countsPtr.address == 0) return;
      _pdhCountsPtr = countsPtr;
      finalizer.attach(
        this,
        countsPtr.cast(),
        detach: _pdhCountsToken,
        externalSize: countsSize,
      );

      outHandle = calloc(1, sizeOf<IntPtr>()).cast<IntPtr>();
      if (outHandle.address == 0) {
        _disposeGpu();
        return;
      }

      if (pdhOpenQuery(nullptr, 0, outHandle) != 0 || outHandle.value == 0) {
        _disposeGpu();
        return;
      }
      _hQuery = outHandle.value;

      // Attach Dart Finalizer so PDH query handle is closed via __stdcall wrapper
      // if dispose() is never called. Closure captures only pdhCloseQuery, never `this`.
      _pdhQueryFinalizer?.attach(this, _hQuery, detach: _pdhQueryToken);

      // GPU Engine Utilization (% across 3D, Compute, Copy, etc.)
      _hCounterUsage = _addPdhCounter(
        pdhAddEnglishCounter,
        _hQuery,
        '\\GPU Engine(pid_${pid}_*)\\Utilization Percentage',
        outHandle,
      );

      // Dedicated GPU Video Memory (VRAM in bytes)
      _hCounterDedicated = _addPdhCounter(
        pdhAddEnglishCounter,
        _hQuery,
        '\\GPU Process Memory(pid_${pid}_*)\\Dedicated Usage',
        outHandle,
      );

      // Shared GPU Memory (in bytes)
      _hCounterShared = _addPdhCounter(
        pdhAddEnglishCounter,
        _hQuery,
        '\\GPU Process Memory(pid_${pid}_*)\\Shared Usage',
        outHandle,
      );

      if (_hCounterUsage == 0 &&
          _hCounterDedicated == 0 &&
          _hCounterShared == 0) {
        _disposeGpu();
        return;
      }

      final items = calloc(
        1,
        _gpuItemBufferBytes,
      ).cast<PDH_FMT_COUNTERVALUE_ITEM_W>();
      if (items.address == 0) {
        _disposeGpu();
        return;
      }
      _gpuItemBuffer = items;
      finalizer.attach(
        this,
        items.cast(),
        detach: _gpuItemBufferToken,
        externalSize: _gpuItemBufferBytes,
      );

      // Prime the PDH rate counter with an initial baseline collection and
      // populate instantaneous memory gauges immediately if available.
      final primeStatus = _pdhCollectQueryData!(_hQuery);
      _lastGpuSampleTimeUs = _stopwatch.elapsedMicroseconds;
      _gpuInitialized = true;

      if (primeStatus == 0) {
        if (_hCounterDedicated != 0) {
          _lastGpuDedicatedBytes = _readCounterLargeSum(_hCounterDedicated);
          if (!_gpuInitialized || _gpuItemBuffer == null) return;
        }
        if (_hCounterShared != 0) {
          _lastGpuSharedBytes = _readCounterLargeSum(_hCounterShared);
        }
      }
    } catch (_) {
      _disposeGpu();
    } finally {
      if (outHandle.address != 0) {
        free(outHandle.cast());
      }
    }
  }

  int _getCurrentCpuTimeUs() {
    final timesPtr = _cpuTimesPtr;
    if (timesPtr == null || timesPtr.address == 0) return -1;

    final result = _getProcessTimes!(
      _currentProcessHandle,
      timesPtr,
      timesPtr + 1,
      timesPtr + 2,
      timesPtr + 3,
    );
    if (result == 0) return -1;

    // Convert 100-nanosecond units to microseconds
    final kernelTime = timesPtr[2];
    final userTime = timesPtr[3];
    return (kernelTime + userTime) ~/ 10;
  }

  int _lastMemorySampleTimeUs = 0;

  bool _updateMemoryCounters({bool force = false}) {
    final memPtr = _memCountersPtr;
    if (_disposed || !_initialized || memPtr == null || memPtr.address == 0) {
      return false;
    }
    final now = _stopwatch.elapsedMicroseconds;
    if (!force &&
        _lastMemorySampleTimeUs > 0 &&
        now - _lastMemorySampleTimeUs < 10000) {
      return true;
    }
    memPtr.ref.cb = _memCountersCbSize;
    if (_getProcessMemoryInfo!(
          _currentProcessHandle,
          memPtr,
          _memCountersCbSize,
        ) !=
        0) {
      _lastMemorySampleTimeUs = now;
      return true;
    }
    return false;
  }

  bool _resetCpu() {
    if (_disposed || !Platform.isWindows || !_initialized) return false;
    final currentTimeUs = _stopwatch.elapsedMicroseconds;
    final currentCpuTimeUs = _getCurrentCpuTimeUs();
    if (currentCpuTimeUs < 0) return false;

    _lastCpuSampleTimeUs = currentTimeUs;
    _lastCpuTimeUs = currentCpuTimeUs;
    return true;
  }

  void _resetGpu() {
    if (_disposed || !_gpuInitialized || _hQuery == 0) return;
    _pdhCollectQueryData?.call(_hQuery);
    _lastGpuSampleTimeUs = _stopwatch.elapsedMicroseconds;
  }

  @override
  void resetBaseline() {
    if (_disposed || !_initialized) return;
    _lastCpuUsage = 0.0;
    _lastGpuUsage = 0.0;
    _lastGpuDedicatedBytes = 0;
    _lastGpuSharedBytes = 0;
    _lastMemorySampleTimeUs = 0;
    _resetCpu();
    _resetGpu();
  }

  double _getCpuUsage() {
    if (_disposed || !Platform.isWindows || !_initialized) return 0.0;

    final currentTimeUs = _stopwatch.elapsedMicroseconds;
    final deltaTimeUs = currentTimeUs - _lastCpuSampleTimeUs;

    if (deltaTimeUs >= _minSampleWindowUs) {
      final currentCpuTimeUs = _getCurrentCpuTimeUs();
      if (currentCpuTimeUs < 0 || currentCpuTimeUs < _lastCpuTimeUs) {
        return _lastCpuUsage;
      }

      final deltaCpuTimeUs = currentCpuTimeUs - _lastCpuTimeUs;
      final cpuUsage =
          (deltaCpuTimeUs / (deltaTimeUs * _processorCount)) * 100.0;

      _lastCpuTimeUs = currentCpuTimeUs;
      _lastCpuSampleTimeUs = currentTimeUs;
      _lastCpuUsage = cpuUsage.clamp(0.0, 100.0);
    }

    return _lastCpuUsage;
  }

  int _collectFormattedCounterArray(int hCounter, int formatFlag) {
    final countsPtr = _pdhCountsPtr;
    var itemBuffer = _gpuItemBuffer;
    if (hCounter == 0 || itemBuffer == null || countsPtr == null) return -1;

    final sizePtr = countsPtr;
    final countPtr = countsPtr + 1;

    sizePtr.value = _gpuItemBufferBytes;
    countPtr.value = 0;

    int status = _pdhGetFormattedCounterArray!(
      hCounter,
      formatFlag,
      sizePtr,
      countPtr,
      itemBuffer,
    );

    // Dynamically expand buffer if PDH reports PDH_MORE_DATA
    if ((status & 0xFFFFFFFF) == _pdhMoreData) {
      final needed = sizePtr.value;
      if (needed > _gpuItemBufferBytes && needed <= _maxGpuItemBufferBytes) {
        final newSize = math.min(needed * 2, _maxGpuItemBufferBytes);
        if (!_reallocateGpuItemBuffer(newSize)) {
          return -1;
        }
        itemBuffer = _gpuItemBuffer;
        if (itemBuffer == null) return -1;
        sizePtr.value = _gpuItemBufferBytes;
        countPtr.value = 0;
        status = _pdhGetFormattedCounterArray!(
          hCounter,
          formatFlag,
          sizePtr,
          countPtr,
          itemBuffer,
        );
      }
    }

    if (status != 0) return -1;
    return countPtr.value;
  }

  double _readCounterDoubleSum(int hCounter) {
    final itemCount = _collectFormattedCounterArray(hCounter, _pdhFmtDouble);
    final itemBuffer = _gpuItemBuffer;
    if (itemCount <= 0 || itemBuffer == null) return 0.0;

    double sum = 0.0;
    for (int i = 0; i < itemCount; i++) {
      final fmtValue = (itemBuffer + i).ref.fmtValue;
      if (fmtValue.cStatus == 0 || fmtValue.cStatus == 1) {
        final val = fmtValue.value.doubleValue;
        if (val.isFinite && val > 0.0) {
          sum += val;
        }
      }
    }
    return sum;
  }

  int _readCounterLargeSum(int hCounter) {
    final itemCount = _collectFormattedCounterArray(hCounter, _pdhFmtLarge);
    final itemBuffer = _gpuItemBuffer;
    if (itemCount <= 0 || itemBuffer == null) return 0;

    int sum = 0;
    for (int i = 0; i < itemCount; i++) {
      final fmtValue = (itemBuffer + i).ref.fmtValue;
      if (fmtValue.cStatus == 0 || fmtValue.cStatus == 1) {
        final val = fmtValue.value.largeValue;
        if (val > 0) {
          sum += val;
        }
      }
    }
    return sum;
  }

  void _updateGpuCounters() {
    if (_disposed ||
        !Platform.isWindows ||
        !_gpuInitialized ||
        _hQuery == 0 ||
        _pdhCountsPtr == null ||
        _gpuItemBuffer == null) {
      return;
    }

    final currentTimeUs = _stopwatch.elapsedMicroseconds;
    if (currentTimeUs - _lastGpuSampleTimeUs < _minSampleWindowUs) {
      return;
    }

    if (_pdhCollectQueryData!(_hQuery) != 0) return;
    _lastGpuSampleTimeUs = currentTimeUs;

    if (_hCounterUsage != 0) {
      _lastGpuUsage = _readCounterDoubleSum(_hCounterUsage).clamp(0.0, 100.0);
      if (!_gpuInitialized || _gpuItemBuffer == null) return;
    }
    if (_hCounterDedicated != 0) {
      _lastGpuDedicatedBytes = _readCounterLargeSum(_hCounterDedicated);
      if (!_gpuInitialized || _gpuItemBuffer == null) return;
    }
    if (_hCounterShared != 0) {
      _lastGpuSharedBytes = _readCounterLargeSum(_hCounterShared);
    }
  }

  bool _reallocateGpuItemBuffer(int newSizeBytes) {
    final calloc = _calloc;
    final free = _free;
    final finalizer = _memFinalizer;
    if (calloc == null || free == null || finalizer == null) {
      _disposeGpu();
      return false;
    }

    final oldBuf = _gpuItemBuffer;
    if (oldBuf != null && oldBuf.address != 0) {
      finalizer.detach(_gpuItemBufferToken);
      free(oldBuf.cast());
      _gpuItemBuffer = null;
    }

    final newBuf = calloc(1, newSizeBytes).cast<PDH_FMT_COUNTERVALUE_ITEM_W>();
    if (newBuf.address == 0) {
      _disposeGpu();
      return false;
    }

    _gpuItemBuffer = newBuf;
    _gpuItemBufferBytes = newSizeBytes;
    _gpuItemBufferToken = Object();
    finalizer.attach(
      this,
      newBuf.cast(),
      detach: _gpuItemBufferToken,
      externalSize: newSizeBytes,
    );
    return true;
  }

  @override
  double get cpuUsagePercent => _getCpuUsage();

  @override
  double get gpuUsagePercent {
    if (_disposed) return 0.0;
    _updateGpuCounters();
    return _lastGpuUsage;
  }

  @override
  int get gpuVramBytes {
    if (_disposed) return 0;
    _updateGpuCounters();
    return _lastGpuDedicatedBytes;
  }

  @override
  int get gpuSharedBytes {
    if (_disposed) return 0;
    _updateGpuCounters();
    return _lastGpuSharedBytes;
  }

  @override
  int get rssBytes {
    if (_disposed) return 0;
    if (!Platform.isWindows || !_initialized) return ProcessInfo.currentRss;
    if (!_updateMemoryCounters()) return ProcessInfo.currentRss;
    return _memCountersPtr!.ref.workingSetSize;
  }

  @override
  int get privateBytes {
    if (_disposed) return 0;
    if (!Platform.isWindows || !_initialized) return ProcessInfo.currentRss;
    if (!_updateMemoryCounters()) return ProcessInfo.currentRss;
    final mem = _memCountersPtr!.ref;
    return _supportsMemCountersEx2
        ? mem.privateWorkingSetSize
        : mem.workingSetSize;
  }

  @override
  int get committedBytes {
    if (_disposed) return 0;
    if (!Platform.isWindows || !_initialized) return ProcessInfo.currentRss;
    if (!_updateMemoryCounters()) return ProcessInfo.currentRss;
    return _memCountersPtr!.ref.privateUsage;
  }

  @override
  int get totalSystemRamBytes => _disposed ? 0 : _totalSystemRamBytes;

  @override
  ResourceMetrics captureSnapshot() {
    final now = DateTime.now();
    if (_disposed || !_initialized) {
      return ResourceMetrics(
        timestamp: now,
        cpuUsagePercent: 0.0,
        gpu: null,
        memory: const MemorySnapshot(
          private: MemorySize(0),
          rss: MemorySize(0),
          committed: MemorySize(0),
          totalSystem: MemorySize(0),
        ),
      );
    }

    final cpu = _getCpuUsage();
    _updateGpuCounters();

    final int rss;
    final int private;
    final int committed;
    if (_updateMemoryCounters(force: true)) {
      final mem = _memCountersPtr!.ref;
      rss = mem.workingSetSize;
      private = _supportsMemCountersEx2 ? mem.privateWorkingSetSize : rss;
      committed = mem.privateUsage;
    } else {
      final fallbackRss = ProcessInfo.currentRss;
      rss = fallbackRss;
      private = fallbackRss;
      committed = fallbackRss;
    }

    return ResourceMetrics(
      timestamp: now,
      cpuUsagePercent: cpu,
      gpu: _gpuInitialized
          ? GpuSnapshot(
              usagePercent: _lastGpuUsage,
              vram: MemorySize(_lastGpuDedicatedBytes),
              shared: MemorySize(_lastGpuSharedBytes),
            )
          : null,
      memory: MemorySnapshot(
        private: MemorySize(private),
        rss: MemorySize(rss),
        committed: MemorySize(committed),
        totalSystem: MemorySize(_totalSystemRamBytes),
      ),
    );
  }

  void _disposeGpu() {
    final finalizer = _memFinalizer;
    final free = _free;

    if (_hQuery != 0) {
      _pdhQueryFinalizer?.detach(_pdhQueryToken);
      _pdhCloseQuery?.call(_hQuery);
      _hQuery = 0;
    }
    _hCounterUsage = 0;
    _hCounterDedicated = 0;
    _hCounterShared = 0;

    final countsPtr = _pdhCountsPtr;
    if (countsPtr != null && countsPtr.address != 0) {
      finalizer?.detach(_pdhCountsToken);
      free?.call(countsPtr.cast());
      _pdhCountsPtr = null;
    }

    final items = _gpuItemBuffer;
    if (items != null && items.address != 0) {
      finalizer?.detach(_gpuItemBufferToken);
      free?.call(items.cast());
      _gpuItemBuffer = null;
    }

    _gpuInitialized = false;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;

    _disposeGpu();

    final cpuTimes = _cpuTimesPtr;
    if (cpuTimes != null && cpuTimes.address != 0) {
      _memFinalizer?.detach(_cpuTimesToken);
      _free?.call(cpuTimes.cast());
      _cpuTimesPtr = null;
    }

    final memCounters = _memCountersPtr;
    if (memCounters != null && memCounters.address != 0) {
      _memFinalizer?.detach(_memCountersToken);
      _free?.call(memCounters.cast());
      _memCountersPtr = null;
    }

    _stopwatch.stop();
    _initialized = false;
    _totalSystemRamBytes = 0;
    _lastCpuTimeUs = 0;
    _lastCpuSampleTimeUs = 0;
    _lastCpuUsage = 0.0;
    _lastGpuSampleTimeUs = 0;
    _lastGpuUsage = 0.0;
    _lastGpuDedicatedBytes = 0;
    _lastGpuSharedBytes = 0;
    _lastMemorySampleTimeUs = 0;
  }
}
