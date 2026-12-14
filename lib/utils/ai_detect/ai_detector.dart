import 'dart:math' as math;

import 'package:PiliPlus/utils/ai_detect/ai_rules.dart';

/// 判定结论等级。
enum AiLevel { human, suspect, fish }

/// 一条命中记录。
class AiReason {
  const AiReason(
    this.w,
    this.why,
    this.tag, [
    this.hit,
  ]);

  /// 权重，负数表示人类特征。
  final int w;

  /// 命中原因文案。
  final String why;

  /// 归类：name / sign / text / human / level / verify / vip / avatar /
  /// repeat / up / callout / owner。
  final String tag;

  /// 命中的原文片段（最多 16 个字符）。
  final String? hit;
}

/// 单条评论文本的分。
class AiTextScore {
  const AiTextScore(this.score, this.reasons);

  final int score;
  final List<AiReason> reasons;
}

/// 账号特征分（名字 + 签名 + 等级 + 认证 + 会员 + 头像）。
class AiAccountScore {
  const AiAccountScore(this.score, this.reasons);

  final int score;
  final List<AiReason> reasons;
}

/// 判定输入中的一条评论文本。
class AiTextInput {
  const AiTextInput(this.text, {this.isReply = false});

  final String text;
  final bool isReply;
}

/// 被点名统计的输入项。
class AiCalloutItem {
  const AiCalloutItem({
    required this.mid,
    required this.rpid,
    required this.root,
    required this.uname,
    required this.text,
    required this.isReply,
  });

  final int mid;
  final int rpid;
  final int root;
  final String uname;
  final String text;
  final bool isReply;
}

/// 一个账号在某一页评论里的最终判定。
class AiVerdict {
  const AiVerdict({
    required this.mid,
    required this.score,
    required this.raw,
    required this.level,
    required this.reasons,
  });

  final int mid;

  /// 最终分，0..99。
  final int score;

  /// 不含前科等外部加权的原始分（本项目不做前科，与 [score] 相同）。
  final int raw;

  final AiLevel level;
  final List<AiReason> reasons;

  bool get isFish => level == AiLevel.fish;

  bool get isSuspect => level == AiLevel.suspect;
}

/// 纯函数判定引擎，不做任何 IO。
abstract final class AiDetector {
  /// 单条评论文本得分，范围 -20..75。
  static AiTextScore scoreText(
    String text, {
    String? uname,
    bool isReply = false,
  }) {
    final t = aiClean(text);
    final reasons = <AiReason>[];
    var s = _apply(t, aiTextRules, reasons, 'text');

    final mentions = aiMention.allMatches(t).map((m) => m[1]!).toList();
    if (uname != null &&
        uname.isNotEmpty &&
        mentions.any((m) => ownerLink(uname, m))) {
      s += 25;
      reasons.add(const AiReason(25, '@ 的是自己的主人（昵称同款）', 'owner'));
    }

    final lead = aiLeadMention.firstMatch(t);
    if (lead != null && !t.startsWith('回复') && !isReply) {
      final rest = lead[2]!.replaceAll(aiEmotePlaceholder, '').trim();
      if (rest.isEmpty) {
        s += 15;
        reasons.add(const AiReason(15, '只 @ 了一个人，话都没说', 'text'));
      } else if (rest.length >= 14) {
        s += 20;
        reasons.add(const AiReason(20, '开头 @ 一个人然后长篇安利', 'text'));
      }
    }

    final len = t.replaceAll(aiEmotePlaceholder, '').length;
    if (len > 150) {
      s += 8;
      reasons.add(AiReason(8, '一口气写了 $len 字小作文', 'text'));
    } else if (len > 70) {
      s += 4;
      reasons.add(const AiReason(4, '评论偏长且工整', 'text'));
    }

    if (s < 40) {
      s += _apply(t, aiHumanRules, reasons, 'human');
    }

    return AiTextScore(math.max(-20, math.min(75, s)), reasons);
  }

  /// 账号特征分，未做 0..99 截断（由 [judge] 处理）。
  static AiAccountScore scoreAccount({
    required String uname,
    String? sign,
    int level = 0,
    int verify = -1,
    int vip = 0,
    double? avatarBlue,
  }) {
    final reasons = <AiReason>[];
    final name = aiClean(uname);

    var nameScore = 0;
    for (final r in aiNameRules) {
      if (!r.re.hasMatch(name)) continue;
      nameScore += r.w;
      reasons.add(AiReason(r.w, r.why, 'name'));
    }
    if (nameScore == 0 && name.contains('鱼')) {
      nameScore = 8;
      reasons.add(const AiReason(8, '名字里有鱼', 'name'));
    }
    nameScore = math.min(55, nameScore);

    var s = nameScore;

    final signReasons = <AiReason>[];
    _apply(aiClean(sign), aiSignRules, signReasons, 'sign');
    var signScore = 0;
    for (final r in signReasons) {
      signScore += r.w;
    }
    signScore = math.min(40, signScore);
    if (signScore != 0) {
      reasons.addAll(signReasons);
    }
    s += signScore;

    if (level <= 2) {
      s += 14;
      reasons.add(AiReason(14, 'Lv$level 新号', 'level'));
    } else if (level == 3) {
      s += 6;
      reasons.add(const AiReason(6, 'Lv3 小号', 'level'));
    } else if (level >= 6) {
      s -= 10;
      reasons.add(const AiReason(-10, 'Lv6 老冲浪人', 'level'));
    }

    if (verify == 0 || verify == 1) {
      s -= 25;
      reasons.add(const AiReason(-25, '有官方认证', 'verify'));
    }

    // 大肥鱼都挂在小号上，很少有人给小号充大会员
    if (vip > 0) {
      s -= 6;
      reasons.add(const AiReason(-6, '开着大会员（鱼不会自己充钱）', 'vip'));
    }

    if (avatarBlue != null) {
      if (avatarBlue >= 0.4) {
        s += 22;
        reasons.add(
          AiReason(22, '头像 ${(avatarBlue * 100).round()}% 是鲸鱼蓝', 'avatar'),
        );
      } else if (avatarBlue >= 0.25) {
        s += 12;
        reasons.add(const AiReason(12, '头像蓝得可疑', 'avatar'));
      }
    }

    return AiAccountScore(s, reasons);
  }

  /// 只看名字像不像大肥鱼（给被 @ 的对象用，拿不到它的资料）。
  /// 「鱼京」是拆开写的「鲸」。
  static bool fishName(String name) {
    final n = aiClean(name).replaceAll('鱼京', '鲸');
    if (aiFishNameTail.hasMatch(n)) return true;
    var s = 0;
    for (final r in aiNameRules) {
      if (r.re.hasMatch(n)) s += r.w;
    }
    return s >= 40;
  }

  /// 昵称是否和 @ 到的对象「同款」，用来判断 @ 的是不是自己的主人。
  static bool ownerLink(String? uname, String? mention) {
    if (uname == null || uname.isEmpty) return false;
    if (mention == null || mention.isEmpty) return false;
    if (uname == mention) return true;
    final core = uname.replaceAll(aiNameFiller, '');
    if (core.isEmpty) return false;
    if (core.length >= 2) {
      for (var i = 0; i + 2 <= core.length; i++) {
        if (mention.contains(core.substring(i, i + 2))) return true;
      }
      return false;
    }
    return aiCjk.hasMatch(core) && mention.contains(core);
  }

  /// 统计每个账号被多少个不同的人点名「是大肥鱼」。
  static Map<int, int> callouts(Iterable<AiCalloutItem> list) {
    final byRpid = <int, AiCalloutItem>{};
    final byName = <String, int>{};
    for (final it in list) {
      byRpid[it.rpid] = it;
      if (it.uname.isNotEmpty) byName[it.uname] = it.mid;
    }

    final who = <int, Set<int>>{};
    for (final it in list) {
      if (!it.isReply) continue;
      final text = aiClean(it.text);
      final m = aiReplyPrefix.firstMatch(text);
      final int? target = m != null ? byName[m[1]] : byRpid[it.root]?.mid;
      if (target == null || target == it.mid) continue;
      if (!aiCallout.hasMatch(m != null ? m[2]! : text)) continue;
      who.putIfAbsent(target, () => <int>{}).add(it.mid);
    }

    return who.map((key, value) => MapEntry(key, value.length));
  }

  /// 分数 -> 等级。`suspect` 下限为 `max(25, threshold - 25)`。
  static AiLevel levelOf(int score, int threshold) {
    final t = threshold <= 0 ? 60 : threshold;
    if (score >= t) return AiLevel.fish;
    if (score >= math.max(25, t - 25)) return AiLevel.suspect;
    return AiLevel.human;
  }

  /// 综合判定一个账号（结合其在本页的所有评论）。
  static AiVerdict judge({
    required int mid,
    required String uname,
    required List<AiTextInput> texts,
    required int threshold,
    String? sign,
    int level = 0,
    int verify = -1,
    int vip = 0,
    double? avatarBlue,
    int? upMid,
    int topCount = 0,
    int calledOut = 0,
  }) {
    final acc = scoreAccount(
      uname: uname,
      sign: sign,
      level: level,
      verify: verify,
      vip: vip,
      avatarBlue: avatarBlue,
    );

    var bestScore = 0;
    var bestReasons = const <AiReason>[];
    var textSum = 0;
    for (final t in texts) {
      final r = scoreText(t.text, uname: uname, isReply: t.isReply);
      textSum += math.max(0, r.score);
      if (r.score > bestScore || bestReasons.isEmpty) {
        bestScore = r.score;
        bestReasons = r.reasons;
      }
    }

    var s = acc.score + bestScore;
    final reasons = <AiReason>[...acc.reasons, ...bestReasons];

    if (topCount >= 3) {
      final w = math.min(15, 5 * (topCount - 1));
      s += w;
      reasons.add(AiReason(w, '在本页刷了 $topCount 条', 'repeat'));
    }
    if (texts.length >= 2 && textSum - math.max(0, bestScore) >= 20) {
      s += 8;
      reasons.add(const AiReason(8, '每条都是一个味儿', 'repeat'));
    }
    if (upMid != null && upMid == mid) {
      s -= 40;
      reasons.add(const AiReason(-40, 'UP 主本人，给点面子', 'up'));
    }
    if (calledOut > 0) {
      final w = math.min(20, 12 + (calledOut - 1) * 4);
      s += w;
      reasons.add(
        AiReason(
          w,
          calledOut > 1 ? '被 $calledOut 个人点名是大肥鱼' : '楼中楼有人点名它是大肥鱼',
          'callout',
        ),
      );
    }

    final score = math.max(0, math.min(99, s));
    reasons.removeWhere((r) => r.w == 0);
    reasons.sort((a, b) => b.w - a.w);
    return AiVerdict(
      mid: mid,
      score: score,
      raw: score,
      level: levelOf(score, threshold),
      reasons: reasons,
    );
  }

  static int _apply(
    String text,
    List<AiRule> rules,
    List<AiReason> reasons,
    String tag,
  ) {
    var s = 0;
    for (final r in rules) {
      final m = r.re.firstMatch(text);
      if (m == null) continue;
      var w = r.w;
      final cap = r.cap;
      if (cap != null) {
        final count = r.re.allMatches(text).length;
        w = math.min(cap, r.w * math.max(1, count));
      }
      s += w;
      final hit = m[0]!;
      reasons.add(
        AiReason(w, r.why, tag, hit.length > 16 ? hit.substring(0, 16) : hit),
      );
    }
    return s;
  }
}
