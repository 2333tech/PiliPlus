import 'dart:math' show max;

import 'package:PiliPlus/common/widgets/scaffold/simple_scaffold.dart';
import 'package:PiliPlus/common/widgets/view_safe_area.dart';
import 'package:PiliPlus/grpc/reply.dart';
import 'package:PiliPlus/pages/setting/widgets/switch_item.dart';
import 'package:PiliPlus/utils/ai_detect/ai_verdict_cache.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// AI 评论屏蔽设置。
///
/// 判定全部在本地完成：评论拉取时按页聚合打分，达到严格度的账号写入本地
/// 黑名单；未达严格度但可疑的账号，其评论在等级右侧显示 `🤖⚠️` 角标，
/// 由用户长按评论自行屏蔽。
class AiReplyBlockPage extends StatefulWidget {
  const AiReplyBlockPage({super.key});

  @override
  State<AiReplyBlockPage> createState() => _AiReplyBlockPageState();
}

class _AiReplyBlockPageState extends State<AiReplyBlockPage> {
  late bool _detectEnabled = Pref.aiReplyDetectEnabled;
  late double _threshold = Pref.aiReplyThreshold.toDouble();
  late bool _blockEnabled = Pref.aiReplyBlockEnabled;
  late bool _hideAtFish = Pref.aiReplyHideAtFish;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final threshold = _threshold.round();
    return SimpleScaffold(
      appBar: AppBar(title: const Text('AI 评论屏蔽')),
      body: ViewSafeArea(
        child: ListView(
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewPaddingOf(context).bottom + 40,
          ),
          children: [
            SetSwitchItem(
              title: '识别AI评论',
              subtitle: _detectEnabled
                  ? '总开关。关闭后不判定、不加角标、不隐藏 @ 鱼、不写黑名单'
                  : '关闭状态下本页其余选项均不生效',
              setKey: SettingBoxKey.aiReplyDetectEnabled,
              defaultVal: _detectEnabled,
              onChanged: (value) {
                ReplyGrpc.aiDetectEnabled = value;
                if (!value) AiVerdictCache.clear();
                setState(() => _detectEnabled = value);
              },
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text(
                '全部在本地判定，不上传任何内容。命中严格度的账号会写入本地黑名单，'
                '可在「本地黑名单管理」中移除。',
                style: TextStyle(
                  fontSize: 13,
                  height: 1.6,
                  color: theme.colorScheme.outline,
                ),
              ),
            ),
            SetSwitchItem(
              title: '自动屏蔽 AI 评论',
              subtitle: '达到严格度的账号直接拉黑，其评论不再显示',
              setKey: SettingBoxKey.aiReplyBlockEnabled,
              defaultVal: _blockEnabled,
              onChanged: (value) {
                ReplyGrpc.aiBlockEnabled = value;
                setState(() => _blockEnabled = value);
              },
            ),
            ListTile(
              title: const Text('鉴定严格度'),
              subtitle: Text(
                '≥ $threshold 判为大肥鱼，≥ ${max(25, threshold - 25)} 起算可疑',
              ),
              trailing: Text(
                '$threshold%',
                style: theme.textTheme.titleMedium,
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Slider(
                min: 45,
                max: 80,
                divisions: 7,
                value: _threshold,
                label: '$threshold%',
                onChanged: (value) => setState(() => _threshold = value),
                onChangeEnd: (value) {
                  final threshold = value.round();
                  GStorage.setting.put(
                    SettingBoxKey.aiReplyThreshold,
                    threshold,
                  );
                  ReplyGrpc.aiThreshold = threshold;
                },
              ),
            ),
            SetSwitchItem(
              title: '屏蔽 @ 大肥鱼的评论',
              subtitle: '只隐藏「@ 了可疑或已屏蔽账号」的这一条评论，不拉黑评论者',
              setKey: SettingBoxKey.aiReplyHideAtFish,
              defaultVal: _hideAtFish,
              onChanged: (value) {
                ReplyGrpc.aiHideAtFish = value;
                setState(() => _hideAtFish = value);
              },
            ),
            ListTile(
              title: const Text('本地黑名单管理'),
              subtitle: const Text('查看与移除被屏蔽的账号'),
              leading: const Icon(Icons.block),
              onTap: () => Get.toNamed('/blackListPage'),
            ),
          ],
        ),
      ),
    );
  }
}
