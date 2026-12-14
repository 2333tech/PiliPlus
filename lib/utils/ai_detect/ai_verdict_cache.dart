import 'package:PiliPlus/utils/ai_detect/ai_detector.dart';

/// 页面判定结果缓存，供评论条目读取（角标）。
///
/// 判定发生在评论拉取阶段（`ReplyGrpc`），渲染阶段只读缓存，避免重复计算。
/// 容量上限 512，条目 15 分钟后失效。
abstract final class AiVerdictCache {
  static const int _capacity = 512;
  static const Duration _ttl = Duration(minutes: 15);

  static final Map<int, ({AiVerdict verdict, DateTime at})> _store =
      <int, ({AiVerdict verdict, DateTime at})>{};

  static AiVerdict? of(int mid) {
    final entry = _store.remove(mid);
    if (entry == null) return null;
    if (DateTime.now().difference(entry.at) > _ttl) return null;
    // 重新插入以实现 LRU 触碰
    _store[mid] = entry;
    return entry.verdict;
  }

  static void put(AiVerdict verdict) {
    _store
      ..remove(verdict.mid)
      ..[verdict.mid] = (verdict: verdict, at: DateTime.now());
    while (_store.length > _capacity) {
      _store.remove(_store.keys.first);
    }
  }

  static void clear() => _store.clear();
}
