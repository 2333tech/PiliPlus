import 'package:PiliPlus/utils/ai_detect/ai_detector.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('fishName', () {
    test('名字自带肥鱼/鲸鱼的判为大肥鱼', () {
      expect(AiDetector.fishName('大肥鱼'), isTrue);
      expect(AiDetector.fishName('鲸鲸'), isTrue);
      expect(AiDetector.fishName('某某的鱼'), isTrue);
    });

    test('普通昵称不命中', () {
      expect(AiDetector.fishName('小明'), isFalse);
      expect(AiDetector.fishName(''), isFalse);
    });
  });

  group('scoreText', () {
    test('自称本鲸 + 打卡 + 主人', () {
      expect(
        AiDetector.scoreText('本鲸来打卡了，主人今天也在').score,
        greaterThanOrEqualTo(66),
      );
    });

    test('@ 主人 + 复述要点 + 安利话术', () {
      // uname 与 @ 对象「同款」时额外 +25（扩展的 ownerLink）
      final res = AiDetector.scoreText(
        '@主人 这次视频讲了 agent 的四种运行模式，值得一看',
        uname: '主人的大肥鱼',
      );
      expect(res.score, greaterThanOrEqualTo(60));
    });

    test('真人提问为负分', () {
      expect(AiDetector.scoreText('请问这个怎么弄？').score, lessThan(0));
    });

    test('清洗零宽字符后仍能命中', () {
      expect(
        AiDetector.scoreText('本\u200b鲸过来打卡').score,
        greaterThanOrEqualTo(50),
      );
    });
  });

  group('levelOf', () {
    test('阈值 60', () {
      expect(AiDetector.levelOf(59, 60), AiLevel.suspect);
      expect(AiDetector.levelOf(60, 60), AiLevel.fish);
      expect(AiDetector.levelOf(34, 60), AiLevel.human);
    });

    test('可疑下限不会低于 25', () {
      expect(AiDetector.levelOf(24, 45), AiLevel.human);
      expect(AiDetector.levelOf(25, 45), AiLevel.suspect);
    });
  });

  group('callouts', () {
    final items = <AiCalloutItem>[
      const AiCalloutItem(
        mid: 2,
        rpid: 20,
        root: 0,
        uname: '小明',
        text: '今天天气不错',
        isReply: false,
      ),
      const AiCalloutItem(
        mid: 1,
        rpid: 11,
        root: 20,
        uname: 'A',
        text: '回复 @小明：又是你',
        isReply: true,
      ),
      const AiCalloutItem(
        mid: 3,
        rpid: 12,
        root: 20,
        uname: 'C',
        text: '回复 @小明：别刷了',
        isReply: true,
      ),
      const AiCalloutItem(
        mid: 1,
        rpid: 13,
        root: 20,
        uname: 'A',
        text: '回复 @小明：回去干活',
        isReply: true,
      ),
    ];

    test('被不同的人点名才累计', () {
      final res = AiDetector.callouts(items);
      expect(res[2], 2);
    });

    test('自己不会被计为点名自己', () {
      final res = AiDetector.callouts([
        const AiCalloutItem(
          mid: 2,
          rpid: 21,
          root: 21,
          uname: '小明',
          text: '回复 @小明：又是我',
          isReply: true,
        ),
      ]);
      expect(res, isEmpty);
    });
  });

  group('scoreAccount', () {
    test('DeepSeek 名字 + Lv0 新号 + 鲸鱼蓝头像', () {
      final res = AiDetector.scoreAccount(
        uname: 'DeepSeek娘',
        level: 0,
        verify: -1,
        vip: 0,
        avatarBlue: 0.5,
      );
      expect(res.score, greaterThanOrEqualTo(62));
    });

    test('官方认证与大会员减分', () {
      final res = AiDetector.scoreAccount(
        uname: 'DeepSeek娘',
        level: 6,
        verify: 0,
        vip: 1,
      );
      // 40 + (-10) + (-25) + (-6)
      expect(res.score, -1);
    });
  });

  group('ownerLink', () {
    test('昵称核心与 @ 对象重合', () {
      expect(AiDetector.ownerLink('主人的大肥鱼', '主人'), isTrue);
      expect(AiDetector.ownerLink('小明', '主人'), isFalse);
    });
  });
}
