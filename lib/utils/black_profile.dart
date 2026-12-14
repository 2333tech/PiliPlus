import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models_new/member_card_info/data.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter/foundation.dart' show VoidCallback;

/// 本地黑名单成员的账号信息（头像 + 昵称）。
///
/// 按 mid 单键存放于 `GStorage.blackProfile`，值为 `[state, name, face]` 的
/// primitive 列表，无需 TypeAdapter；单条约 120~180 B。
class BlackProfile {
  const BlackProfile({
    required this.name,
    required this.face,
    this.gone = false,
  });

  /// 账号已注销/不可用。写入后不再对该 mid 发起请求（永久负缓存）。
  static const BlackProfile unavailable = BlackProfile(
    name: '账号已注销',
    face: '',
    gone: true,
  );

  final String name;
  final String face;
  final bool gone;
}

abstract final class BlackProfileStore {
  static String _key(int mid) => 'm$mid';

  static BlackProfile? of(int mid) {
    final value = GStorage.blackProfile.get(_key(mid));
    if (value is! List || value.length < 3) return null;
    final name = value[1];
    final face = value[2];
    return BlackProfile(
      name: name is String ? name : '',
      face: face is String ? face : '',
      gone: value[0] == 1,
    );
  }

  static void put(int mid, BlackProfile profile) => GStorage.blackProfile.put(
    _key(mid),
    [profile.gone ? 1 : 0, profile.name, profile.face],
  );

  static void remove(int mid) => GStorage.blackProfile.delete(_key(mid));

  static void clear() => GStorage.blackProfile.clear();

  /// 清理已不在本地黑名单中的残留键（解黑、清空后遗留）。
  static void prune(Set<int> mids) {
    final keys = GStorage.blackProfile.keys.toList();
    for (final key in keys) {
      final text = key is String ? key : '$key';
      if (!text.startsWith('m')) continue;
      final mid = int.tryParse(text.substring(1));
      if (mid == null || !mids.contains(mid)) {
        GStorage.blackProfile.delete(key);
      }
    }
  }
}

/// 本地黑名单的账号信息解析队列。
///
/// 只在「本地」tab 可见时由列表项触发入队；并发 2、单项间隔 350ms、
/// 单次会话上限 100 条；退避与负缓存策略见 docs/ai-reply-block-plan.md §11.4。
class BlackProfileResolver {
  BlackProfileResolver({this.onUpdate});

  static const int maxConcurrency = 2;
  static const int maxPerSession = 100;
  static const Duration _itemGap = Duration(milliseconds: 350);
  static const Duration _serialGap = Duration(milliseconds: 800);
  static const Duration _pauseDuration = Duration(seconds: 30);

  /// 进度变化回调，只在 await 之后触发，不会发生在 build 期间。
  final VoidCallback? onUpdate;

  final List<int> _queue = <int>[];
  final Set<int> _known = <int>{};

  int _active = 0;
  int _session = 0;
  bool _capped = false;
  bool _disposed = false;
  bool _paused = false;
  bool _serial = false;
  DateTime? _resumeAt;

  int get resolvedCount => _session;
  bool get capped => _capped;
  bool get busy => _active > 0;

  /// 入队一个 mid；已缓存/已入队/已解黑的一律跳过。
  ///
  /// 该方法可能在 `itemBuilder` 中被调用，因此**不得**同步触发 [onUpdate]。
  void add(int mid) {
    if (_disposed || _capped) return;
    if (_known.contains(mid)) return;
    if (BlackProfileStore.of(mid) != null) return;
    if (!GlobalData().blackMids.contains(mid)) return;
    _known.add(mid);
    _queue.add(mid);
    _pump();
  }

  /// 「继续解析」：重置会场上限后继续。
  ///
  /// 解除上限后由列表重建重新入队，因此不要求队列此刻非空。
  void resume() {
    if (_disposed) return;
    _capped = false;
    _session = 0;
    _pump();
    onUpdate?.call();
  }

  void dispose() {
    _disposed = true;
    _queue.clear();
    _known.clear();
  }

  void _pump() {
    if (_disposed || _capped) return;
    final limit = _serial ? 1 : maxConcurrency;
    while (_active < limit && _active < _queue.length) {
      _run();
    }
  }

  void _run() {
    _active++;
    _loop().whenComplete(() {
      _active--;
      if (_disposed) return;
      if (!_capped && _queue.isNotEmpty) {
        _pump();
      } else if (_active == 0) {
        onUpdate?.call();
      }
    });
  }

  Future<void> _loop() async {
    try {
      while (!_disposed && !_capped && _queue.isNotEmpty) {
        if (_paused) {
          final remain = _resumeAt?.difference(DateTime.now());
          if (remain != null && remain > Duration.zero) {
            await Future<void>.delayed(remain);
            continue;
          }
          _paused = false;
          onUpdate?.call();
        }
        final mid = _queue.removeAt(0);
        _known.remove(mid);
        if (BlackProfileStore.of(mid) != null) continue;
        if (!GlobalData().blackMids.contains(mid)) continue;

        await _fetch(mid);
        if (_disposed) return;
        _session++;
        if (_session >= maxPerSession) _capped = true;
        onUpdate?.call();

        if (!_capped && _queue.isNotEmpty) {
          await Future<void>.delayed(_serial ? _serialGap : _itemGap);
        }
      }
    } catch (_) {
      // 单个 worker 异常不应拖垮其余队列
    }
  }

  Future<void> _fetch(int mid) async {
    try {
      final res = await Request().get(
        Api.memberCardInfo,
        queryParameters: <String, dynamic>{'mid': mid, 'photo': false},
      );
      final status = res.statusCode ?? 200;
      if (status == 412 || status == 429) {
        _pauseAll();
        return;
      }
      final data = res.data;
      if (data is! Map) return;
      final code = data['code'];
      if (code == 0) {
        final payload = data['data'];
        if (payload is! Map) {
          _store(mid, BlackProfile.unavailable);
          return;
        }
        final card = MemberCardInfoData.fromJson(
          Map<String, dynamic>.from(payload),
        ).card;
        if (card == null) {
          _store(mid, BlackProfile.unavailable);
          return;
        }
        _store(
          mid,
          BlackProfile(name: card.name ?? '', face: card.face ?? ''),
        );
        return;
      }
      if (code == -404 || code == 404) {
        _store(mid, BlackProfile.unavailable);
        return;
      }
      _backoff(code);
    } catch (_) {
      // 瞬时失败不写缓存，下次进入页面重新入队
    }
  }

  /// 回包期间可能已被解黑或清空，命中时丢弃，避免脏数据写回。
  void _store(int mid, BlackProfile profile) {
    if (_disposed || !GlobalData().blackMids.contains(mid)) return;
    BlackProfileStore.put(mid, profile);
  }

  void _pauseAll() {
    _paused = true;
    _serial = true;
    _resumeAt = DateTime.now().add(_pauseDuration);
    onUpdate?.call();
  }

  void _backoff(Object? code) {
    if (code is int && (code == -352 || code == -412 || code == -799)) {
      _pauseAll();
    }
  }
}
