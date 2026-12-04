import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'core_bridge.dart';
import 'local_store.dart';
import 'm3u_subscriptions.dart';
import 'models.dart';
import 'site_health.dart';
import 'tvbox_config.dart';

/// 开机后台自动源巡检与订阅更新器：
/// 1. 静默刷新已添加的 TVBox 配置订阅与 M3U 直播订阅；
/// 2. 并发测活所有站源（单源 6 秒超时），自动显示可用源、隐藏失效/超时源。
class AutoSourceMaintenance {
  AutoSourceMaintenance._();

  static bool _running = false;
  static const _prefsLastCheckKey = 'auto_source_last_check_ms';
  static const _checkInterval = Duration(hours: 12);

  static Future<void> runAtStartup({
    required LocalStore store,
    required AppRepository repository,
    bool force = false,
  }) async {
    if (_running || store.locked) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final lastMs = store.preferences.getInt(_prefsLastCheckKey) ?? 0;
    if (!force && nowMs - lastMs < _checkInterval.inMilliseconds) {
      return;
    }

    _running = true;
    try {
      // 延迟 4 秒启动，避免抢占首屏加载带宽
      await Future<void>.delayed(const Duration(seconds: 4));
      if (store.locked) return;

      // 1. 自动静默刷新已保存的 TVBox 订阅配置
      try {
        for (final cfg in TvBoxConfigStore.configs) {
          if (cfg.url.trim().isNotEmpty) {
            await TvBoxConfigStore.refresh(cfg.id, store.preferences)
                .timeout(const Duration(seconds: 15))
                .catchError((_) {});
          }
        }
      } catch (_) {}

      // 2. 自动静默刷新已保存的 M3U 直播订阅
      try {
        await store.refreshAllM3uSubscriptions()
            .timeout(const Duration(seconds: 15))
            .catchError((_) {});
      } catch (_) {}

      // 3. 并发分批测活所有站源（每批 6 个并发，单源 6 秒超时）
      final allSources = List<SourceSite>.of(store.sources);
      final hidden = Set<String>.of(store.hiddenSites);
      var changed = false;

      const batchSize = 6;
      for (var i = 0; i < allSources.length; i += batchSize) {
        if (store.locked) break;
        final batch = allSources.skip(i).take(batchSize).toList();
        await Future.wait(batch.map((site) async {
          final ok = await _probeSingleSource(repository, site);
          if (ok) {
            SiteHealthStore.instance.recordSuccess(site.id);
            if (hidden.remove(site.id)) changed = true;
          } else {
            SiteHealthStore.instance.recordFailure(site.id);
            // 始终保留用户手动导入的自定义源与官方红果源不被隐藏，其余失效内置源自动隐藏
            final keepVisible =
                site.id == 'hongguo' || SourceSite.isCustomId(site.id);
            if (!keepVisible && hidden.add(site.id)) {
              changed = true;
            }
          }
        }));
      }

      if (changed) {
        await store.preferences.setString(
          'hiddenSites',
          jsonEncode(hidden.toList()),
        );
        store.refreshSiteRegistry();
      }
      await store.preferences.setInt(_prefsLastCheckKey, nowMs);
      debugPrint('[AutoSourceMaintenance] 自动源更新与巡检完成，可用源数量: ${allSources.length - hidden.length}');
    } catch (_) {
    } finally {
      _running = false;
    }
  }

  static Future<bool> _probeSingleSource(
    AppRepository repository,
    SourceSite site,
  ) async {
    try {
      // 探测拉取该站点的首页/分类目录，6 秒内能拉出数据即判定为可用源
      final page = await repository
          .browse(source: site.id, page: 1)
          .timeout(const Duration(seconds: 6));
      return page.items.isNotEmpty || page.categories.isNotEmpty;
    } catch (_) {
      return false;
    }
  }
}
