import 'package:PiliPlus/common/widgets/dialog/dialog.dart';
import 'package:PiliPlus/common/widgets/image/network_img_layer.dart';
import 'package:PiliPlus/common/widgets/sliver_wrap.dart';
import 'package:PiliPlus/common/widgets/view_sliver_safe_area.dart';
import 'package:PiliPlus/models/common/image_type.dart';
import 'package:PiliPlus/pages/search/widgets/search_text.dart';
import 'package:PiliPlus/utils/black_profile.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 「本地黑名单」tab。
///
/// 关闭「在线解析本地黑名单」时沿用芯片网格；开启后改为与在线黑名单一致的
/// 列表行，并按视口驱动的队列拉取账号信息（见 `BlackProfileResolver`）。
/// 列表按「最近添加在前」展示，与解析优先级一致。
class LocalBlackList extends StatefulWidget {
  const LocalBlackList({super.key, required this.mids, this.onChanged});

  /// 直接引用 `GlobalData().blackMids`，不复制。
  final Set<int> mids;

  /// 列表内容被本组件修改后的通知（供页面刷新 FAB 等外部状态）。
  final VoidCallback? onChanged;

  @override
  State<LocalBlackList> createState() => _LocalBlackListState();
}

class _LocalBlackListState extends State<LocalBlackList> {
  late final bool _resolve = Pref.aiReplyResolveLocalBlack;
  BlackProfileResolver? _resolver;

  /// 「最近添加在前」的稳定快照，按长度失效，避免每帧重建整表。
  List<int>? _ordered;
  int _orderedLength = -1;

  List<int> _orderOf(Set<int> mids) {
    if (_ordered == null || _orderedLength != mids.length) {
      _ordered = mids.toList().reversed.toList(growable: false);
      _orderedLength = mids.length;
    }
    return _ordered!;
  }

  @override
  void initState() {
    super.initState();
    if (_resolve) {
      BlackProfileStore.prune(widget.mids);
      _resolver = BlackProfileResolver(onUpdate: _onUpdate);
    }
  }

  void _onUpdate() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _resolver?.dispose();
    super.dispose();
  }

  Future<void> _remove(int mid) async {
    final confirm = await showConfirmDialog(
      context: context,
      title: Text('确定移除用户 $mid？'),
    );
    if (!confirm || !mounted) return;
    widget.mids.remove(mid);
    BlackProfileStore.remove(mid);
    setState(() {});
    widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final mids = widget.mids;
    return CustomScrollView(
      key: const PageStorageKey('localBlackList'),
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        ViewSliverSafeArea(
          bottom: 180,
          sliver: mids.isEmpty
              ? _empty(context)
              : (_resolve
                    ? _resolvedList(context, mids)
                    : _chips(context, mids)),
        ),
      ],
    );
  }

  Widget _empty(BuildContext context) {
    final color = Theme.of(context).colorScheme.outline;
    return SliverFillRemaining(
      hasScrollBody: false,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.block, size: 44, color: color),
            const SizedBox(height: 12),
            Text('本地黑名单为空', style: TextStyle(fontSize: 15, color: color)),
            const SizedBox(height: 6),
            Text(
              '可点击右下角 + 添加，或导入 JSON',
              style: TextStyle(fontSize: 12, color: color),
            ),
          ],
        ),
      ),
    );
  }

  Widget _chips(BuildContext context, Set<int> mids) {
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      sliver: SliverFixedWrap(
        spacing: 8,
        runSpacing: 8,
        mainAxisExtent: 30,
        delegate: SliverChildBuilderDelegate(
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: false,
          childCount: mids.length,
          (context, index) {
            final mid = mids.elementAt(index);
            return SearchText(
              text: mid.toString(),
              onTap: (mid) => Get.toNamed('/member?mid=$mid'),
              onLongPress: (_) => _remove(mid),
              height: 1,
              maxLines: 1,
              fontSize: 14,
              overflow: TextOverflow.ellipsis,
              padding: const EdgeInsets.fromLTRB(11, 8, 11, 0),
            );
          },
        ),
      ),
    );
  }

  Widget _resolvedList(BuildContext context, Set<int> mids) {
    final list = _orderOf(mids);
    final style = TextStyle(color: Theme.of(context).colorScheme.outline);
    return SliverList.builder(
      itemCount: list.length + 1,
      itemBuilder: (context, index) {
        if (index == list.length) {
          return _footer(style);
        }
        final mid = list[index];
        final profile = BlackProfileStore.of(mid);
        if (profile == null) {
          // 入队是纯内存操作，不会在 build 期间触发 setState
          _resolver?.add(mid);
        }
        final name = profile == null
            ? 'UID: $mid'
            : (profile.name.isEmpty
                  ? BlackProfile.unavailable.name
                  : profile.name);
        return ListTile(
          key: ValueKey<int>(mid),
          visualDensity: VisualDensity.standard,
          dense: true,
          onTap: () => Get.toNamed('/member?mid=$mid'),
          onLongPress: () => _remove(mid),
          leading: NetworkImgLayer(
            width: 45,
            height: 45,
            type: ImageType.avatar,
            src: profile?.face,
          ),
          title: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14),
          ),
          subtitle: Text(
            '本地添加',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          ),
          trailing: TextButton(
            onPressed: () => _remove(mid),
            child: const Text('移除'),
          ),
        );
      },
    );
  }

  Widget _footer(TextStyle style) {
    final resolver = _resolver;
    if (resolver == null) return const SizedBox.shrink();
    if (resolver.capped) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Center(
          child: TextButton(
            onPressed: resolver.resume,
            child: Text('本次已解析 ${BlackProfileResolver.maxPerSession} 个，点击继续'),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Center(
        child: Text(
          '已解析 ${resolver.resolvedCount} 个 · 滚动继续',
          style: TextStyle(fontSize: 12, color: style.color),
        ),
      ),
    );
  }
}
