import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'core_bridge.dart';

class RuntimeLog {
  RuntimeLog._();
  static final List<String> _entries = [];
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);
  static File? _logFile;
  static List<String> get entries => List.unmodifiable(_entries);

  static void _ensureFile() {
    if (_logFile != null) return;
    try {
      final dir = File(Platform.resolvedExecutable).parent.path;
      _logFile = File('$dir\\moytv_runtime.log');
      if (!_logFile!.existsSync()) _logFile!.writeAsStringSync('=== 魔蚁TV Windows 运行诊断日志 ===\n');
    } catch (_) {}
  }

  static void record(String category, String message) {
    final now = DateTime.now().toString().substring(11, 19);
    final line = '[$now] [$category] $message';
    _entries.add(line);
    if (_entries.length > 300) _entries.removeAt(0);
    revision.value++;
    try { _ensureFile(); _logFile?.writeAsStringSync('$line\n', mode: FileMode.append); } catch (_) {}
  }

  static String diagnoseError(String rawError) {
    final l = rawError.toLowerCase();
    if (l.contains('modulenotfounderror') || l.contains('no module named')) return '软件/环境问题（缺少 Python 第三方库，需用 pip 补装）';
    if (l.contains('未找到 python.exe') || l.contains('py_host')) return '软件/环境问题（缺失内置 Python 运行时目录）';
    if (l.contains('超时') || l.contains('timeout') || l.contains('connection') || l.contains('403') || l.contains('404') || l.contains('502')) return '源/网络问题（目标站服务器无响应、已失效，或屏蔽了当前海外 IP）';
    if (l.contains('章节 id 无效') || l.contains('jsondecodeerror') || l.contains('nonetype') || l.contains('indexerror')) return '源本身问题（该爬虫规则已过期或目标网站改版，需更换其他源）';
    return '源执行异常（请查看下方具体错误堆栈）';
  }

  static void clear() {
    _entries.clear();
    revision.value++;
    try { _ensureFile(); _logFile?.writeAsStringSync('=== 日志已清空 ===\n'); } catch (_) {}
  }
}

class PyRuntimeStatus {
  const PyRuntimeStatus({required this.available, this.python = '', this.detail = ''});
  final bool available;
  final String python;
  final String detail;
  String get notReadyMessage => 'Python 运行时未就绪：当前安装包未包含可用的 CPython 运行时。${detail.isEmpty ? '' : '（$detail）'}';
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
  static int _consecutiveTimeouts = 0;
  @visibleForTesting
  static void clearTestStatus() { _statusCache = null; _statusCachedAt = null; _statusInflight = null; }

  /// 一键热重启 Python 守护进程（按 F5 调用），瞬间清空所有卡死在后台的旧网络请求
  static Future<void> resetWinDaemon() async {
    if (!Platform.isWindows) return;
    try {
      _winProc?.kill();
    } catch (_) {}
    _winProc = null;
    for (final c in _winPending.values) {
      if (!c.isCompleted) {
        c.completeError(PlatformException(code: 'reset', message: '用户重置连接'));
      }
    }
    _winPending.clear();
    _statusCache = null;
    RuntimeLog.record('系统优化', '已重置后台爬虫连接池，恢复满血速度');
    await _ensureWinDaemon();
  }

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
    if (pyExe == null || hostDir == null) { RuntimeLog.record('软件/环境问题', '未找到内置 python.exe 或 py_host 目录'); return false; }
    // 扩容至 32 并发线程 + 全局请求默认 15 秒超时限制，杜绝换源后后台死链排队阻塞
    const code = 'import os,sys,json,time,socket,threading,traceback,ctypes\n'
        'from concurrent.futures import ThreadPoolExecutor\n'
        'socket.setdefaulttimeout(18)\n'
        '_rpc_out=sys.stdout;sys.stdout=sys.stderr;sys.path.insert(0,sys.argv[1])\n'
        'ppid=int(sys.argv[2]) if len(sys.argv)>2 else 0\n'
        '_write_lock=threading.Lock()\n'
        '_pool=ThreadPoolExecutor(max_workers=32)\n'
        'def _watch():\n'
        ' k32=ctypes.windll.kernel32\n'
        ' while True:\n'
        '  time.sleep(1.5)\n'
        '  if ppid>0:\n'
        '   h=k32.OpenProcess(0x1000,False,ppid)\n'
        '   if not h:os._exit(0)\n'
        '   c=ctypes.c_ulong();k32.GetExitCodeProcess(h,ctypes.byref(c));k32.CloseHandle(h)\n'
        '   if c.value!=259:os._exit(0)\n'
        'threading.Thread(target=_watch,daemon=True).start()\n'
        'import py_spider_host\n'
        'def _task(q):\n'
        ' i=q.get("id");m=q.get("method");a=q.get("args",{})\n'
        ' try:\n'
        '  if m=="status":r=json.dumps({"available":True,"python":sys.version.splitlines()[0]})\n'
        '  elif m=="validate":r=py_spider_host.validate_source_json(a.get("source",""))\n'
        '  elif m=="call":r=py_spider_host.handle(a.get("path",""),a.get("request","{}"))\n'
        '  elif m=="dispose":r=py_spider_host.dispose(a.get("path",""))\n'
        '  elif m=="disposeAll":r=py_spider_host.dispose_all()\n'
        '  else:r=json.dumps({"ok":False,"error":"unknown"})\n'
        '  o={"id":i,"ok":True,"result":str(r)}\n'
        ' except Exception as e:o={"id":i,"ok":False,"error":f"{e}\\n{traceback.format_exc()}"}\n'
        ' with _write_lock:\n'
        '  _rpc_out.write(json.dumps(o,ensure_ascii=False)+"\\n");_rpc_out.flush()\n'
        'try:\n'
        ' for l in sys.stdin:\n'
        '  l=l.strip()\n'
        '  if not l:continue\n'
        '  _pool.submit(_task,json.loads(l))\n'
        'finally:os._exit(0)\n';
    try {
      final p = await Process.start(pyExe, ['-u', '-c', code, hostDir, '${pid}'], environment: {'PYTHONIOENCODING': 'utf-8', 'PYTHONUTF8': '1'});
      _winProc = p;
      RuntimeLog.record('系统正常', 'Python 32线程高速守护进程启动成功 (PID=${p.pid})');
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
      p.exitCode.then((code) { RuntimeLog.record('系统提示', 'Python 守护进程已退出 (code=$code)'); _winProc = null; _winPending.clear(); });
      return true;
    } catch (e) { RuntimeLog.record('软件/环境问题', 'Python 守护进程启动失败: $e'); _winProc = null; return false; }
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

  static Future<void> ensureReady() async { final s = await status(); if (!s.available) throw AppFailure(s.notReadyMessage); }

  static Future<PyValidation?> validate(String source) async {
    if (!(await status()).available) return null;
    try {
      final raw = await _invoke('validate', {'source': source}).timeout(const Duration(seconds: 60));
      final v = PyValidation.fromJson(Map<String, dynamic>.from(jsonDecode(raw ?? '{}') as Map));
      RuntimeLog.record(v.ok ? '源校验通过' : '源本身问题', v.ok ? '蜘蛛脚本静态与依赖校验成功' : '校验失败: ${v.error} ${v.missing}');
      return v;
  } on TimeoutException { RuntimeLog.record('源/网络问题', '蜘蛛校验超时 (60秒)'); return const PyValidation.degraded(); }
    on PlatformException catch (e) { RuntimeLog.record(RuntimeLog.diagnoseError(e.message ?? ''), '蜘蛛校验异常: ${e.message ?? e.code}'); throw AppFailure('蜘蛛校验失败：${e.message ?? e.code}'); }
  }

  static Future<Map<String, dynamic>> call(String path, Map<String, dynamic> request) async {
    final d = await callRaw(path, request);
    return d is Map ? Map<String, dynamic>.from(d) : <String, dynamic>{};
  }

  static Future<dynamic> callRaw(String path, Map<String, dynamic> request) async {
    await ensureReady();
    final act = request['action']?.toString() ?? '';
    final shortName = path.split(RegExp(r'[/\\]')).last;
    final sw = Stopwatch()..start();
    try {
      final raw = await _invoke('call', {'path': path, 'request': jsonEncode(request)}).timeout(const Duration(seconds: 35));
      sw.stop();
      final d = Map<String, dynamic>.from(jsonDecode(raw ?? '{}') as Map);
      if (d['ok'] != true) {
        final err = d['error']?.toString() ?? '未知错误';
        RuntimeLog.record(RuntimeLog.diagnoseError(err), '[$shortName/$act] 失败 (${sw.elapsedMilliseconds}ms): $err');
        throw AppFailure('py 蜘蛛执行失败（步骤=$shortName/$act）：$err');
      }
      _consecutiveTimeouts = 0;
      if (shortName.isNotEmpty) RuntimeLog.record('请求成功', '[$shortName/$act] 耗时 ${sw.elapsedMilliseconds}ms');
      return d['data'];
    } on TimeoutException {
      unawaited(dispose(path));
      if (++_consecutiveTimeouts >= 4) {
  _consecutiveTimeouts = 0;
  RuntimeLog.record('系统自愈', '检测到连续超时，自动重置后台连接池');
  unawaited(resetWinDaemon());
}
      RuntimeLog.record('源/网络问题', '[$shortName/$act] 执行超时 (35秒)');
      throw AppFailure('py 蜘蛛执行超时（35秒）');
    } on PlatformException catch (e) {
      final err = e.message ?? e.code;
      RuntimeLog.record(RuntimeLog.diagnoseError(err), '[$shortName/$act] 异常: $err');
      throw AppFailure('py 蜘蛛执行失败：$err');
    }
  }

  static Future<void> setCfDisguise(bool enabled) async { try { await callRaw('', {'action': 'setCfDisguise', 'enabled': enabled}); } catch (_) {} }
  static Future<void> dispose(String path) async { try { await _invoke('dispose', {'path': path}); } catch (_) {} }
  static Future<void> disposeAll() async {
    if (Platform.isWindows) { try { _winProc?.kill(); _winProc = null; _winPending.clear(); } catch (_) {} return; }
    try { await _invoke('disposeAll'); } catch (_) {}
  }
}
