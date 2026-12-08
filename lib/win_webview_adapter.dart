import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';
import 'package:webview_windows/webview_windows.dart' as win;

class WindowsTextureWebViewPlatform extends WebViewPlatform {
  static void registerWith() {
    WebViewPlatform.instance = WindowsTextureWebViewPlatform();
  }

  @override
  PlatformWebViewController createPlatformWebViewController(
    PlatformWebViewControllerCreationParams params,
  ) {
    return WindowsTextureWebViewController(params);
  }

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(
    PlatformNavigationDelegateCreationParams params,
  ) {
    return WindowsTextureNavigationDelegate(params);
  }

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(
    PlatformWebViewWidgetCreationParams params,
  ) {
    return WindowsTextureWebViewWidget(params);
  }

  @override
  PlatformWebViewCookieManager createPlatformCookieManager(
    PlatformWebViewCookieManagerCreationParams params,
  ) {
    return WindowsTextureCookieManager(params);
  }
}

class WindowsTextureNavigationDelegate extends PlatformNavigationDelegate {
  WindowsTextureNavigationDelegate(super.params) : super.implementation();

  NavigationRequestCallback? onNavigationRequest;
  PageEventCallback? onPageStarted;
  PageEventCallback? onPageFinished;
  WebResourceErrorCallback? onWebResourceError;
  ProgressCallback? onProgress;
  UrlChangeCallback? onUrlChange;

  @override
  Future<void> setOnNavigationRequest(
    NavigationRequestCallback onNavigationRequest,
  ) async {
    this.onNavigationRequest = onNavigationRequest;
  }

  @override
  Future<void> setOnPageStarted(PageEventCallback onPageStarted) async {
    this.onPageStarted = onPageStarted;
  }

  @override
  Future<void> setOnPageFinished(PageEventCallback onPageFinished) async {
    this.onPageFinished = onPageFinished;
  }

  @override
  Future<void> setOnWebResourceError(
    WebResourceErrorCallback onWebResourceError,
  ) async {
    this.onWebResourceError = onWebResourceError;
  }

  @override
  Future<void> setOnProgress(ProgressCallback onProgress) async {
    this.onProgress = onProgress;
  }

  @override
  Future<void> setOnUrlChange(UrlChangeCallback onUrlChange) async {
    this.onUrlChange = onUrlChange;
  }

  @override
  Future<void> setOnHttpAuthRequest(
    HttpAuthRequestCallback onHttpAuthRequest,
  ) async {}

  @override
  Future<void> setOnHttpError(HttpResponseErrorCallback onHttpError) async {}
}

class WindowsTextureWebViewController extends PlatformWebViewController {
  WindowsTextureWebViewController(super.params) : super.implementation() {
    _ready = _init();
  }

  final win.WebviewController _win = win.WebviewController();
  late final Future<void> _ready;
  WindowsTextureNavigationDelegate? _delegate;
  String _currentUrl = 'about:blank';
  final Map<String, JavaScriptChannelParams> _channels = {};

  Future<void> _init() async {
    await _win.initialize();
    await _win.setPopupWindowPolicy(win.WebviewPopupWindowPolicy.deny);
    _win.url.listen((url) {
      _currentUrl = url;
      _delegate?.onUrlChange?.call(UrlChange(url: url));
    });
    _win.loadingState.listen((state) {
      if (state == win.LoadingState.loading) {
        _delegate?.onProgress?.call(30);
        _delegate?.onPageStarted?.call(_currentUrl);
      } else if (state == win.LoadingState.navigationCompleted) {
        _delegate?.onProgress?.call(100);
        _injectChannels();
        _delegate?.onPageFinished?.call(_currentUrl);
      }
    });
    _win.webMessage.listen((msg) {
      if (msg is Map && msg['__flutter_channel'] != null) {
        final name = msg['__flutter_channel'].toString();
        final data = msg['message']?.toString() ?? '';
        _channels[name]?.onMessageReceived(JavaScriptMessage(message: data));
      }
    });
  }
   Future<void> _injectChannels() async {
    if (_channels.isEmpty) return;
    final buf = StringBuffer();
    for (final name in _channels.keys) {
      buf.writeln('''
window.$name = window.$name || {
  postMessage: function(msg) {
    if (window.chrome && window.chrome.webview) {
      window.chrome.webview.postMessage({ __flutter_channel: "$name", message: String(msg) });
    }
  }
};
''');
    }
    try {
      await _win.executeScript(buf.toString());
    } catch (_) {}
  }

  @override
  Future<void> setPlatformNavigationDelegate(
    PlatformNavigationDelegate handler,
  ) async {
    if (handler is WindowsTextureNavigationDelegate) {
      _delegate = handler;
    }
  }

  @override
  Future<void> loadRequest(LoadRequestParams params) async {
    await _ready;
    _currentUrl = params.uri.toString();
    await _win.loadUrl(_currentUrl);
  }

  @override
  Future<void> loadHtmlString(String html, {String? baseUrl}) async {
    await _ready;
    await _win.loadStringContent(html);
  }

  @override
  Future<void> loadFile(String absoluteFilePath) async {
    await _ready;
    await _win.loadUrl(Uri.file(absoluteFilePath).toString());
  }

  @override
  Future<void> loadFlutterAsset(String key) async {}

  @override
  Future<String?> currentUrl() async => _currentUrl;

  @override
  Future<bool> canGoBack() async => true;

  @override
  Future<bool> canGoForward() async => false;

  @override
  Future<void> goBack() async {
    await _ready;
    await _win.goBack();
  }

  @override
  Future<void> goForward() async {
    await _ready;
    await _win.goForward();
  }

  @override
  Future<void> reload() async {
    await _ready;
    await _win.reload();
  }

  @override
  Future<void> clearCache() async {
    await _ready;
    await _win.clearCache();
  }

  @override
  Future<void> clearLocalStorage() async {}

  @override
  Future<void> runJavaScript(String javaScript) async {
    await _ready;
    await _win.executeScript(javaScript);
  }

  @override
  Future<Object> runJavaScriptReturningResult(String javaScript) async {
    await _ready;
    final res = await _win.executeScript(javaScript);
    return res ?? '';
  }

  @override
  Future<void> addJavaScriptChannel(
    JavaScriptChannelParams javaScriptChannelParams,
  ) async {
    _channels[javaScriptChannelParams.name] = javaScriptChannelParams;
    await _ready;
    await _injectChannels();
  }

  @override
  Future<void> removeJavaScriptChannel(String javaScriptChannelName) async {
    _channels.remove(javaScriptChannelName);
  }

  @override
  Future<String?> getTitle() async => null;

  @override
  Future<void> scrollTo(int x, int y) async {}

  @override
  Future<void> scrollBy(int x, int y) async {}

  @override
  Future<Offset> getScrollPosition() async => Offset.zero;

  @override
  Future<void> enableZoom(bool enabled) async {}

  @override
  Future<void> setBackgroundColor(Color color) async {
    await _ready;
    await _win.setBackgroundColor(color);
  }

  @override
  Future<void> setJavaScriptMode(JavaScriptMode javaScriptMode) async {}

  @override
  Future<void> setUserAgent(String? userAgent) async {}

  @override
  Future<void> setOnPlatformPermissionRequest(
    void Function(PlatformWebViewPermissionRequest request) onPermissionRequest,
  ) async {}

  @override
  Future<void> setOnConsoleMessage(
    void Function(JavaScriptConsoleMessage consoleMessage) onConsoleMessage,
  ) async {}

  @override
  Future<void> setOnJavaScriptAlertDialog(
    Future<void> Function(JavaScriptAlertDialogRequest request)
        onJavaScriptAlertDialog,
  ) async {}

  @override
  Future<void> setOnJavaScriptConfirmDialog(
    Future<bool> Function(JavaScriptConfirmDialogRequest request)
        onJavaScriptConfirmDialog,
  ) async {}

  @override
  Future<void> setOnJavaScriptPromptDialog(
    Future<String> Function(JavaScriptPromptDialogRequest request)
        onJavaScriptPromptDialog,
  ) async {}

  @override
  Future<void> setOverScrollMode(WebViewOverScrollMode mode) async {}
}

class WindowsTextureWebViewWidget extends PlatformWebViewWidget {
  WindowsTextureWebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) {
    final ctrl = params.controller as WindowsTextureWebViewController;
    return FutureBuilder<void>(
      future: ctrl._ready,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const SizedBox.shrink();
        }
        return win.Webview(ctrl._win);
      },
    );
  }
}

class WindowsTextureCookieManager extends PlatformWebViewCookieManager {
  WindowsTextureCookieManager(super.params) : super.implementation();

  @override
  Future<bool> clearCookies() async => true;

  @override
  Future<void> setCookie(WebViewCookie cookie) async {}
}
