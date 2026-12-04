import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'core_bridge.dart';

class PyRuntimeStatus {
  const PyRuntimeStatus({
    required this.available,
    this.python = '',
    this.detail = '',
  });

  final bool available;
  final String python;
  final String detail;

  String get notReadyMessage =>
      'Python 运行时未就绪：当前安装包未包含可用的 CPython 运行时。'
      '该站已导入并可见，但需要使用带 Python 桥的安装包打开。'
      '${detail.isEmpty ? '' : '（$detail）'}';
}

class PyValidation {
  const PyValidation({
    required this.ok,
    required this.hasSpider,
    required this.missing,
    required this.error,
    this.degraded = false,
  });

  const PyValidation.degraded()
    : ok = true,
      hasSpider = true,
      missing = const [],
      error = '',
      degraded = true;

  final bool ok;
  final bool hasSpider;
  final List<String> missing;
  final String error;
  final bool degraded;

  factory PyValidation.fromJson(Map<String, dynamic> json) => PyValidation(
    ok: json['ok'] == true,
    hasSpider: json['hasSpider'] == true,
    missing: (json['missing'] as List? ?? const [])
        .map((value) => value.toString())
        .toList(),
    error: json['error'] as String? ?? '',
  );
}

class PyBridge {
  PyBridge._();

  static const _channel = MethodChannel('moyi/pybridge');
  static const probeTimeout = Duration(seconds: 10);
  static const validateTimeout = Duration(seconds: 30);
  static const negativeStatusTtl = Duration(seconds: 5);

  static PyRuntimeStatus? _statusCache;
  static DateTime? _statusCachedAt;
  static Future<PyRuntimeStatus>? _statusInflight;
  static Future<PyRuntimeStatus> Function()? _testProbe;
  static Duration? _testTimeout;
  static DateTime Function()? _testClock;

  static Process? _winProc;
  static int _winReqId = 0;
  static final Map<int, Completer<String>> _winPending = {};
  static Future<bool>? _winStarting;

  static Duration get _effectiveProbeTimeout => _testTimeout ?? probeTimeout;

  static Duration validateTimeoutFor(int sourceLength) {
    final steps = sourceLength ~/ (512 * 1024);
    final seconds = validateTimeout.inSeconds + steps * 15;
    return Duration(seconds: seconds > 120 ? 120 : seconds);
  }

  static DateTime _now() => _testClock?.call() ?? DateTime.now();

  @visibleForTesting
  static void setTestProbe(Future<PyRuntimeStatus> Function()? probe) {
    _testProbe = probe;
  }

  @visibleForTesting
  static void setTestTimeout(Duration? timeout) => _testTimeout = timeout;

  @visibleForTesting
  static void setTestClock(DateTime Function()? clock) => _testClock = clock;

  @visibleForTesting
  static void clearTestStatus() {
    _statusCache = null;
    _statusCachedAt = null;
    _statusInflight = null;
  }

  static String? _findWindowsPythonExe() {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      '$exeDir${Platform.pathSeparator}python${Platform.pathSeparator}python.exe',
      '$exeDir${Platform.pathSeparator}python.exe',
      'python',
    ];
    for (final c in candidates) {
      if (c == 'python' || File(c).existsSync()) return c;
    }
    return null;
  }

  static String? _findWindowsPyHostDir() {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      '$exeDir${Platform.pathSeparator}py_host',
      '$exeDir${Platform.pathSeparator}data${Platform.pathSeparator}py_host',
    ];
    for (final c in candidates) {
      if (File('$c${Platform.pathSeparator}py_spider_host.py').existsSync()) {
        return c;
      }
    }
    return null;
  }

  static Future<bool> _ensureWindowsDaemon() async {
    if (_winProc != null) return true;
    if (_winStarting != null) return _winStarting!;
    final future = _startWindowsDaemon();
    _winStarting = future;
    try {
      return await future;
    } finally {
      _winStarting = null;
    }
  }

  static Future<bool> _startWindowsDaemon() async {
    final pyExe = _findWindowsPythonExe();
    final hostDir = _findWindowsPyHostDir();
    if (pyExe == null || hostDir == null) return false;

    const daemonCode = '''
import sys, json, traceback
sys.path.insert(0, sys.argv[1])
import py_spider_host

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    req = json.loads(line)
    rid = req.get("id")
    method = req.get("method")
    args = req.get("args", {})
    try:
        if method == "status":
            res = json.dumps({"available": True, "python": sys.version.splitlines()[0]})
        elif method == "validate":
            res = py_spider_host.validate_source_json(args.get("source", ""))
        elif method == "call":
            res = py_spider_host.handle(args.get("path", ""), args.get("request", "{}"))
        elif method == "dispose":
            res = py_spider_host.dispose(args.get("path", ""))
        elif method == "disposeAll":
            res = py_spider_host.dispose_all()
        else:
            res = json.dumps({"ok": False, "error": "unknown method"})
        out = {"id": rid, "ok": True, "result": str(res)}
    except Exception as e:
        out = {"id": rid, "ok": False, "error": f"{e}\\n{traceback.format_exc()}"}
    sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\\n")
    sys.stdout.flush()
''';

    try {
      final proc = await Process.start(
        pyExe,
        ['-u', '-c', daemonCode, hostDir],
        environment: {'PYTHONIOENCODING': 'utf-8', 'PYTHONUTF8': '1'},
      );
      _winProc = proc;
      proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        try {
          final msg = jsonDecode(line) as Map<String, dynamic>;
          final rid = msg['id'] as int?;
          final completer = rid != null ? _winPending.remove(rid) : null;
          if (completer != null && !completer.isCompleted) {
            if (msg['ok'] == true) {
              completer.complete(msg['result']?.toString() ?? '{}');
            } else {
              completer.completeError(
                PlatformException(
                  code: 'py_runtime_error',
                  message: msg['error']?.toString() ?? 'Python 守护进程执行异常',
                ),
              );
            }
          }
        } catch (_) {}
      });
      proc.exitCode.then((_) {
        _winProc = null;
        for (final c in _winPending.values) {
          if (!c.isCompleted) {
            c.completeError(
              PlatformException(code: 'py_exit', message: 'Python 子进程已退出'),
            );
          }
        }
        _winPending.clear();
      });
      return true;
    } catch (_) {
      _winProc = null;
      return false;
    }
  }

  static Future<String?> _invokeBridge(
    String method, [
    Map<String, dynamic>? args,
  ]) async {
    if (Platform.isWindows) {
      final ready = await _ensureWindowsDaemon();
      if (!ready || _winProc == null) {
        throw MissingPluginException('Windows 未找到 python.exe 或 py_host 目录');
      }
      final id = ++_winReqId;
      final completer = Completer<String>();
      _winPending[id] = completer;
      final payload = jsonEncode({
        'id': id,
        'method': method,
        'args': args ?? const {},
      });
      _winProc!.stdin.writeln(payload);
      return completer.future;
    }
    return _channel.invokeMethod<String>(method, args);
  }

  static Future<PyRuntimeStatus> status({bool force = false}) async {
    if (!force && _statusCache != null && _statusCachedAt != null) {
      final cached = _statusCache!;
      final fresh =
          cached.available ||
          _now().difference(_statusCachedAt!) < negativeStatusTtl;
      if (fresh) return cached;
    }
    final inflight = _statusInflight;
    if (inflight != null) return inflight;
    final future = _probeBounded();
    _statusInflight = future;
    try {
      final result = await future;
      _statusCache = result;
      _statusCachedAt = _now();
      return result;
    } finally {
      if (identical(_statusInflight, future)) _statusInflight = null;
    }
  }

  static Future<PyRuntimeStatus> _probeBounded() async {
    try {
      return await _probe().timeout(
        _effectiveProbeTimeout,
        onTimeout: () =>
            const PyRuntimeStatus(available: false, detail: '桥状态探测超时'),
      );
    } catch (error) {
      return PyRuntimeStatus(available: false, detail: error.toString());
    }
  }

  static Future<PyRuntimeStatus> _probe() async {
    final override = _testProbe;
    if (override != null) return override();
    if (!Platform.isAndroid && !Platform.isIOS && !Platform.isWindows) {
      return const PyRuntimeStatus(
        available: false,
        detail: '当前平台不支持 Python 桥',
      );
    }
    try {
      final raw = await _invokeBridge('status');
      final decoded = jsonDecode(raw ?? '{}') as Map<String, dynamic>;
      if (decoded['available'] == true) {
        return PyRuntimeStatus(
          available: true,
          python: decoded['python'] as String? ?? '',
        );
      }
      return const PyRuntimeStatus(available: false, detail: '桥未报告可用');
    } on MissingPluginException catch (e) {
      return PyRuntimeStatus(
        available: false,
        detail: e.message ?? '安装包未集成 Python 桥',
      );
    } on PlatformException catch (error) {
      return PyRuntimeStatus(
        available: false,
        detail: error.message ?? '桥启动失败',
      );
    } catch (error) {
      return PyRuntimeStatus(available: false, detail: error.toString());
    }
  }

  static Future<void> ensureReady() async {
    final status = await PyBridge.status();
    if (!status.available) throw AppFailure(status.notReadyMessage);
  }

  static Future<PyValidation?> validate(String source) async {
    final status = await PyBridge.status();
    if (!status.available) return null;
    try {
      final raw = await _invokeBridge('validate', {'source': source})
