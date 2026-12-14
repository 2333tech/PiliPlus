import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart'
    show ReplyInfo;
import 'package:PiliPlus/utils/ai_detect/ai_avatar.dart';
import 'package:PiliPlus/utils/ai_detect/ai_detector.dart';
import 'package:PiliPlus/utils/ai_detect/ai_rules.dart';
import 'package:PiliPlus/utils/ai_detect/ai_verdict_cache.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/storage_pref.dart';

/// 一次评论分页的判定结果。
///
/// 在评论拉取阶段（`ReplyGrpc`）构造：把本页所有评论按 mid 聚合后打分、
/// 命中阈值的账号写入本地黑名单（仅当自动屏蔽开启），并把结论写入
/// [AiVerdictCache] 供渲染阶段读取。
///
/// 判定只看本页数据，不记忆「前科」：被拉黑的账号不会再出现在任何
/// 会被渲染的评论列表里（四条评论请求全部经过 `needRemoveGrpc`）。
class AiPageFilter {
  AiPageFilter._({
    required Set<int> fishMids,
    required Set<int> blockMids,
    required Map<String, int> midByName,
    required this.hideAtFish,
    required this.threshold,
  }) : _fishMids = fishMids,
       _blockMids = blockMids,
       _midByName = midByName;

  final Set<int> _fishMids;

  /// 判定结束时的本地黑名单快照（含本页自动拉黑的 mid）。
  final Set<int> _blockMids;

  final Map<String, int> _midByName;

  /// 是否隐藏「@ 了大肥鱼」的评论（不拉黑评论者）。
  final bool hideAtFish;

  /// 判定用的严格度，仅供调用方读取。
  final int threshold;

  /// 聚合本页评论并判定。
  ///
  /// [roots] 为顶层评论（含 `replies` 嵌套）；[autoBlock] 为 true 时把命中
  /// `fish` 的 mid 写入本地黑名单；[hideAtFish] 为 true 时额外做头像取色。
  static Future<AiPageFilter> build(
    Iterable<ReplyInfo> roots, {
    required bool autoBlock,
    required int threshold,
    required bool hideAtFish,
    int? upMid,
  }) async {
    final flat = <ReplyInfo>[];
    final seen = <int>{};
    for (final root in roots) {
      _collect(root, flat, seen, 0);
    }

    final comments = <_AiComment>[];
    for (final reply in flat) {
      final mid = reply.mid.toInt();
      if (mid == 0) continue;
      comments.add(
        _AiComment(
          mid: mid,
          rpid: reply.id.toInt(),
          root: reply.root.toInt(),
          uname: reply.member.name,
          text: reply.content.message,
          isReply: reply.root.toInt() != 0,
          face: reply.member.face,
          level: reply.member.level.toInt(),
          verify: reply.member.officialVerifyType.toInt(),
          vip: reply.member.vipType.toInt(),
        ),
      );
    }

    final midByName = <String, int>{};
    for (final comment in comments) {
      if (comment.uname.isNotEmpty) midByName[comment.uname] = comment.mid;
    }

    final calledOut = AiDetector.callouts([
      for (final comment in comments)
        AiCalloutItem(
          mid: comment.mid,
          rpid: comment.rpid,
          root: comment.root,
          uname: comment.uname,
          text: comment.text,
          isReply: comment.isReply,
        ),
    ]);

    final groups = <int, _AiGroup>{};
    for (final comment in comments) {
      final group = groups.putIfAbsent(
        comment.mid,
        () => _AiGroup(comment),
      );
      group.texts.add(AiTextInput(comment.text, isReply: comment.isReply));
      if (!comment.isReply) group.topCount++;
    }

    // 头像取色有网络开销，但必须无条件执行：分数一旦随「自动屏蔽」开关
    // 变化，角标是否出现就会随开关抖动。总开关已在外层拦截。
    var blues = const <int, double?>{};
    if (groups.isNotEmpty) {
      blues = await AiAvatar.batch({
        for (final group in groups.values) group.mid: group.face,
      });
    }

    final fishMids = <int>{};
    final toBlock = <int>[];
    final blackMids = GlobalData().blackMids;
    for (final group in groups.values) {
      final verdict = AiDetector.judge(
        mid: group.mid,
        uname: group.uname,
        texts: group.texts,
        threshold: threshold,
        level: group.level,
        verify: group.verify,
        vip: group.vip,
        avatarBlue: blues[group.mid],
        upMid: upMid,
        topCount: group.topCount,
        calledOut: calledOut[group.mid] ?? 0,
      );
      AiVerdictCache.put(verdict);
      if (verdict.level == AiLevel.fish) {
        fishMids.add(verdict.mid);
        if (autoBlock && !blackMids.contains(verdict.mid)) {
          toBlock.add(verdict.mid);
        }
      }
    }

    if (toBlock.isNotEmpty) {
      Pref.setBlackMids(toBlock);
    }

    return AiPageFilter._(
      fishMids: fishMids,
      blockMids: <int>{...GlobalData().blackMids},
      midByName: midByName,
      hideAtFish: hideAtFish,
      threshold: threshold,
    );
  }

  /// 该评论是否因为「@ 了大肥鱼」而整条隐藏。
  ///
  /// 仅当 `hideAtFish` 开启、且评论作者本身不是大肥鱼时生效（作者是鱼的
  /// 评论交由其自身等级处理）。
  bool shouldHideByAt(ReplyInfo reply) {
    if (!hideAtFish) return false;

    final authorMid = reply.mid.toInt();
    if (_fishMids.contains(authorMid)) return false;
    if (AiVerdictCache.of(authorMid)?.level == AiLevel.fish) return false;

    final ats = reply.content.atNameToMid;
    if (ats.isNotEmpty) {
      for (final entry in ats.entries) {
        if (_isFishTarget(entry.value.toInt(), entry.key)) return true;
      }
      return false;
    }

    // 没有 atNameToMid 时回退扫描正文里的 @昵称
    for (final match in aiMention.allMatches(reply.content.message)) {
      final name = match[1]!;
      final mid = _midByName[name];
      if (mid != null && _isFishTarget(mid, name)) return true;
      if (AiDetector.fishName(name)) return true;
    }
    return false;
  }

  bool _isFishTarget(int mid, String name) {
    if (_blockMids.contains(mid) || _fishMids.contains(mid)) return true;
    if (AiDetector.fishName(name)) return true;
    return AiVerdictCache.of(mid)?.level == AiLevel.fish;
  }

  static void _collect(
    ReplyInfo reply,
    List<ReplyInfo> out,
    Set<int> seen,
    int depth,
  ) {
    if (depth > 3) return;
    if (!seen.add(reply.id.toInt())) return;
    out.add(reply);
    for (final child in reply.replies) {
      _collect(child, out, seen, depth + 1);
    }
  }
}

class _AiComment {
  const _AiComment({
    required this.mid,
    required this.rpid,
    required this.root,
    required this.uname,
    required this.text,
    required this.isReply,
    required this.face,
    required this.level,
    required this.verify,
    required this.vip,
  });

  final int mid;
  final int rpid;
  final int root;
  final String uname;
  final String text;
  final bool isReply;
  final String face;
  final int level;
  final int verify;
  final int vip;
}

class _AiGroup {
  _AiGroup(_AiComment comment)
    : mid = comment.mid,
      uname = comment.uname,
      face = comment.face,
      level = comment.level,
      verify = comment.verify,
      vip = comment.vip;

  final int mid;
  final String uname;
  final String face;
  final int level;
  final int verify;
  final int vip;
  final List<AiTextInput> texts = <AiTextInput>[];
  int topCount = 0;
}
