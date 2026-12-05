import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'core_bridge.dart';

class PyRuntimeStatus {
  const PyRuntimeStatus({required this.available, this.python = '', this.detail = ''});
  final bool available;
  final String python;
  final String detail;
  String get notReadyMessage =>
      'Python 运行时未就绪：当前安装包未包含可用的 CPython 运行时。该站已导入并可见，但需要使用带 Python 桥的安装包打开。${detail.isEmpty ? '' : '（$detail）'}';
}

class PyValidation {
  const PyValidation({required this.ok, required this.hasSpider, required this.missing, required this.error, this.degraded = false});
  const PyValidation.degraded() : ok = true, hasSpider = true, missing = const [], error = '', degraded = true;
  final bool ok, hasSpider, degraded;
  final List<String> missing;
  final String error;
  factory PyValidation.fromJson(Map<String, dynamic> json) => PyValidation(
        ok: json['ok'] == true,
        hasSpider: json['hasSpider'] == true,
        missing: (json['missing'] as List? ?? const []).map((v) => v.toString()).toList(),
        error: json['error'] as String? ?? '',
      );
}

class PyBridge {
  PyBridge._();
  static const _channel = MethodChannel('moyi/pybridge');
  static PyRuntimeStatus? _statusCache;
  static DateTime? _statusCachedAt;
  static Future<PyRuntimeStatus>? _statusInflight;
  static Process? _winProc;
  static int _winReqId = 0;
  static final Map<int, Completer<String>> _winPending = {};
  static Future<bool>? _winStarting;

  @visibleForTesting
  static void clearTestStatus() { _statusCache = null; _statusCachedAt = null; _statusInflight = null; }

  static String? _findWinPy() {
    final dir = File(Platform.resolvedExecutable).parent.path;
    for (final c in ['$dir\\python\\python.exe', '$dir\\python.exe', 'python']) {
      if (c == 'python' || File(c).existsSync()) return c;
    }
    return null;
  }

  static String? _findWinHost() {
    final dir = File(Platform.resolvedExecutable).parent.path;
    for (final c in ['$dir\\py_host', '$dir\\data\\py_host']) {
      if (File('$c\\py_spider_host.py').existsSync()) return c;
    }
    return null;
  }

  static Future<bool> _ensureWinDaemon() async {
    if (_winProc != null) return true;
    if (_winStarting != null) return _winStarting!;
    final f = _startWinDaemon();
    _winStarting = f;
    try { return await f; } finally { _winStarting = null; }
  }

  static Future<bool> _startWinDaemon() async {
    final pyExe = _findWinPy(), hostDir = _findWinHost();
    if (pyExe == null || hostDir == null) return false;
    // 内置父进程存活看门狗：一旦主程序退出（stdin 关闭或父 PID 消失），Python 子进程毫秒级自动退出，绝不残留后台
    const code = 'import os,sys,json,time,threading,traceback,ctypes\n'
        '_rpc_out=sys.stdout\n'
        'sys.stdout=sys.stderr\n'
        'sys.path.insert(0,sys.argv[1])\n'
        'ppid=int(sys.argv[2]) if len(sys.argv)>2 else 0\n'
        'def _watch():\n'
        ' k32=ctypes.windll.kernel32\n'
        ' while True:\n'
        '  time.sleep(1.5)\n'
        '  if ppid>0:\n'
        '   h=k32.OpenProcess(0x1000,False,ppid)\n'
        '   if not h:os._exit(0)\n'
        '   code=ctypes.c_ulong()\n'
        '   k32.GetExitCodeProcess(h,ctypes.byref(code))\n'
        '   k32.CloseHandle(h)\n'
        '   if code.value!=259:os._exit(0)\n'
        'threading.Thread(target=_watch,daemon=True).start()\n'
        'import py_spider_host\n'
        'try:\n'
        ' for l in sys.stdin:\n'
        '  l=l.strip()\n'
        '  if not l:continue\n'
        '  q=json.loads(l);i=q.get("id");m=q.get("method");a=q.get("args",{})\n'
        '  try:\n'
        '   if m=="status":r=json.dumps({"available":True,"python":sys.version.splitlines()[0]})\n'
        '   elif m=="validate":r=py_spider_host.validate_source_json(a.get("source",""))\n'
        '   elif m=="call":r=py_spider_host.handle(a.get("path",""),a.get("request","{}"))\n'
        '   elif m=="dispose":r=py_spider_host.dispose(a.get("path",""))\n'
        '   elif m=="disposeAll":r=py_spider_host.dispose_all()\n'
        '   else:r=json.dumps({"ok":False,"error":"unknown"})\n'
        '   o={"id":i,"ok":True,"result":str(r)}\n'
        '  except Exception as e:o={"id":i,"ok":False,"error":f"{e}\\n{traceback.format_exc()}"}\n'
        '  _rpc_out.write(json.dumps(o,ensure_ascii=False)+"\\n");_rpc_out.flush()\n'
        'finally:\n'
        ' os._exit(0)\n';
    try {
      final p = await Process.start(
        pyExe,
        ['-u', '-c', code, hostDir, '${pid}'],
        environment: {'PYTHONIOENCODING': 'utf-8', 'PYTHONUTF8': '1'},
      );
      _winProc = p;
      unawaited(p.stderr.drain<void>());
      p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
        try {
          final msg = jsonDecode(line) as Map<String, dynamic>;
          final c = _winPending.remove(msg['id']);
          if (c != null && !c.isCompleted) {
            msg['ok'] == true ? c.complete(msg['result']?.toString() ?? '{}') : c.completeError(PlatformException(code: 'py_err', message: msg['error']?.toString()));
          }
        } catch (_) {}
      });
      p.exitCode.then((_) { _winProc = null; _winPending.clear(); });
      return true;
    } catch (_) { _winProc = null; return false; }
  }

  static Future<String?> _invoke(String m, [Map<String, dynamic>? a]) async {
    if (Platform.isWindows) {
      if (!await _ensureWinDaemon() || _winProc == null) throw MissingPluginException('Windows 未找到 python.exe 或 py_host');
      final id = ++_winReqId;
      final c = Completer<String>();
      _winPending[id] = c;
      _winProc!.stdin.writeln(jsonEncode({'id': id, 'method': m, 'args': a ?? const {}}));
      return c.future;
    }
    return _channel.invokeMethod<String>(m, a);
  }

  static Future<PyRuntimeStatus> status({bool force = false}) async {
    if (!force && _statusCache != null && _statusCachedAt != null && (_statusCache!.available || DateTime.now().difference(_statusCachedAt!).inSeconds < 5)) return _statusCache!;
    if (_statusInflight != null) return _statusInflight!;
    final f = () async {
      try {
        final raw = await _invoke('status').timeout(const Duration(seconds: 10));
        final d = jsonDecode(raw ?? '{}') as Map<String, dynamic>;
        return d['available'] == true ? PyRuntimeStatus(available: true, python: d['python']?.toString() ?? '') : const PyRuntimeStatus(available: false, detail: '桥未报告可用');
      } catch (e) { return PyRuntimeStatus(available: false, detail: e.toString()); }
    }();
    _statusInflight = f;
    try { final r = await f; _statusCache = r; _statusCachedAt = DateTime.now(); return r; } finally { _statusInflight = null; }
  }

  static Future<void> ensureReady() async {
    final s = await status();
    if (!s.available) throw AppFailure(s.notReadyMessage);
  }

  static Future<PyValidation?> validate(String source) async {
    if (!(await status()).available) return null;
    try {
      final raw = await _invoke('validate', {'source': source}).timeout(const Duration(seconds: 60));
      return PyValidation.fromJson(Map<String, dynamic>.from(jsonDecode(raw ?? '{}') as Map));
    } on TimeoutException { return const PyValidation.degraded(); }
    on PlatformException catch (e) { throw AppFailure('蜘蛛校验失败：${e.message ?? e.code}'); }
  }

  static Future<Map<String, dynamic>> call(String path, Map<String, dynamic> request) async {
    final d = await callRaw(path, request);
    return d is Map ? Map<String, dynamic>.from(d) : <String, dynamic>{};
  }

  static Future<dynamic> callRaw(String path, Map<String, dynamic> request) async {
    await ensureReady();
    final act = request['action']?.toString() ?? '';
    try {
      final raw = await _invoke('call', {'path': path, 'request': jsonEncode(request)}).timeout(const Duration(seconds: 70));
      final d = Map<String, dynamic>.from(jsonDecode(raw ?? '{}') as Map);
      if (d['ok'] != true) throw AppFailure('py 蜘蛛执行失败（步骤=$path/$act）：${d['error'] ?? '未知错误'}');
      return d['data'];
    } on TimeoutException { unawaited(dispose(path)); throw AppFailure('py 蜘蛛执行超时（70秒）'); }
    on PlatformException catch (e) { throw AppFailure('py 蜘蛛执行失败：${e.message ?? e.code}'); }
  }

  static Future<void> setCfDisguise(bool enabled) async { try { await callRaw('', {'action': 'setCfDisguise', 'enabled': enabled}); } catch (_) {} }
  static Future<void> dispose(String path) async { try { await _invoke('dispose', {'path': path}); } catch (_) {} }
  static Future<void> disposeAll() async {
    if (Platform.isWindows) {
      try {
        _winProc?.kill();
        _winProc = null;
        _winPending.clear();
      } catch (_) {}
      return;
    }
    try { await _invoke('disposeAll'); } catch (_) {}
  }
}
// END_OF_PY_BRIDGE
