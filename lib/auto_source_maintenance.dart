import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'core_bridge.dart';
import 'local_store.dart';
import 'models.dart';
import 'py_bridge.dart';
import 'tvbox_config.dart';

class AutoSourceMaintenance {
  AutoSourceMaintenance._();

  /// 如需预设默认订阅链接，可填在这里（不填则自动检测你在软件内手动导入的所有订阅源）
  static const List<({String name, String url})> defaultSubscriptions = [
    // (name: '默认订阅源', url: 'https://你的订阅地址/tvbox.json'),
  ];

  static bool _checking = false;
  static const _prefsLastCheckKey = 'source_update_check_ms';
  static const _prefsHashPrefix = 'sub_content_hash_';
  static const _prefsAutoHiddenKey = 'auto_hidden_failed_sites_v1';

  static Set<String> _getAutoHidden(LocalStore store) {
    final raw = store.preferences.getString(_prefsAutoHiddenKey);
    if (raw == null || raw.isEmpty) return <String>{};
    try {
      final list = jsonDecode(raw);
      if (list is List) return list.whereType<String>().toSet();
    } catch (_) {}
    return <String>{};
  }

  static Future<void> _saveAutoHidden(LocalStore store, Set<String> ids) async {
    await store.preferences.setString(_prefsAutoHiddenKey, jsonEncode(ids.toList()));
  }

  /// 一键恢复所有因失效而被自动隐藏的站源
  static Future<int> restoreAutoHiddenSites(LocalStore store) async {
    final autoHidden = _getAutoHidden(store);
    int restored = 0;
    for (final id in autoHidden) {
      try {
        await store.setSiteVisible(id, true);
        restored++;
      } catch (_) {}
    }
    await _saveAutoHidden(store, <String>{});
    store.refreshSiteRegistry();
    return restored;
  }

  /// 开机静默检查订阅更新与站源状态（每 12 小时自动检查一次）
  static Future<void> checkAtStartup({
    required LocalStore store,
    required AppRepository repository,
  }) async {
    if (store.locked) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final lastMs = store.preferences.getInt(_prefsLastCheckKey) ?? 0;
    if (nowMs - lastMs < const Duration(hours: 12).inMilliseconds) return;

    await Future<void>.delayed(const Duration(seconds: 4));
    if (store.locked) return;
    await runInteractiveCheck(store: store, repository: repository, silent: true);
    await store.preferences.setInt(_prefsLastCheckKey, nowMs);
  }

  /// 执行订阅更新检测 + 失效源自动隐藏 + 订阅更新/恢复后自动重新开启（按 F6 调用）
  static Future<List<String>> runInteractiveCheck({
    required LocalStore store,
    required AppRepository repository,
    bool silent = false,
    void Function(String line)? onProgress,
  }) async {
    final reportLines = <String>[];
    void log(String msg) {
      reportLines.add(msg);
      onProgress?.call(msg);
      RuntimeLog.record('源维护', msg);
    }

    if (_checking) {
      log('检测任务正在进行中，请稍候...');
      return reportLines;
    }
    _checking = true;
    try {
      final importer = TvBoxImporter(repository);
      final autoHidden = _getAutoHidden(store);

      // 1. 导入预设默认订阅（若尚未添加）
      final existingUrls = TvBoxConfigStore.configs
          .map((c) => c.url.trim())
          .where((u) => u.isNotEmpty)
          .toSet();
      for (final item in defaultSubscriptions) {
        final url = item.url.trim();
        if (url.isEmpty || !url.startsWith('http') || existingUrls.contains(url)) {
          continue;
        }
        try {
          final r = await importer
              .importFromUrl(url, displayName: item.name)
              .timeout(const Duration(seconds: 25));
          log('🟢 [新默认订阅] 「${item.name}」已导入：${r.summary}');
        } catch (e) {
          log('🔴 [默认订阅失败] 「${item.name}」：$e');
        }
      }

      // 2. 检测所有已保存订阅源是否有更新：有更新时重新拉取并重新开启该订阅旗下所有站源
      final configs = List<TvBoxConfigRecord>.of(TvBoxConfigStore.configs);
      for (final cfg in configs) {
        final url = cfg.url.trim();
        if (url.isEmpty || !url.startsWith('http')) continue;
        try {
          final rawText = await TvBoxImporter.fetchText(
            url,
            bodyTimeout: const Duration(seconds: 20),
          );
          final newHash = sha256.convert(utf8.encode(rawText)).toString();
          final oldHash =
              store.preferences.getString('$_prefsHashPrefix${cfg.configId}') ?? '';
          if (oldHash != newHash) {
            final r = await importer
                .refreshConfig(cfg.configId)
                .timeout(const Duration(seconds: 30));
            await store.preferences.setString('$_prefsHashPrefix${cfg.configId}', newHash);

            final updatedCfg = TvBoxConfigStore.configFor(cfg.configId);
            int reopened = 0;
            if (updatedCfg != null) {
              for (final s in updatedCfg.sites) {
                final sid = s.coreId.isNotEmpty ? s.coreId : s.siteId;
                if (sid.isEmpty) continue;
                try {
                  await store.setSiteVisible(sid, true);
                  autoHidden.remove(sid);
                  reopened++;
                } catch (_) {}
              }
            }
            log('🟢 [订阅已更新] 「${cfg.name}」：${r.summary}（已重新开启 $reopened 个站点）');
          } else {
            log('✅ [订阅无变化] 「${cfg.name}」（共 ${cfg.sites.length} 站）');
          }
        } catch (e) {
          log('🔴 [订阅拉取失败] 「${cfg.name}」：$e');
        }
      }

      // 3. 复查此前“自动隐藏的失效源”：若已恢复连通，自动重新开启显示
      final allSiteMap = {for (final s in store.sources) s.id: s};
      final toRecheck = autoHidden.where(allSiteMap.containsKey).toList();
      if (toRecheck.isNotEmpty) {
        log('--- 正在复查 ${toRecheck.length} 个曾自动隐藏的站源是否已恢复 ---');
        for (var i = 0; i < toRecheck.length; i += 6) {
          final batch = toRecheck.skip(i).take(6).toList();
          await Future.wait(batch.map((id) async {
            final site = allSiteMap[id]!;
            try {
              final cats = await repository
                  .categories(site.id, force: true)
                  .timeout(const Duration(seconds: 6));
              if (cats.isNotEmpty) {
                await store.setSiteVisible(site.id, true);
                autoHidden.remove(site.id);
                log('🟢 [已恢复并重新开启] ${site.name}');
              }
            } catch (_) {}
          }));
        }
      }

      // 4. 检测当前显示中的站源：失效/超时则自动隐藏
      final activeSites = store.visibleSources
          .where((s) => s.section == SourceSite.sectionVideo && s.id != 'hongguo')
          .toList();
      log('--- 开始测速并清理 ${activeSites.length} 个当前显示中站源 ---');

      int okCount = 0;
      int hiddenCount = 0;

      for (var i = 0; i < activeSites.length; i += 6) {
        final batch = activeSites.skip(i).take(6).toList();
        await Future.wait(batch.map((site) async {
          final sw = Stopwatch()..start();
          try {
            final cats = await repository
                .categories(site.id, force: true)
                .timeout(const Duration(seconds: 6));
            sw.stop();
            if (cats.isEmpty) throw StateError('空分类');
            okCount++;
            log('🟢 [可用 ${sw.elapsedMilliseconds}ms] ${site.name}');
          } catch (_) {
            try {
              await store.setSiteVisible(site.id, false);
              autoHidden.add(site.id);
              hiddenCount++;
              log('🔴 [失效已自动隐藏] ${site.name}');
            } catch (_) {
              log('🔴 [超时/失效] ${site.name}');
            }
          }
        }));
      }

      await _saveAutoHidden(store, autoHidden);
      store.refreshSiteRegistry();
      log('=== 维护完成：🟢 保留可用 $okCount 个 | 🔴 失效已隐藏 $hiddenCount 个 ===');
    } finally {
      _checking = false;
    }
    return reportLines;
  }

  /// 弹出可视化的源更新与健康检测结果对话框（按 F6 调用）
  static void showCheckDialog(
    BuildContext context, {
    required LocalStore store,
    required AppRepository repository,
  }) {
    final linesNotifier = ValueNotifier<List<String>>(['正在检测订阅更新与清理失效站源...']);
    unawaited(
      runInteractiveCheck(
        store: store,
        repository: repository,
        onProgress: (line) {
          linesNotifier.value = [...linesNotifier.value, line];
        },
      ),
    );

    showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.auto_fix_high_rounded),
            SizedBox(width: 8),
            Text('源更新检测与失效自动清理 (F6)'),
          ],
        ),
        content: SizedBox(
          width: 680,
          height: 440,
          child: ValueListenableBuilder<List<String>>(
            valueListenable: linesNotifier,
            builder: (_, lines, __) => ListView.builder(
              itemCount: lines.length,
              itemBuilder: (_, i) {
                final text = lines[i];
                final isBad = text.startsWith('🔴');
                final isGood = text.startsWith('🟢');
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: SelectableText(
                    text,
                    style: TextStyle(
                      fontSize: 13,
                      fontFamily: 'Consolas',
                      color: isBad
                          ? Colors.redAccent
                          : (isGood ? Colors.greenAccent : null),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              final count = await restoreAutoHiddenSites(store);
              linesNotifier.value = [
                ...linesNotifier.value,
                '✅ 已手动恢复 $count 个曾自动隐藏的站源',
              ];
            },
            child: const Text('恢复全部自动隐藏源'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}
