import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'core_bridge.dart';
import 'local_store.dart';
import 'models.dart';
import 'site_health.dart';
import 'tvbox_config.dart';

/// 开机后台自动源巡检与订阅更新器：
/// 1. 静默检查并预热已保存的 TVBox 订阅链接；
/// 2. 并发巡检所有站源连通性（单源 6 秒超时），自动将不可达的失效源加入隐藏列表、可用源自动显示并提升健康分。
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
      await Future<void>.delayed(const Duration(seconds: 4));
      if (store.locked) return;

      // 1. 检查所有已保存的 TVBox 外部订阅链接连通性
      try {
        for (final cfg in TvBoxConfigStore.configs) {
          final url = cfg.url.trim();
          if (url.startsWith('http')) {
            await http
                .get(Uri.parse(url))
                .timeout(const Duration(seconds: 10))
                .catchError((_) => http.Response('', 500));
          }
        }
      } catch (_) {}

      // 2. 并发分批探测所有站源状态（每批 6 个并发，单源 6 秒超时）
      final allSources = List<SourceSite>.of(store.sources);
      final hidden = Set<String>.of(store.hiddenSites);
      var changed = false;

      const batchSize = 6;
      for (var i = 0; i < allSources.length; i += batchSize) {
        if (store.locked) break;
        final batch = allSources.skip(i).take(batchSize).toList();
        await Future.wait(batch.map((site) async {
          final sw = Stopwatch()..start();
          final ok = await _probeSingleSource(repository, site);
          sw.stop();
          if (ok) {
            SiteHealthStore.instance.recordSearch(
              site.id,
              ok: true,
              items: 1,
              elapsedMs: sw.elapsedMilliseconds,
            );
            if (hidden.remove(site.id)) changed = true;
          } else {
            SiteHealthStore.instance.recordSearch(
              site.id,
              ok: false,
              items: 0,
              elapsedMs: sw.elapsedMilliseconds,
            );
            // 始终保留官方红果源与用户手动导入的自定义源不被自动隐藏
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
      debugPrint(
        '[AutoSourceMaintenance] 自动源更新与巡检完成，当前可用源数量: ${allSources.length - hidden.length}',
      );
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
      // 1. 验证仓库内该站点状态可正常读取且无异常抛出
      await repository
          .sourceStatus(site.id)
          .timeout(const Duration(seconds: 6));

      // 2. 如果该站配置了直接访问 URL，探测其 HTTP 响应状态（6 秒超时）
      final siteUrl = site.url.trim();
      if (siteUrl.startsWith('http')) {
        final resp = await http
            .get(Uri.parse(siteUrl))
            .timeout(const Duration(seconds: 6));
        if (resp.statusCode >= 500 || resp.statusCode == 404) {
          return false;
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}
