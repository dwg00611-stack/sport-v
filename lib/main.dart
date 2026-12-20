import 'win_webview_adapter.dart';
import 'py_bridge.dart';
import 'dart:io';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';


import 'core_bridge.dart';
import 'web_fetch_host.dart';
import 'actress/actress_mytv_bind.dart';
import 'app_update.dart';
import 'auto_source_maintenance.dart';
import 'app_layout.dart';
import 'app_orientation.dart';
import 'app_theme.dart';
import 'app_theme_config.dart';
import 'ui_style.dart';
import 'external_py_import.dart';
import 'playback_foreground.dart';
import 'tv_theme.dart';
import 'zoo_builtin_seed.dart';
import 'home_screen.dart';
import 'hongguo_account.dart';
import 'hongguo_account_store.dart';
import 'jar_bridge.dart';
import 'local_store.dart';
import 'idj_plugin_store.dart';
import 'plugin_manager.dart';
import 'plugin_share_intent.dart';
import 'profiles_screen.dart';
import 'cloud_drive/cloud_credential_store.dart';
import 'cloud_drive/cloud_drive_stations.dart';
import 'nexhub_scraper/network/network_config_service.dart';
import 'nexhub_scraper/network/runtime/nexhub_http_overrides.dart';
import 'package_smoke.dart';
import 'signature_check.dart';
import 'video_enhancement_assets.dart';
import 'xp_boot_screen.dart';
import 'boot_video.dart';

Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();


    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  // 全局网络覆盖（DNS 设置的生效点）：Dart 侧所有 HttpClient 派生流量
  // 按 NetworkConfigService 的全局档案解析域名。默认档案（系统 DNS）
  // 直通裸客户端，行为与以前一致；用户配了 DNS/Hosts/SNI 后才走
  // 自定义连接。先装覆盖、再读配置，首批请求就按用户配置走。
  HttpOverrides.global = NexHubHttpOverrides();
  await NetworkConfigService.instance.load();
  // 启动就自动生成 MYTV/db 与 MYTV/m3u（2026-11-24 用户令）：
  // 以前只在进演员库时才建目录，不进演员库文件夹就一直没有；
  // 启动先建一次，不等启动、不抛错，没权限时等用户授权后
  // 点“重新绑定”再建。
  if (Platform.isAndroid) {
    unawaited(ActressMytvBind.ensureFoldersAtStartup());
  }
  // 网络直连：应用内代理机件已删，所有请求走直连（手机系统 VPN 在系统层
  // 生效，不受影响）。海阔规则自带 proxy 字段的仍由规则自己的客户端处理。
  unawaited(PlaybackForeground.clearStaleFlag());
  if (Platform.isAndroid) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setSystemUIOverlayStyle(AppTheme.systemBars(Brightness.dark));
  }
  if (Platform.isWindows) {
    await windowManager.ensureInitialized();
    WindowsTextureWebViewPlatform.registerWith();
  }
  MediaKit.ensureInitialized();

  VideoEnhancementAssets.registerLicenses();
  if (Platform.isWindows && arguments.firstOrNull == '--package-smoke') {
    await runPackageSmoke(arguments);
    return;
  }
  final device = await AppDevice.detect();
  runApp(AppBootstrap(device: device));
}

class AppBootstrap extends StatefulWidget {
  const AppBootstrap({super.key, this.device = const AppDevice()});
  final AppDevice device;
  @override
  State<AppBootstrap> createState() => _AppBootstrapState();
}

class _AppBootstrapState extends State<AppBootstrap>
    with WidgetsBindingObserver {
  final repository = NativeRepository();
  final navigator = GlobalKey<NavigatorState>();
  LocalStore? store;
  Object? error;
  late AppDevice device = widget.device;
  bool? _signatureOk;
  Timer? _hongguoRenewalTimer;

  @override
  void dispose() {
    _hongguoRenewalTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    store?.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _hongguoRenewalTimer = Timer.periodic(const Duration(minutes: 60), (_) {
      unawaited(repository.refreshHongguoDevice());
    });
    if (signatureCheckEnforced) {
      unawaited(_checkSignature());
    }
    _initialize();
  }

  Future<void> _checkSignature() async {
    final ok = await checkReleaseSignature();
    if (mounted) setState(() => _signatureOk = ok);
  }

  /// 冷启动恢复红果账号会话（见 _initialize 注释）：建一个
  /// HongguoAccountStore 走 load()，失败自己吞掉，不影响启动。
  Future<void> _restoreHongguoAccount(SharedPreferences preferences) async {
    try {
      final accountStore = HongguoAccountStore(
        repository: repository,
        preferences: preferences,
      );
      await accountStore.load();
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(repository.refreshHongguoDevice());
    }
    if (state == AppLifecycleState.resumed && Platform.isAndroid) {
      unawaited(_refreshDevice());
    }
    if (!Platform.isIOS) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(
        NativeRepository(
          background: true,
        ).controlDownloads('pauseAll').catchError((Object _) {}),
      );
    }
  }

  Future<void> _refreshDevice() async {
    final detected = await AppDevice.detect(fallback: device);
    if (!mounted ||
        (device.television == detected.television &&
            device.version == detected.version)) {
      return;
    }
    setState(() => device = detected);
  }

  Future<void> _initialize() async {
    setState(() {
      error = null;
    });
    try {
      final preferences = await SharedPreferences.getInstance();
      unawaited(ensureHongguoAccountLoaded());
      await _refreshDevice();
      await repository.initialize();
      // 冷启动恢复红果账号会话：把持久化的会话交回 Go 核再确认
      // 状态（HongguoAccountStore.load 内做，空 Cookie 不交回）。
      // 恢复失败不阻塞启动；打开账号页时 load() 会再试一次。
      unawaited(_restoreHongguoAccount(preferences));
      unawaited(AppUpdateChecker.maybeCheckSilently());
      // 插件化首次启动：装好全部未被用户卸载的内置插件
      //（整个内置 jar 一个插件 + 44 个 py 插件），行为与以前一致。
      await PluginManager.ensureBuiltinPlugins(preferences);
      // idj 插件启动恢复：读索引、逐个校验包文件存在且哈希未变、
      // 重登记已启用的插件；包文件缺失 / 损坏的跳过记日志，不拦启动。
      // 4 个插件不预装、不预注册、不打进安装包，只通过市场装进来。
      await IdjPluginRegistry.restoreAll();
      if (mounted) {
        setState(() {
          store = LocalStore(preferences);
          unawaited(JarBridge.setJarFingerprint(store!.jarFingerprintEnabled));
          unawaited(store!.syncLibraryFromDb());
          repository.access = store;
        });
      }
      // idj 安装器接线：probe 走 NativeRepository.idjProbe（Go 核 idjCall，
      // fn '__probe'）；注册 / 注销后通知片库刷新。
      IdjPluginStore.probeHandler =
          ({
            required String pluginId,
            required String script,
            required Map<String, dynamic> manifest,
          }) => repository.idjProbe(pluginId, script, manifest);
      IdjPluginRegistry.onRegistryChanged = () => store?.refreshSiteRegistry();
      await ZooBuiltinSeeder.seed(repository);
      // 网盘站源恢复：登录过的网盘重新注册进站点列表。
      final createdStore = store;
      if (createdStore != null) {
        final credentialStore = CloudCredentialStore(preferences);
        CloudDriveStations.refresh(credentialStore);
        PluginShareIntent.start(
          store: createdStore,
          repository: repository,
          navigatorKey: navigator,
        );
      }
      final created = store;
      if (created != null) {
        unawaited(created.migrateLegacyThemeSettings());
        unawaited(created.repairImportedJsonListNames());
        unawaited(AutoSourceMaintenance.checkAtStartup(store: created, repository: repository));
      }
    } catch (failure) {
      if (mounted) {
        setState(() {
          error = failure;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (signatureCheckEnforced && _signatureOk == false) {
      return MaterialApp(
        theme: AppTheme.platformLight,
        home: const TamperScreen(),
      );
    }
        void triggerF5Reset() {
      unawaited(PyBridge.resetWinDaemon());
      final ctx = navigator.currentContext;
      if (ctx != null) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          const SnackBar(
            content: Text('已重置后台爬虫连接池 (F5)'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    }

    void triggerF6Check() {
      final ctx = navigator.currentContext;
      if (ctx != null && store != null) {
        AutoSourceMaintenance.showCheckDialog(
          ctx,
          store: store!,
          repository: repository,
        );
      }
    }

    void triggerF12Log() {
      final ctx = navigator.currentContext;
      if (ctx == null) return;
      showDialog<void>(
        context: ctx,
        builder: (dialogCtx) => AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.bug_report_rounded),
              const SizedBox(width: 8),
              const Expanded(child: Text('运行诊断日志 (F12)')),
              TextButton(
                onPressed: () {
                  Clipboard.setData(
                    ClipboardData(text: RuntimeLog.entries.join('\n')),
                  );
                },
                child: const Text('复制全部'),
              ),
              TextButton(
                onPressed: () => RuntimeLog.clear(),
                child: const Text('清空'),
              ),
            ],
          ),
          content: SizedBox(
            width: 720,
            height: 460,
            child: ValueListenableBuilder<int>(
              valueListenable: RuntimeLog.revision,
              builder: (_, __, ___) {
                final items = RuntimeLog.entries.reversed.toList();
                if (items.isEmpty) {
                  return const Center(child: Text('暂无运行日志，请先打开或切换任意站源'));
                }
                return ListView.separated(
                  itemCount: items.length,
                  separatorBuilder: (_, __) => const Divider(height: 8),
                  itemBuilder: (_, i) {
                    final line = items[i];
                    final isErr = line.contains('问题]') || line.contains('异常]');
                    return SelectableText(
                      line,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontFamily: 'Consolas',
                        color: isErr ? Colors.redAccent : null,
                      ),
                    );
                  },
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.f5): triggerF5Reset,
        const SingleActivator(LogicalKeyboardKey.f6): triggerF6Check,
        const SingleActivator(LogicalKeyboardKey.f12): triggerF12Log,
      },
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Stack(
          children: [
            MoyiApp(
              repository: repository,
              store: store,
              bootstrapError: error?.toString(),
              onRetry: _initialize,
              television: device.television,
              version: device.version,
              navigatorKey: navigator,
            ),
            if (Platform.isWindows)
              _DesktopQuickToolbar(
                onReset: triggerF5Reset,
                onCheck: triggerF6Check,
                onLog: triggerF12Log,
              ),
          ],
        ),
      ),
    );
  }
}

class _DesktopQuickToolbar extends StatefulWidget {
  const _DesktopQuickToolbar({
    required this.onReset,
    required this.onCheck,
    required this.onLog,
  });

  final VoidCallback onReset;
  final VoidCallback onCheck;
  final VoidCallback onLog;

  @override
  State<_DesktopQuickToolbar> createState() => _DesktopQuickToolbarState();
}

class _DesktopQuickToolbarState extends State<_DesktopQuickToolbar> {
  bool _expanded = true;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      right: 14,
      bottom: 74,
      child: Material(
        color: Colors.transparent,
        child: _expanded
            ? Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.2),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _btn(Icons.refresh_rounded, 'F5 重置', widget.onReset),
                    const SizedBox(width: 6),
                    _btn(Icons.auto_fix_high_rounded, 'F6 测源', widget.onCheck),
                    const SizedBox(width: 6),
                    _btn(Icons.bug_report_rounded, 'F12 日志', widget.onLog),
                    const SizedBox(width: 4),
                    InkWell(
                      onTap: () => setState(() => _expanded = false),
                      borderRadius: BorderRadius.circular(14),
                      child: const Padding(
                        padding: EdgeInsets.all(4),
                        child: Icon(
                          Icons.keyboard_arrow_right_rounded,
                          color: Colors.white70,
                          size: 18,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            : InkWell(
                onTap: () => setState(() => _expanded = true),
                borderRadius: BorderRadius.circular(20),
                child: Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.6),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.2),
                    ),
                  ),
                  child: const Tooltip(
                    message: '展开快捷工具栏 (F5 / F6 / F12)',
                    child: Icon(
                      Icons.keyboard_rounded,
                      color: Colors.white70,
                      size: 18,
                    ),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _btn(IconData icon, String label, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white, size: 15),
            const SizedBox(width: 4),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
class MoyiApp extends StatefulWidget {
  const MoyiApp({
    super.key,
    required this.repository,
    this.store,
    this.bootstrapError,
    this.onRetry,
    this.television = false,
    this.version = appVersion,
    this.navigatorKey,
  });
  final AppRepository repository;
  final LocalStore? store;
  final String? bootstrapError;
  final VoidCallback? onRetry;
  final bool television;
  final String version;
  final GlobalKey<NavigatorState>? navigatorKey;

  @override
  State<MoyiApp> createState() => _MoyiAppState();
}

class _MoyiAppState extends State<MoyiApp> {
  DateTime? _bootShownAt;
  bool _bootMinElapsed = false;
  Timer? _bootTimer;

  @override
  void dispose() {
    _bootTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([widget.store]),
    builder: (_, __) => _application(),
  );

  bool get _bootVisible {
    final store = widget.store;
    if (store != null) {
      return _bootShownAt != null && !_bootMinElapsed;
    }
    _bootShownAt ??= DateTime.now();
    _bootTimer ??= Timer(xpBootMinDisplay, () {
      if (mounted) setState(() => _bootMinElapsed = true);
    });
    return true;
  }

  Widget _application() {
    final store = widget.store;
    final config = AppThemeConfig.forTheme(
      store?.appTheme ?? AppThemeMode.xpWindows,
    );
    appThemeNotifier.value = config.mode;
    final themeData = config.toThemeData();
    return MaterialApp(
      navigatorKey: widget.navigatorKey,
      navigatorObservers: [homeRouteObserver],
      title: appName,
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: themeData,
      darkTheme: themeData,
      themeMode: config.isDark ? ThemeMode.dark : ThemeMode.light,
      builder: (context, child) {
        final mode = store?.displayMode ?? 'auto';
        final tv = mode == 'television' || mode == 'auto' && widget.television;
        final theme = Theme.of(context);
        return WebFetchHost(
          child: AnnotatedRegion<SystemUiOverlayStyle>(
            value: AppTheme.systemBars(theme.brightness),
            child: AppThemeBackground(
              child: AppOrientationScope(
                television: tv,
                child: AppLayout(
                  television: tv,
                  version: widget.version,
                  child: Theme(
                    data: tv ? televisionTheme(theme) : theme,
                    child: Shortcuts(
                      shortcuts: const {
                        SingleActivator(
                          LogicalKeyboardKey.select,
                          includeRepeats: false,
                        ): ActivateIntent(),
                        SingleActivator(
                          LogicalKeyboardKey.gameButtonA,
                          includeRepeats: false,
                        ): ActivateIntent(),
                        SingleActivator(LogicalKeyboardKey.goBack):
                            DismissIntent(),
                      },
                      child: FocusTraversalGroup(
                        child: child!,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
      home: _bootVisible
          ? XpBootScreen(
              appName: appName,
              video: const BootVideo(),
              error: store == null ? widget.bootstrapError : null,
              onRetry: widget.onRetry,
            )
          : store!.locked
          ? ProfilesScreen(store: store, locked: true)
          : ExternalPyImportListener(
              store: store,
              repository: widget.repository,
              child: HomeScreen(
                key: ValueKey(
                  'profile-${store.profile.id}-${store.profileEpoch}',
                ),
                repository: widget.repository,
                store: store,
              ),
            ),
    );
  }
}
