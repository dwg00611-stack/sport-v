import 'dart:async';
import 'core_bridge.dart';
import 'local_store.dart';
import 'py_bridge.dart';
import 'tvbox_config.dart';

/// 默认订阅源自动预设与定时静默更新器
class AutoSourceMaintenance {
  AutoSourceMaintenance._();

  /// 在这里填入你的默认订阅源链接（支持一条或多条 TVBox JSON 订阅链接）：
  static const List<({String name, String url})> defaultSubscriptions = [
    (name: '默认订阅源', url: 'https://你的订阅链接地址/tvbox.json'),
  ];

  static bool _running = false;
  static const _prefsLastSyncKey = 'auto_sub_last_sync_ms';
  static const _syncInterval = Duration(hours: 6);

  static Future<void> syncSubscriptionsAtStartup({
    required LocalStore store,
    required AppRepository repository,
    bool force = false,
  }) async {
    if (_running || store.locked) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final lastMs = store.preferences.getInt(_prefsLastSyncKey) ?? 0;
    if (!force && nowMs - lastMs < _syncInterval.inMilliseconds) {
      return;
    }

    _running = true;
    try {
      // 延迟 3 秒执行，不阻塞首屏启动
      await Future<void>.delayed(const Duration(seconds: 3));
      if (store.locked) return;

      final importer = TvBoxImporter(repository);
      final existingUrls = TvBoxConfigStore.configs
          .map((c) => c.url.trim())
          .where((u) => u.isNotEmpty)
          .toSet();

      // 1. 导入预设的默认订阅链接（若尚未添加）
      for (final item in defaultSubscriptions) {
        final url = item.url.trim();
        if (url.isEmpty || url.contains('你的订阅链接地址') || !url.startsWith('http')) {
          continue;
        }
        if (!existingUrls.contains(url)) {
          try {
            final report = await importer
                .importFromUrl(url, displayName: item.name)
                .timeout(const Duration(seconds: 35));
            RuntimeLog.record('订阅更新', '默认订阅「${item.name}」导入成功：${report.summary}');
          } catch (e) {
            RuntimeLog.record('源/网络问题', '默认订阅「${item.name}」导入失败: $e');
          }
        }
      }

      // 2. 自动刷新所有已保存的订阅源（含默认订阅和用户手动导入的订阅）
      final configs = List<TvBoxConfigRecord>.of(TvBoxConfigStore.configs);
      for (final cfg in configs) {
        if (cfg.url.trim().isEmpty || !cfg.url.trim().startsWith('http')) continue;
        try {
          final report = await importer
              .refreshConfig(cfg.configId)
              .timeout(const Duration(seconds: 35));
          RuntimeLog.record('订阅更新', '订阅「${cfg.name}」自动更新完成：${report.summary}');
        } catch (e) {
          RuntimeLog.record('源/网络问题', '订阅「${cfg.name}」更新失败: $e');
        }
      }

      store.refreshSiteRegistry();
      await store.preferences.setInt(_prefsLastSyncKey, nowMs);
    } catch (_) {
    } finally {
      _running = false;
    }
  }
}
