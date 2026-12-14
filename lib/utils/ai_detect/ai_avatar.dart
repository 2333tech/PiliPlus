import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:PiliPlus/http/init.dart';
import 'package:dio/dio.dart';

/// 头像「鲸鱼蓝」占比分析。
///
/// 算法与 dafeiyu-cleaner 的 `blueRatio` 一致：把头像缩到 32x32，逐像素转 HSV，
/// 饱和度 > 0.35、明度 > 0.18 且蓝色是最大通道、色相落在 205..250 的像素计为蓝，
/// 返回 blue / 1024。同一 URL 在进程内只取一次。
abstract final class AiAvatar {
  static final Map<String, Future<double?>> _cache =
      <String, Future<double?>>{};

  /// 返回蓝色像素占比（0..1）；取不到返回 null（等价于「无头像分」）。
  static Future<double?> blueRatio(String? url) {
    if (url == null || url.isEmpty) return Future<double?>.value();
    final key = url.split('@').first;
    return _cache.putIfAbsent(key, () => _compute(key));
  }

  /// 批量取色，总预算 [budget]、并发 [concurrency]，超时视为 null。
  static Future<Map<int, double?>> batch(
    Map<int, String?> faces, {
    Duration budget = const Duration(milliseconds: 1200),
    int concurrency = 4,
  }) async {
    final result = <int, double?>{};
    if (faces.isEmpty) return result;

    final entries = faces.entries.toList();
    final deadline = DateTime.now().add(budget);
    var next = 0;

    Future<void> worker() async {
      while (true) {
        final index = next++;
        if (index >= entries.length) return;
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) return;
        final entry = entries[index];
        result[entry.key] = await blueRatio(
          entry.value,
        ).timeout(remaining, onTimeout: () => null);
      }
    }

    await Future.wait<void>([
      for (var i = 0; i < concurrency; i++) worker(),
    ]);
    return result;
  }

  static Future<double?> _compute(String key) async {
    try {
      final src =
          (key.startsWith('http:') ? 'https:${key.substring(5)}' : key) +
          '@48w_48h.png';
      final res = await Request().get(
        src,
        options: Options(responseType: ResponseType.bytes),
      );
      final data = res.data;
      if (data is! List<int>) return null;
      final bytes = data is Uint8List ? data : Uint8List.fromList(data);
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: 32,
        targetHeight: 32,
      );
      final frame = await codec.getNextFrame();
      final image = frame.image;
      final pixels = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      image.dispose();
      codec.dispose();
      if (pixels == null) return null;
      return _blueRatio(pixels);
    } catch (_) {
      return null;
    }
  }

  static double _blueRatio(ByteData pixels) {
    final data = pixels.buffer.asUint8List(
      pixels.offsetInBytes,
      pixels.lengthInBytes,
    );
    var blue = 0;
    for (var i = 0; i + 3 < data.length; i += 4) {
      final r = data[i] / 255;
      final g = data[i + 1] / 255;
      final b = data[i + 2] / 255;
      final mx = math.max(r, math.max(g, b));
      final mn = math.min(r, math.min(g, b));
      final v = mx;
      final s = mx == 0 ? 0.0 : (mx - mn) / mx;
      if (s <= 0.35 || v <= 0.18 || mx != b) continue;
      var h = mx == mn ? 0.0 : 60 * (4 + (r - g) / (mx - mn));
      if (h < 0) h += 360;
      if (h >= 205 && h <= 250) blue++;
    }
    return blue / 1024;
  }
}
