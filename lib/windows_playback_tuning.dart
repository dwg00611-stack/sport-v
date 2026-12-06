import 'package:media_kit/media_kit.dart';

/// Windows 桌面端 libmpv 播放参数收敛点（1秒极速起播 + 后台大缓存预读版）。
class WindowsPlaybackTuning {
  WindowsPlaybackTuning._();

  static const hwdec = 'd3d11va-copy';

  static Future<void> apply(
    NativePlayer platform, {
    required bool local,
  }) async {
    Future<void> set(String key, String value) async {
      try {
        await platform.setProperty(key, value);
      } catch (_) {}
    }

    await set('hwdec', hwdec);

    if (!local) {
      await set('cache', 'yes');
      await set('cache-on-disk', 'no');
      await set('hr-seek', 'no');
      // 关键：只要收到前 1 秒数据就立刻开播第一帧，绝不傻等缓冲满才出画面
      await set('cache-pause-initial', 'no');
      await set('cache-pause-wait', '1');
      // 开播后后台持续预读最多 150MB / 120秒进内存，保障后续播放丝滑
      await set('demuxer-max-bytes', '150MiB');
      await set('demuxer-max-back-bytes', '50MiB');
      await set('cache-secs', '120');
      await set('demuxer-readahead-secs', '120');
      await set('network-timeout', '15');
    }

    await set('framedrop', 'vo');
    await set('video-sync', 'audio');
  }
}
