import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart'
    as android_webview;
import 'package:webview_windows/webview_windows.dart' as win_webview;

import '../core_bridge.dart';
import 'mini_app_ad_filter.dart';
import 'mini_app_bridge.dart';
import 'mini_app_manifest.dart';
import 'mini_app_runtime.dart';
import 'mini_app_sdk.dart';
import 'mini_app_settings.dart';
import 'mini_app_sources.dart';
import '../playback_sniffer.dart';
import '../playback_sniff_verify.dart';
import 'haikuo/haikuo_runner_page.dart';

/// 一次内嵌播放的参数：播放器槽位据此建 [HaikuoPlayerView]。
/// 小程序侧不带选集表（详情页自己的选集按钮每次重新调 player.open），
/// 换源/切集走控制器的递送，不重建视图。
class _InlinePlay {
  const _InlinePlay({
    required this.url,
    required this.title,
    this.headers = const {},
  });

  final String url;
  final String title;

  /// 取流请求头（source.play 回的 header 原样带上，如 Referer/UA）。
  final Map<String, String> headers;
}

class MiniAppHostPage extends StatefulWidget {
  const MiniAppHostPage({
    super.key,
    required this.manifest,
    required this.runtime,
    required this.settings,
    this.launchOptions = const <String, dynamic>{},
    this.playerFactory,
    this.videoBuilder,
    this.repository,
  });

  final MiniAppManifest manifest;
  final MiniAppRuntime runtime;
  final MiniAppSettings settings;
  final Map<String, dynamic> launchOptions;

  /// 宿主仓库（主界面同一实例）：传给数据桥提供者接 JS 蜘蛛 /
  /// idj 插件站的取数链；不是 NativeRepository 时提供者按无链
  /// 口径处理（这类站不进清单），不另起直调通道。
  final AppRepository? repository;

  /// 测试注入播放器：默认内嵌视图直接 new Player()。
  final Player Function()? playerFactory;

  /// 测试注入视频画面：默认真实 Video + VideoController；传了它
  /// 就不建 VideoController（假播放器没有平台 handle）。
  final WidgetBuilder? videoBuilder;

  @override
  State<MiniAppHostPage> createState() => _MiniAppHostPageState();
}

class _MiniAppHostPageState extends State<MiniAppHostPage> {
  WebViewController? _controller;
  win_webview.WebviewController? _winController;
  MiniAppInstance? _instance;
  MiniAppBridge? _bridge;
  Map<String, dynamic> _playerState = const {'opened': false};
  String? _error;
  bool _loading = true;
  bool _showLoadingOverlay = false;
  String _loadingMessage = '';
  // 详情页内嵌播放：非空时播放器顶在 WebView 上方，详情页保持
  // 可见可滑，不推新页面（与片库详情页的钉顶播放器同一布局）。
  _InlinePlay? _inline;

  /// 上一次嗅探找流是否以超时收口：与用户手动返回（静默取消）
  /// 区分，超时要在页面上如实提示「无法获取播放链接」。
  bool _sniffTimedOut = false;
  // 内嵌播放器的递送控制器：已在播时新的 player.open 经它换源。
  HaikuoPlayerController? _playerController;
  bool _inlineFullscreen = false;
  // 内嵌视频的宽高比（videoParams 到达前默认 16:9）：槽位按它算高。
  double _inlineAspectRatio = 16 / 9;
  // 内嵌播放会话序号：每次新建播放器加一，视图以它为 key——
  // 关闭后同帧内重开也不会复用旧视图状态；递送换源不加一，
  // 视图状态保持、只换媒体。
  int _playerSession = 0;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _winController?.dispose();
    widget.runtime.markBackground(widget.manifest.appId);
    super.dispose();
  }

  Future<void> _start() async {
    try {
      final instance = await widget.runtime.ensureRunning(widget.manifest);
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      // 封面改写与图片代理共用同一个 provider：改写指向本实例
      // 的服务基址（WebView 已在用的地址），/pyproxy 路由走
      // provider 的 proxyFetch（蜘蛛 localProxy 现成路径）。
      final hostRepository = widget.repository;
      final sourceProvider = HostMiniAppSourceProvider(
        imageBaseUrl: instance.baseUrl,
        repository: hostRepository is NativeRepository
            ? hostRepository
            : null,
      );
      instance.server.proxyFetch = sourceProvider.proxyFetch;
      late final MiniAppBridge bridge;
      bridge = MiniAppBridge(
        manifest: widget.manifest,
        appDir: instance.dir,
        prefs: prefs,
        sourceProvider: sourceProvider,
        launchOptions: widget.launchOptions,
        callbacks: MiniAppBridgeCallbacks(
          evaluateJavascript: (js) async {
            if (Platform.isWindows) {
              final winCtrl = _winController;
              if (winCtrl != null) {
                await winCtrl.executeScript(js);
              }
              return;
            }
            final controller = _controller;
            if (controller != null) {
              await controller.runJavaScript(js);
            }
          },
          showToast: (message) {
            if (!mounted || message.isEmpty) return;
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
              SnackBar(content: Text(message)),
            );
          },
          showLoading: (message) {
            if (!mounted) return;
            setState(() {
              _showLoadingOverlay = true;
              _loadingMessage = message ?? '';
            });
          },
          hideLoading: () {
            if (!mounted) return;
            setState(() => _showLoadingOverlay = false);
          },
          confirm: ({required title, required content}) async {
            if (!mounted) return false;
            final result = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: Text(title),
                content: Text(content),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('确定'),
                  ),
                ],
              ),
            );
            return result ?? false;
          },
          actionSheet: (items) async {
            if (!mounted) return -1;
            final result = await showModalBottomSheet<int>(
              context: context,
              builder: (context) => SafeArea(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: items.length,
                  itemBuilder: (context, index) => ListTile(
                    title: Text(items[index]),
                    onTap: () => Navigator.pop(context, index),
                  ),
                ),
              ),
            );
            return result ?? -1;
          },
          navigateTo: (path) async {
            final base = _instance?.baseUrl;
            if (base == null) return;
            final clean = path.startsWith('/') ? path.substring(1) : path;
            if (Platform.isWindows) {
              final winCtrl = _winController;
              if (winCtrl != null) {
                await winCtrl.loadUrl('$base/$clean');
              }
              return;
            }
            final controller = _controller;
            if (controller == null) return;
            await controller.loadRequest(Uri.parse('$base/$clean'));
          },
          navigateBack: () async {
            if (Platform.isWindows) {
              final winCtrl = _winController;
              if (winCtrl != null) {
                await winCtrl.goBack();
              } else if (mounted) {
                Navigator.pop(context);
              }
              return;
            }
            final controller = _controller;
            if (controller == null) return;
            if (await controller.canGoBack()) {
              await controller.goBack();
            } else if (mounted) {
              Navigator.pop(context);
            }
          },
          exit: () {
            if (mounted) Navigator.pop(context);
          },
          openMiniApp: (appId) async {
            if (!mounted) return;
            final base = await widget.runtime.resolveUrl(appId);
            if (!mounted) return;
            if (base == null) {
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                const SnackBar(content: Text('目标小程序未安装')),
              );
              return;
            }
            final installed = await widget.runtime.store.listInstalled();
            final target = installed.where((e) => e.appId == appId).firstOrNull;
            if (target == null || !mounted) return;
            await Navigator.push<void>(
              context,
              MaterialPageRoute<void>(
                builder: (_) => MiniAppHostPage(
                  manifest: target,
                  runtime: widget.runtime,
                  settings: widget.settings,
                ),
              ),
            );
          },
          resolveMiniAppUrl: (appId) => widget.runtime.resolveUrl(appId),
          log: (message) => debugPrint(message),
          openPlayer: _openPlayer,
          playerState: () => Map<String, dynamic>.from(_playerState),
        ),
      );
      _bridge = bridge;

      if (Platform.isWindows) {
        final winCtrl = win_webview.WebviewController();
        await winCtrl.initialize();
        await winCtrl.setBackgroundColor(Colors.transparent);
        await winCtrl.setPopupWindowPolicy(
          win_webview.WebviewPopupWindowPolicy.deny,
        );
        winCtrl.loadingState.listen((state) async {
          if (state == win_webview.LoadingState.navigationCompleted) {
            if (!mounted) return;
            setState(() => _loading = false);
            await _injectSdk();
            await bridge.emit('app.show');
          }
        });
        await winCtrl.loadUrl(instance.server.entryUrl());
        if (!mounted) {
          winCtrl.dispose();
          return;
        }
        setState(() {
          _instance = instance;
          _winController = winCtrl;
          _error = null;
        });
        return;
      }

      final controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
