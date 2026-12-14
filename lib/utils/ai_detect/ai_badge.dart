import 'package:material_ui/material_ui.dart';

/// 「疑似 AI 账号」角标：机器人 + 警告三角。
///
/// 只做静态文本标记，不带点击、提示或解除入口；是否屏蔽由用户长按评论
/// 后自行决定。
class AiBadge extends StatelessWidget {
  const AiBadge({super.key, this.fontSize = 11});

  final double fontSize;

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: Text(
        '🤖⚠️',
        style: TextStyle(fontSize: fontSize, height: 1),
      ),
    );
  }
}
