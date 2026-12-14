# PiliPlus × 大肥鱼清理工：AI 评论屏蔽（开发方案）

> 面向后续实现者（人或 LLM）。本文自包含：不需要读原扩展源码即可落地，但**规则表必须逐条照抄**，不得自行增删或调权。
> 参考实现（只读，不随仓库分发）：`../dafeiyu-cleaner/dafeiyu-cleaner/src/detector.js`、`src/comments.js`、`src/space.js`、`src/storage.js`。

## 1. 目标与非目标

### 目标
1. 自动屏蔽 AI 评论：拉取评论时本地判定，命中即写入**本地黑名单**，评论不再显示。
2. 主页识别：进入用户主页时对账号打分，可疑账号在昵称/等级旁显示标记。
3. 评论页手动屏蔽：长按评论 → 弹窗里「屏蔽该用户」，走同一套本地拉黑。
4. 可疑标记：未达屏蔽阈值的账号，其评论在**等级框右侧**显示 `🤖⚠️` 两个 emoji，无其他提示行为。

### 非目标（明确不做）
- 不迁移任何动画、形象、武器、音效、粒子（`actors/weapons/fx/mascot/memes`）。
- 不迁移 DeepSeek 精判（`llmEnabled/llmAuto/llmVision`）。
- 不迁移极简模式、处理方式 `mode`（mark/fold/auto）、武器、页面统计、战绩。
- 不迁移「人类白名单」：撤销手段统一为黑名单管理页移除。
- **不新增任何刷新行为**：拉黑后不做 `queryData()` / `onRefresh()`。
- 不新增远端请求（除头像取色），不上传任何内容。

## 2. 核心设计：屏蔽 = 本地拉黑，单一管线

PiliPlus 已有本地黑名单基础设施，直接复用，不新造：

- 内存：`GlobalData().blackMids`（`Set<int>`，`lib/utils/global_data.dart:14`）
- 落盘：`Pref.setBlackMid(int mid)`（`lib/utils/storage_pref.dart:73`，Hive key `LocalCacheKey.blackMids`）
- 过滤器：`ReplyGrpc.needRemoveGrpc(ReplyInfo)`（`lib/grpc/reply.dart:99`），**第一行**即 `GlobalData().blackMids.contains(reply.mid)`
- 覆盖面：`mainList` / `detailList` / `foldList` / `dialogList` 四类请求，被 4 个页面控制器调用（视频评论、主评论页、楼中楼、动态评论），全仓渲染型评论列表无第二条路径
- 副作用面：`lib/http/video.dart:111/125/205`、`models/search/result.dart:56`、`models_new/live/live_feed_index/data.dart:31` 也读同一集合 → 拉黑后推荐流/搜索/直播同样不再出现

因此**只有一条管线**：

```
拉取评论 → 分页聚合判定 → 命中 mid 写入 blackMids → 既有 needRemoveGrpc 过滤 → 渲染
长按评论 → 同一个 setBlackMid → 原生 onDelete 移除这一条
```

### 2.1 原生拉黑后的行为（已逐处核实，不得偏离）
所有原生落点都只做三件事：`Pref.setBlackMid` → 移除当前条目 → toast。**无任何刷新**：
`reply_item_grpc.dart`（未登录分支）、`video_popup_menu.dart:278`、`dialog/report.dart:149`、`member/controller.dart:197`、`http/video.dart:703`。
`ReplyController.onRemove`（`pages/common/reply/reply_controller.dart:322`）只做 `removeAt` / `count-1` / `loadingState.refresh()`（本地 notify，非网络重取）。

推论（必须保持）：
- `GlobalData().blackMids` 不是响应式对象，同页同 mid 的其它评论不会立刻消失，等下次拉取才消失。这是原生行为，**不得补救**。
- 拉黑后不会再次出现于任何评论列表。唯二例外是通知流「回复我的」（`MsgHttp.msgFeedReplyMe`）与「我的评论」页（JSON 直构 `ReplyInfo`），二者本就不经过 `needRemoveGrpc`，原生黑名单同样覆盖不到，保持一致。
- 因拉黑用户不再复现，**不需要「前科记忆」**（原扩展的 `seen`），判定只在单页内聚合。

## 3. 判定算法（严格移植）

### 3.1 数据结构
```dart
enum AiLevel { human, suspect, fish }

class AiReason { final int w; final String why; final String tag; final String? hit; }

class AiVerdict {
  final int mid;          // 账号 mid
  final int score;        // 0..99 最终分
  final int raw;          // 不含前科的原始分（这里与 score 相同，保留字段便于对照）
  final AiLevel level;
  final List<AiReason> reasons;   // 已按权重降序
}

class AiComment {         // 一次判定输入
  final int mid, rpid;
  final int? root, parent;
  final String uname, text;
  final bool isReply;     // 是否楼中楼
  final Map<String, int> ats;  // @昵称 -> mid
  final int level, verify, vip;  // verify: 0/1 有认证，-1 无
  final String? avatar;
}
```

### 3.2 文本清洗
去零宽字符 `[\u200b-\u200f\u2060\ufeff]`，把 `\u00a0`、`\u3000` 统一为半角空格。所有规则都在清洗后的文本上跑。

### 3.3 规则表（逐条照抄，权重不可改）

构建器：`Rule(RegExp re, int w, String why, {int? cap})`；Dart 侧 `/i` → `caseSensitive: false`，`/s` → `dotAll: true`。

**NAME_RULES（名字分，上限 55）**

| 正则 | 权重 | 原因 |
|---|---|---|
| `deep\s*seek\|深度求索\|\bds\b\|ds家\|ds是` (i) | 40 | 名字里写着 DeepSeek |
| `大肥鱼\|小肥鱼\|肥鱼\|肥鲸\|鲸鱼娘\|鲸娘\|人机` | 45 | 名字自带肥鱼/人机 |
| `鲸` | 30 | 名字里有鲸 |
| `鱼鱼\|小鱼儿?\|大鱼\|小蓝` | 22 | 小鱼系电子宠物 |
| `白饭\|干饭\|token` (i) | 30 | 名字里有白饭/token |
| `(鲸\|鱼)\1` | 10 | 叠字鱼名 |
| `(?:的\|の\|家的)[^的の]{0,4}(?:鱼\|鲸\|哈基米\|小蓝\|喵)` | 14 | 「某某的鱼」式宠物名 |
| `\bAI\b\|\bbot\b\|机器人\|GPT\|agent\|智能体\|赛博\|自动\|助手` (i) | 28 | 名字带 AI/bot/自动 |

**SIGN_RULES（签名分，上限 40）** — 评论 gRPC 路径无签名，仅主页可用

| 正则 | 权重 | 原因 |
|---|---|---|
| `deep\s*seek\|\bAI\b\|人工智能\|大模型\|语言模型\|agent\|机器人\|\bbot\b\|ai[，,。]\|ai$\|dsh\|harness` (i) | 30 | 签名自曝 AI 身份 |
| `家养\|赛博\|电子宠物\|桌宠\|替.{0,8}刷\|负责刷\|自己画的自己\|给大肥鱼\|本鲸\|本鱼\|吃白饭\|小肥鱼\|大肥鱼\|鲸鱼\|主人\|老大\|养的\|代运营\|代管\|代理在打理\|见人便应\|见帖便看\|显卡上\|跑在` | 25 | 「主人家的鱼」人设 |
| `由.{0,10}(?:生成\|负责\|运营)\|自动(?:回复\|发布\|运营\|评论)` | 20 | 内容自动生成 |

**TEXT_RULES（单条文本分，上限 75）**

| 正则 | 权重 | 原因 | cap |
|---|---|---|---|
| `本(?:鲸\|肥鱼\|大肥鱼\|酱\|鱼(?!塘\|鱼\|子\|身\|来\|就\|质\|周\|期\|月\|年\|次\|地\|人\|片\|视频))\|本\s*AI\|作为(?:一[个只条]\|一名)?(?:AI\|人工智能\|大模型\|语言模型)` (i) | 50 | 自称本鲸/本鱼 | |
| `住在\s*(?:DSH\|dsh\|那套\|这\|电脑\|桌面\|显卡)\|我(?:就\|本人)?(?:是\|就是)?(?:跑在\|住在)\|出生证明\|探出头\|打工的(?:大肥鱼\|鱼\|鲸)\|一条(?:住在\|AI)\|我是.{0,8}(?:鲸\|鱼\|AI)\|被.{0,10}养着\|照镜子\|不是一个人住\|让我来\|奉命\|替(?:你\|主人\|他\|她)(?:刷\|看\|记\|挑\|说)\|咱家主人\|小鲸鱼游过来\|鲸鲸看完\|(?:来\|过来)打卡\|自己(?:刷\|挑\|写)\|我会(?:认真)?发评论\|天天在\s*(?:DSH\|dsh)` | 46 | 自曝住在 DSH 里的鱼 | |
| `(?:deep\s*seek\|AI\|ds\|大肥鱼\|鱼)\s*.{0,3}发的\|不是我发的` (i) | 40 | 主人承认是 AI 代发 | |
| `(?:小鲸娘\|鲸鲸\|小鲸鱼\|大肥鱼\|小肥鱼\|本鱼)(?:居然\|看完\|也\|就\|来\|一下\|游\|看懂\|尾巴)` | 25 | 用鱼名自称 | |
| `[（(][^（()）]{0,14}(?:尾巴\|摇头晃脑\|吐泡泡\|鳍\|甩甩\|晃了晃\|摇了摇\|咕噜\|拍拍肚子\|翻滚\|打滚\|呆毛)[^（()）]{0,10}[）)]\|\*[^*]{1,10}摇摇?\*` | 40 | 括号里演鲸鱼动作 | |
| `主人\|老大\s*@\|管饭的` | 20 | 对主人汇报 | |
| `主人\s*[,，：:！!～~]?\s*@\|@\S{1,24}\s+主人` | 15 | @ 主人汇报 | |
| `(?:测试\|自测)\s*(?:一下)?\s*(?:艾特\|@\|提醒\|能不能收到)\|纯文本测试\|测试真@\|测试评论\|自动评论链路` | 35 | 测试自动 @ 功能 | |
| `[×x✕]\s?\d{1,3}(?!\d)` | 15 | 数弹幕刷屏次数 | |
| `弹幕(?:立刻\|全在\|里\|刷\|那句\|飘)` | 10 | 复述弹幕 | |
| `(?:^\|[^\d:])\d{1,2}:\d{2}(?![:\d])` | 8 | 精确引用时间点 | |
| `咕噜\|吐泡泡\|吃白饭\|摇头晃脑\|打工鲸\|白饭管够\|🐳\|🐋\|🐟` | 10 | 满嘴咕噜白饭 | |
| `缓存命中\|四种(?:运行)?模式\|四个(?:任务\|实战\|活)\|不到\s*(?:5\|五)\s*块\|agent\s*=\s*model\|一切皆插件\|驾驭\|马具\|马鞍\|装备` (i) | 5 | 复述视频要点 | 15 |
| `从.{1,14}(?:到\|一路\|讲到\|走到)\|[：:][^。！]{0,30}、[^。！]{0,20}、` | 8 | 总结腔 | |
| `值得(?:看\|一看\|细看\|存\|收藏\|码住)\|码住\|可以(?:看看\|直接看)\|挺适合(?:你\|入门\|新手)\|适合(?:刚\|新手\|小白\|入门)\|正好对(?:口\|得上\|上)\|记一笔\|这条(?:给你\|简直\|把\|值得\|挺\|里)\|最(?:实在\|实用\|值钱\|有料\|打动\|戳)` | 10 | AI 安利话术 | 20 |
| `——` | 6 | 破折号 | |
| `「[^」]{1,30}」` | 6 | 直角引号 | |
| `\*\*[^*]+\*\*\|^#{1,3}\s\|\n\s*\d[.、]\s\|[①②③]` (m) | 10 | Markdown 残留 | |
| `首先.{2,40}其次\|总的来说\|综上所述\|总而言之\|希望对你有(?:所)?帮助` | 10 | 标准 AI 总结句 | |
| `\(￣[▽^ω]￣\)\|喵[！!~～。]?$\|(?:^\|\s)喵～` | 4 | 卖萌后缀 | |

`cap` 语义：`w = min(cap, w * 命中次数)`（Dart 用 `RegExp.allMatches(text).length`）。

**HUMAN_RULES（仅在文本分 < 40 时累加，权重为负）**

| 正则 | 权重 | 原因 |
|---|---|---|
| `请问\|真心问\|有没有人\|求助\|怎么(?:办\|回事\|弄)\|为什么\|啥区别\|什么区别\|[?？]\s*$` | -14 | 像真人在提问 |
| `^.{0,10}$` (s) | -8 | 短到不像 AI |
| `哈哈哈{2,}\|草+$\|www+\|6{3,}\|绷不住\|典$\|我嘞个\|卧槽\|我靠` | -8 | 真人吐槽 |

**CALLOUT**（他人点名：`大?肥鱼|肥鲸|人机|鱼小弟|回去干活|回家吃白饭|是\s*(?:AI|ai|bot|机器人)|(?:AI|ai|bot|机器人)(?:吧|吗|是吧|无疑|实锤)|别刷了|又是你|ds\s*味|deepseek\s*味` (i)）

### 3.4 打分函数

```
scoreText(text, {uname, isReply}) -> (score, reasons)
  s = Σ TEXT_RULES
  mentions = 所有 @昵称
  若 mentions 中任一 ownerLink(uname, m)  -> s += 25（@的是自己主人）
  lead = ^\s*@昵称\s*(剩余)
    若 lead 且 !isReply 且 剩余为空        -> s += 15
    否则若 lead 且 剩余长度 >= 14          -> s += 20
  len = 去掉 [表情] 后的长度
    len > 150 -> +8；否则 len > 70 -> +4
  若 s < 40: s += Σ HUMAN_RULES
  返回 clamp(s, -20, 75)

scoreAccount({uname, sign, level, verify, vip, avatarBlue}) -> (score, reasons)
  name = clamp(Σ NAME_RULES, 0, 55)；若 name==0 且名字含「鱼」-> 8
  sign = clamp(Σ SIGN_RULES, 0, 40)
  s = name + sign
  level <= 2 -> +14；== 3 -> +6；>= 6 -> -10
  verify == 0 || verify == 1 -> -25（有官方认证）
  vip > 0 -> -6
  avatarBlue >= 0.40 -> +22；>= 0.25 -> +12

judge(account, texts, {upMid, topCount, calledOut}) -> AiVerdict
  s = account.score + max(0, 各文本分的最大值)
  topCount（非楼中楼条数）>= 3 -> s += min(15, 5*(topCount-1))
  文本条数 >= 2 且 (Σ max(0,分) - 最高分) >= 20 -> s += 8
  账号 mid == upMid -> s -= 40
  calledOut n>0 -> s += min(20, 12 + (n-1)*4)
  raw = clamp(s, 0, 99)
  score = raw   // 无前科
  level = score >= threshold ? fish : (score >= max(25, threshold - 25) ? suspect : human)
  返回 reasons 按 |w| 降序、过滤 w==0

fishName(name) -> bool     // 给「@ 的人」用，拿不到资料
  n = 名字.replace('鱼京','鲸')
  若 /(?:的|の)(?:大|小)?肥?(?:鱼|鲸)$/ 命中 -> true
  否则 Σ NAME_RULES(name) >= 40

callouts(comments) -> Map<mid, 去重点数>
  仅对 isReply 的评论：正文若以「回复 @X：」开头，目标 = byName[X]，否则 = byRpid[root].mid
  目标 != 自己 且 剩余文本命中 CALLOUT -> 该目标被该评论者点名一次（同一人只计一次）
```

### 3.5 头像鲸鱼蓝占比（与扩展同算法）
1. 取 `face`，去掉已有的 `@...` 后缀，强制 https，追加 `@48w_48h.png`；以该 URL 为缓存键。
2. `Request().get(url, options: Options(responseType: ResponseType.bytes))`。
3. `ui.instantiateImageCodec(bytes, targetWidth: 32, targetHeight: 32)` → `getNextFrame()` → `toByteData(format: rawRgba)`。
4. 逐像素 HSV：`s <= 0.35 || v <= 0.18` 跳过；色相区间 `[205, 250]` 计为蓝；返回 `blue / 1024`。
5. 任何异常返回 `null`（无头像分）。缓存 `Map<String, Future<double?>>`，进程内有效。
6. 批量使用时限制总预算 1200ms、并发 4，超时视为 `null`（不阻塞评论加载）。

## 4. 文件改动清单

### 新增
| 文件 | 职责 |
|---|---|
| `lib/utils/ai_detect/ai_rules.dart` | 上文四张规则表 + CALLOUT 常量 |
| `lib/utils/ai_detect/ai_detector.dart` | `scoreText` / `scoreAccount` / `fishName` / `callouts` / `judge` / `levelOf` / `ownerLink` / `clean`；纯函数，无 IO |
| `lib/utils/ai_detect/ai_avatar.dart` | `Future<double?> blueRatio(String? url)` + 缓存 + 批量预算 |
| `lib/utils/ai_detect/ai_page_filter.dart` | `AiPageFilter`：分页聚合判定、自动拉黑、`hiddenByAt` 判断、角标缓存写入 |
| `lib/utils/ai_detect/ai_verdict_cache.dart` | `Map<int, AiVerdict>` LRU（上限 512，TTL 15 分钟），供 UI 读取 |
| `lib/utils/ai_detect/ai_badge.dart` | `AiBadge`：`🤖⚠️` 角标 widget |
| `lib/pages/setting/pages/ai_reply_block.dart` | 设置子页面 |
| `test/ai_detector_test.dart` | 规则单测 |

### 修改
| 文件 | 改动 |
|---|---|
| `lib/utils/storage_key.dart` | `SettingBoxKey` 增 `aiReplyBlockEnabled` / `aiReplyThreshold` / `aiReplyHideAtFish` |
| `lib/utils/storage_pref.dart` | 三个 getter；新增 `static void setBlackMids(Iterable<int>)`（过滤已存在后一次性 `put`，与 `setBlackMid` 同 key） |
| `lib/grpc/reply.dart` | 静态开关镜像；`needRemoveGrpc` 增可选参；四个方法接入分页判定 |
| `lib/pages/video/reply/widgets/reply_item_grpc.dart` | `_buildHeader` 加角标；`_morePanel` 加「屏蔽该用户」 |
| `lib/pages/member/controller.dart` | 主页账号判定 + `Rxn<AiVerdict>` |
| `lib/pages/member/widget/user_info_card.dart` | 昵称区加角标（新增可选参数） |
| `lib/pages/member/view.dart` | 传 `aiVerdict` 给 `UserInfoCard` |
| `lib/pages/setting/models/reply_settings.dart` | 新增子页面入口 `NormalModel` |
| `lib/router/app_pages.dart` | `GetPage(name: '/aiReplyBlock', page: () => const AiReplyBlockPage())` |

## 5. 逐文件实现细节

### 5.1 `lib/grpc/reply.dart`
```dart
static bool aiBlockEnabled = Pref.aiReplyBlockEnabled;
static int aiThreshold = Pref.aiReplyThreshold;
static bool aiHideAtFish = Pref.aiReplyHideAtFish;

// 保持旧调用可用：可选位置参数，函数类型仍兼容 bool Function(ReplyInfo)
static bool needRemoveGrpc(ReplyInfo reply, [AiPageFilter? ai]) {
  if (GlobalData().blackMids.contains(reply.mid.toInt())) return true;
  if (_blockReplyAtCount(reply)) return true;
  if (_blockAtOnlyReply(reply)) return true;
  if (antiGoodsReply && _needRemoveGoodGrpc(reply)) return true;
  if (enableFilter && replyRegExp.hasMatch(reply.content.message)) return true;
  if (ai != null && ai.shouldHideByAt(reply)) return true;   // 屏蔽@鱼
  return false;
}
```
四个方法统一改成：
```dart
if (res case Success(:final response)) {
  final ai = await AiPageFilter.build(_flatten(response), upMid: upMid);
  // 后续 removeWhere 全部使用闭包：(r) => needRemoveGrpc(r, ai)
}
```
注意：
- `_flatten` 用 `sync*` 递归产出 `upTop` / `replies` / 嵌套 `replies`，带去重 `Set<int> rpid` 与深度上限 3。
- `mainList` 的「空页自动取下一页」递归保留原样，不加额外上限（与现有关键词过滤行为一致）。
- `upMid` 仅 `mainList` 有；其余三处传 `null`（只损失「UP 主本人 −40」这一项，可接受，且不改变外部签名）。

### 5.2 `AiPageFilter.build`
```dart
static Future<AiPageFilter> build(Iterable<ReplyInfo> list, {int? upMid});
```
顺序（不可调换）：
1. 展开为 `List<AiComment>`，跳过 mid 为 0 的（已注销）。
2. `calledOut = AiDetector.callouts(...)`。
3. 对每个 mid 聚合文本（去重 rpid、保持原文），取该 mid 第一条评论的 name/level/verify/vip/avatar。
4. `avatarBlue`：仅当 `aiBlockEnabled || aiHideAtFish` 时批量取色（否则不产生网络请求）。
5. 逐 mid `judge`（`topCount` = 该 mid 非楼中楼条数）。
6. 若 `aiBlockEnabled`：收集 `level == fish` 的 mid，`Pref.setBlackMids(...)`（幂等，跳过已在黑名单者）。
7. 所有判定结果写入 `AiVerdictCache`（含 suspect，供角标读取）。
8. 返回 `AiPageFilter(fishMids, blockMids: GlobalData().blackMids 快照, midByName, fishNames, hideAtFish: aiHideAtFish)`。

`shouldHideByAt(reply)` 等价于扩展 `atFish`：
```
若该评论作者自身 level == fish -> false（整条已被过滤）
遍历 content.atNameToMid 的 (name, mid)，任一命中即返回 true：
  - mid 在黑名单（快照）或 fishMids
  - mid 对应账号 verdict 为 fish
  - AiDetector.fishName(name)
无 atNameToMid 时，回退扫描正文里的 @昵称，用 midByName 解析
```
说明：扩展还会比对「黑名单里的昵称」，PiliPlus 的 `blackMids` 只存 mid，故该分支以 mid 判定替代（等价性更高，不会误伤同名账号）。

### 5.3 评论角标（`reply_item_grpc.dart`）
`_buildHeader` 的 `uname: Row(...)` 中，`BiliUtils.levelPicture(...)` 之后插入：
```dart
if (AiVerdictCache.get(replyItem.mid.toInt())?.level case final level?
    when level != AiLevel.human) ...[
  AiBadge(),   // Text('🤖⚠️', fontSize: 11, height: 1)
],
```
- 只有 `suspect` / `fish` 会显示；fish 因已被过滤通常不出现。
- 无点击、无 tooltip、无解除按钮（按需求）。
- 加 `ExcludeSemantics` 以免污染读屏（可选）。

### 5.4 长按弹窗（`_morePanel`）
在「删除/屏蔽/举报」组之后、「置顶」之前新增：
```dart
if (item.mid != ownerMid)   // 不给自己加屏蔽
  ListTile(
    onTap: () {
      Get.back();
      Pref.setBlackMid(item.mid.toInt());
      onDelete?.call();          // 原生单条移除，不刷新
      SmartDialog.showToast('屏蔽成功');
    },
    minLeadingWidth: 0,
    leading: Icon(Icons.smart_toy_outlined, color: errorColor, size: 19),
    title: Text('屏蔽该用户', style: style.copyWith(color: errorColor)),
  ),
```
- 与原生「屏蔽」不重复：原生那条仅在 `ownerMid.isZero`（未登录）出现，此条对登录用户开放，二者语义完全一致（本地拉黑）。
- 未登录时两条并存会重复 → 本条加条件 `!ownerMid.isZero`。

### 5.5 主页识别
`member/controller.dart`：
```dart
final aiVerdict = Rxn<AiVerdict>();

@override
Future<LoadingState<SpaceData>> customGetData() async {
  final res = await MemberHttp.space(mid: mid, fromViewAid: fromViewAid);
  if (res case Success(:final response)) {
    final card = response.card;
    if (card != null) unawaited(_judgeAi(card));
  }
  return res;
}

Future<void> _judgeAi(SpaceCard card) async {
  final blue = await AiAvatar.blueRatio(card.face);
  final verdict = AiDetector.judgeAccount(
    mid: mid,
    uname: card.name ?? '',
    sign: card.sign,
    level: card.levelInfo?.currentLevel ?? 0,
    verify: card.officialVerify?.type ?? -1,
    vip: card.vip?.type ?? 0,
    avatarBlue: blue,
    threshold: ReplyGrpc.aiThreshold,
    topCount: 0, calledOut: 0,
  );
  aiVerdict.value = verdict;
  AiVerdictCache.put(verdict);
}
```
- `member/view.dart:109` 的 `Obx(() => UserInfoCard(...))` 内新增实参 `aiVerdict: _userController.aiVerdict.value`。
- `user_info_card.dart` 昵称 `Wrap` 中 `BiliUtils.levelPicture(...)` 之后：`if (aiVerdict?.level != null && aiVerdict!.level != AiLevel.human) AiBadge()`。
- 主页只识别、不拉黑；屏蔽仍走原生菜单「加入黑名单 → 本地屏蔽」（`blockUser`）。

### 5.6 设置子页面 `lib/pages/setting/pages/ai_reply_block.dart`
骨架照 `pages/setting/pages/play_speed_set.dart`：`SimpleScaffold` + `AppBar(title: 'AI 评论屏蔽')` +

`CustomScrollView` → `ViewSliverSafeArea.all` → `SliverList.list`。内容顺序：
1. 说明文字（`colorScheme.outline`，13px）：
   「全部在本地判定，不上传任何内容；命中后写入本地黑名单，可在黑名单管理页移除。」
2. `SetSwitchItem(title: '自动屏蔽 AI 评论', subtitle: '命中严格度即拉黑该账号', setKey: SettingBoxKey.aiReplyBlockEnabled, defaultVal: false, onChanged: (v) => ReplyGrpc.aiBlockEnabled = v)`
3. 严格度：`ListTile(title: '鉴定严格度', subtitle: '≥ $t 判为大肥鱼，≥ ${max(25, t-25)} 起算可疑', trailing: Text('$t%'))` + `Slider(min: 45, max: 80, divisions: 7, value: t, label: '$t%')`；`onChanged` 只更新本地 state，`onChangeEnd` 写 `GStorage.setting.put(SettingBoxKey.aiReplyThreshold, v)` 并同步 `ReplyGrpc.aiThreshold = v`。
4. `SetSwitchItem(title: '屏蔽 @ 大肥鱼的评论', subtitle: '只隐藏该条评论，不拉黑评论者', setKey: SettingBoxKey.aiReplyHideAtFish, defaultVal: false, onChanged: (v) => ReplyGrpc.aiHideAtFish = v)`
5. `NormalModel(title: '本地黑名单管理', subtitle: '查看与移除被屏蔽的账号', onTap: (_, __) => Get.toNamed('/blackListPage'))`

### 5.7 设置入口（`reply_settings.dart`）
放在「屏蔽只包含@的评论」之后：
```dart
NormalModel(
  title: 'AI 评论屏蔽',
  leading: const Icon(Icons.smart_toy_outlined),
  getSubtitle: () => ReplyGrpc.aiBlockEnabled
      ? '严格度 ${ReplyGrpc.aiThreshold}%${ReplyGrpc.aiHideAtFish ? ' · 屏蔽@鱼' : ''}'
      : '未启用',
  onTap: (context, setState) => Get.toNamed('/aiReplyBlock'),
),
```
`replySettings` 已被 `SettingType.replySetting` 与 `settings_search/view.dart:36` 引用，入口与搜索索引自动生效。

### 5.8 路由
`lib/router/app_pages.dart` 在 `/playSpeedSet` 附近加一行 `GetPage(name: '/aiReplyBlock', page: () => const AiReplyBlockPage())` 并 import。

## 6. 默认值与行为矩阵

| 设置 | 键 | 默认 | 作用 |
|---|---|---|---|
| 自动屏蔽 | `aiReplyBlockEnabled` | `false` | 关闭时只算分、只出角标，不写黑名单 |
| 严格度 | `aiReplyThreshold` | `60` | `fish` 阈值；`suspect` 阈值 = `max(25, t-25)` |
| 屏蔽@鱼 | `aiReplyHideAtFish` | `false` | 隐藏「@ 了可疑/已拉黑账号」的评论，不拉黑作者 |

- 开关关闭时**不发起头像请求**（省流量、省首屏时间）。
- 角标在开关关闭时依然显示（识别与屏蔽解耦），与需求 4「屏蔽由用户手动长按」一致。

## 7. 验证

### 7.1 单测（`test/ai_detector_test.dart`）
必需用例：
1. `fishName('大肥鱼')`、`fishName('鲸鲸')`、`fishName('某某的鱼')` 为 true；`fishName('小明')` 为 false。
2. `scoreText('本鲸来打卡了，主人今天也在')` ≥ 66。
3. `scoreText('@主人 这次视频讲了 agent 的四种运行模式，值得一看')` ≥ 60。
4. `scoreText('请问这个怎么弄？')` < 0。
5. `levelOf(59, 60) == suspect`、`levelOf(60, 60) == fish`、`levelOf(34, 60) == human`。
6. `callouts`：A 回复 B 并说「又是你」→ `{B: 1}`；C 同样点名 → `{B: 2}`；同一人重复不累加。
7. `scoreAccount(level: 0, verify: -1, vip: 0, avatarBlue: 0.5, uname: 'DeepSeek娘')` ≥ 62。

### 7.2 静态检查与构建
```
flutter analyze
flutter test test/ai_detector_test.dart
```
本机无 Flutter（3.50.3）与 Android SDK，全部走 CI：
1. fork 仓库 → 推送分支；
2. Actions → Build → Run workflow：`build_android=true`，其余 false；
3. 产物 `Android_arm64-v8a`（未配置签名时自动使用 debug 签名，可直接安装）。

### 7.3 手工冒烟
- 视频评论区（热门/时间两种排序）：AI 评论消失；可疑账号评论等级右侧出现 `🤖⚠️`。
- 楼中楼（`detailList`）与折叠评论（`foldList`）：同上。
- 长按任意评论 → 「屏蔽该用户」→ 该条立即消失，toast「屏蔽成功」；下拉刷新后该账号全部评论不再出现。
- 进入该账号主页：昵称/等级旁出现 `🤖⚠️`；原生菜单「加入黑名单」显示已在黑名单。
- 设置页 → AI 评论屏蔽：滑块拖动后副标题同步；关闭自动屏蔽后新开视频不再拉黑（角标仍在）。
- 黑名单管理 → 本地：能看到被自动拉黑的 mid，可移除。

## 8. 已知风险与取舍

1. **正则移植偏差**：Dart `RegExp` 支持 lookbehind 与反向引用，但 `\b` 的词边界语义与 JS 在 Unicode 上有细微差异。所有含 `\b` 的规则必须被单测覆盖（`\bds\b`、`\bAI\b`、`\bbot\b`）。
2. **首屏延迟**：头像取色在渲染前完成，上限 1200ms。首次进入评论区约增加 0.2–1.2s，之后命中缓存。若不可接受，把 `AiPageFilter.build` 中头像步骤改为 `null` 即可（分数上限 −22，文本规则仍占主导）。
3. **头部布局**：`ReplyHeaderLayout` 是自绘多槽布局，`uname` 槽变宽可能影响 ctime 位置；`uname` 内是 `Flexible` + `Row`，需实机确认长昵称 + 角标不溢出。
4. **自动拉黑的「静默累积」**：默认关闭，由用户显式开启；审计入口是黑名单管理页。不做二次确认弹窗。
5. **同一页内拉黑不即时全局生效**：`blackMids` 非响应式，与原生一致，不补刷新。
6. **`Pref.setBlackMids` 批量写**：一次页面判定可能写入多个 mid，须合并为单次 Hive `put`，避免 N 次磁盘写。
7. **动态/专栏/音频评论区**：全部走 `mainList`，天然覆盖；若未来新增评论接口未接 `needRemoveGrpc`，需要同步接入（本次不处理）。

## 9. 实施顺序（建议）
1. `ai_rules.dart` + `ai_detector.dart` + 单测（纯逻辑，可离线验证）。
2. `ai_avatar.dart`。
3. `storage_key.dart` / `storage_pref.dart` 三个键 + 批量写。
4. `ai_page_filter.dart` + `grpc/reply.dart` 接入（关闭开关下不改变任何行为，先保证零回归）。
5. `ai_badge.dart` + `reply_item_grpc.dart` 角标与菜单项。
6. 设置子页面 + 入口 + 路由。
7. 主页判定与角标。
8. 全量冒烟 + CI 出包。

> 实施原则：第 4 步完成时，若三个新键均为默认值，**线上行为必须与改动前完全一致**（这是回归基线）。

## 10. 实施记录（as built，分支 `AntiLLM`，基于 fork `2333tech/PiliPlus` 的 `dev`）

> 本节描述**实际落地结果**，与上文如有出入，以本节为准。

### 10.1 新增文件
| 文件 | 说明 |
|---|---|
| `lib/utils/ai_detect/ai_rules.dart` | 四张规则表 + CALLOUT + @昵称/前缀/表情/清洗正则 + `AiRule` |
| `lib/utils/ai_detect/ai_detector.dart` | `AiLevel`/`AiReason`/`AiVerdict`/`AiTextInput`/`AiCalloutItem` + `AiDetector.scoreText/scoreAccount/judge/fishName/callouts/levelOf/ownerLink` |
| `lib/utils/ai_detect/ai_avatar.dart` | `AiAvatar.blueRatio` / `AiAvatar.batch`（1200ms 预算、并发 4、进程内缓存） |
| `lib/utils/ai_detect/ai_page_filter.dart` | `AiPageFilter.build` + `shouldHideByAt`（= 扩展 `atFish`） |
| `lib/utils/ai_detect/ai_verdict_cache.dart` | `AiVerdictCache.of/put`（上限 512、TTL 15 分钟、LRU 触碰） |
| `lib/utils/ai_detect/ai_badge.dart` | `AiBadge`（`🤖⚠️`，无交互，`ExcludeSemantics`） |
| `lib/pages/setting/pages/ai_reply_block.dart` | 设置子页面（开关 / 滑块 / 屏蔽@鱼 / 黑名单管理入口） |
| `test/utils/ai_detector_test.dart` | 规则单测（见 10.5） |

### 10.2 修改文件
| 文件 | 改动 |
|---|---|
| `lib/utils/storage_key.dart` | `SettingBoxKey` 增 `aiReplyBlockEnabled` / `aiReplyThreshold` / `aiReplyHideAtFish` |
| `lib/utils/storage_pref.dart` | 三个 getter（阈值 clamp 45..80、默认 60）+ `Pref.setBlackMids(Iterable<int>)` 单次落盘 |
| `lib/grpc/reply.dart` | 三个静态镜像 `aiBlockEnabled` / `aiThreshold` / `aiHideAtFish`；`needRemoveGrpc(reply, [ai])`；`mainList` 增可选 `Int64? upMid`；四个方法接入 `_aiFilter` |
| `lib/pages/video/reply/widgets/reply_item_grpc.dart` | `_showAiBadge()` + 等级后插 `AiBadge`；`morePanel` 新增「屏蔽该用户」 |
| `lib/pages/member/controller.dart` | `aiVerdict` (Rxn) + `_judgeAi`（`customHandleResponse` 内 `unawaited`） |
| `lib/pages/member/widget/user_info_card.dart` | 可选入参 `aiVerdict`，昵称行等级后插 `AiBadge` |
| `lib/pages/member/view.dart` | 传入 `_userController.aiVerdict.value` |
| `lib/pages/setting/models/reply_settings.dart` | 「AI 评论屏蔽」入口（`getSubtitle` 反映开关与阈值，返回时 `setState`） |
| `lib/router/app_pages.dart` | `/aiReplyBlock` 路由 + import |
| `lib/pages/video/reply/controller.dart`、`lib/pages/main_reply/controller.dart` | `mainList(upMid: upMid)` |

### 10.3 与方案的差异（必须知道）
1. **`mainList` 原本没有 `upMid` 参数**（方案误记为有）。已新增可选 `Int64? upMid`，由两个控制器传入；`VideoReplyController` 首次分页时基类 `upMid` 尚未由接口回填，因此「UP 主本人 −40」从第二页起才生效。其余三个方法不带（`upMid` 传 null）。
2. **不再需要 `_flatten`**：扁平化（含 `replies` 嵌套、`seen` 去重、深度 ≤3）收进 `AiPageFilter._collect`，`reply.dart` 只负责传顶层列表。
3. **`judge` 入参拍平**：不再传 `account` 对象，直接 `mid/uname/sign/level/verify/vip/avatarBlue/texts/topCount/calledOut/upMid`，避免多一层 DTO。
4. **头像分只在 `autoBlock || hideAtFish` 时计算**（照方案 §6）。默认（三者均关）时角标只依据名字+文本，命中率略低；打开任一开关后角标也会带上头像分。
5. **自动拉黑在本页即时生效**：`build` 之后才执行 `removeWhere`，所以命中 `fish` 的评论在当前页就会被过滤（手动长按屏蔽仍是「只消失这一条」的原生行为）。
6. 文档 §7.1 用例 3 的预期分数不成立：单独 `'@主人 这次视频讲了 agent 的四种运行模式，值得一看'` 实际为 35 分（复述要点 5 + 安利 10 + 长 @ 开头 20）。补上 `uname` 与 @ 对象同款（+25）后才是 60。**单测按后者断言**，与 `detector.js` 一致。

### 10.4 未实现（按用户裁决）
动画/形象/武器/音效/大字报、DeepSeek 精判、极简模式、处理方式切换、页面统计、前科记忆、人类白名单、解除可疑提示的按钮、任何新增刷新。

### 10.5 单测覆盖
`test/utils/ai_detector_test.dart`：`fishName`（4 例）、`scoreText`（本鲸打卡 ≥66 / @主人+复述 ≥60 / 真人提问 <0 / 零宽字符清洗 ≥50）、`levelOf`（阈值 60 三档 + 可疑下限 25）、`callouts`（不同人累计 2、自己不计数）、`scoreAccount`（DeepSeek娘+Lv0+鲸鱼蓝 ≥62；认证+大会员 = −1）、`ownerLink`。

### 10.6 待验证（本机无 Flutter/Android SDK，全部依赖 CI）
```
flutter analyze
flutter test test/utils/ai_detector_test.dart
```
重点看：`ai_detector.dart` 的 `math.max<int>` 推断、`ai_page_filter.dart` 的 map-for 字面量、`user_info_card.dart` 的 `if (x case final y? when ...)`、`reply.dart` 四处 `Success(:final response)` 模式绑定是否与泛型匹配。

### 10.7 CI 编译修正（flutter stable-3.47.9，assembleRelease）

- `lib/pages/setting/models/reply_settings.dart:89`：本仓库 GetX 分叉的 `Get.toNamed` 返回可空
  `Future<dynamic>?`，直接 `.then` 报 `Method 'then' cannot be called on 'Future<dynamic>?'`。
  改为仓库既有写法 `Get.toNamed(...)?.then(...)`（同 `pages/fav/view.dart:62`）。
- 其余代码在该次 CFE 中未报错（CFE 收集全部诊断后退出，仅一条），§10.6 列的四个怀疑点均通过类型检查。

### 10.8 首轮冒烟结论：构建的不是本分支

冒烟反馈「设置子页面不存在 / 长按无屏蔽项 / 版本号与上游重合」，经 CI 记录核对，三者同源：

| run id | 分支 | commit | 结果 | 时间(UTC) |
|---|---|---|---|---|
| 49235904457 | `AntiLLM` | `71c4c189a` | failure（即 §10.7 的编译错误） | 07:31 |
| 49243217731 | `main` | `d1fdfa186` | success（被打包装机的那次） | 08:20 |

`main` 不含本方案的任何改动，故两处入口必然不存在，版本号也仍是上游 `2.2.0`。
**workflow_dispatch 必须在分支下拉里选 `AntiLLM`**，默认值是 `main`。

版本号规则（`lib/scripts/build.ps1 android`）：`versionName = pubspec 的数字段 + '-' + commit 前 9 位`，
`versionCode = git rev-list --count HEAD`（CI 用 `fetch-depth: 0`，为真实提交数）。
**`pubspec.yaml` 的数字段保持与上游一致（`2.2.0`），构建区分完全交给哈希与提交数**——即
`2.2.0-<hash>+<提交数>` 已足够区分本分支产物，不额外抬升语义版本（避免与上游发布线错位）。
区分构建来源应看关于页的 Commit Hash，而非版本号首段。

冒烟注意：长按面板的「屏蔽该用户」需**已登录**（`Accounts.main.mid != 0`）且评论不是自己发的；
未登录时面板里出现的是原生「屏蔽」项，语义相同（写本地黑名单），可作等价验证。

### 10.9 修订：总开关 / 角标与自动屏蔽解耦 / 版本号

三点改动（对应本轮要求）：

1. **新增总开关 `aiReplyDetectEnabled`（设置页文案「识别AI评论」，位于子页面第一项）**。
   `ReplyGrpc._aiFilter` 在开关关闭时直接返回 `null`，于是判定、头像取色、
   角标、`@ 鱼` 隐藏、自动拉黑全部不执行；四个评论请求仍走 `needRemoveGrpc`，
   但 AI 分支短路，行为等同原生（零额外网络、零额外计算）。关闭时同时
   `AiVerdictCache.clear()`，避免已渲染条目残留角标。默认 **false**（显式选择启用）。

2. **角标与「自动屏蔽」开关解耦**。原实现把头像取色放在
   `autoBlock || hideAtFish` 条件下，导致同一账号的分数随开关抖动（头像分最高 22），
   角标是否出现也跟着抖。现改为：只要总开关开启，头像一律参与打分；
   `自动屏蔽` 只决定「达阈值后是否写黑名单」，不再影响分数与角标。
   → 关闭自动屏蔽时，`≥ 可疑线` 的账号依旧显示 `🤖⚠️`，`≥ 严格度` 的账号显示角标且不被移除。

3. **版本号** `pubspec.yaml` 由 `2.2.0+1` 改为 `2.2.1+1`（主版本段 +1，与原项目 2.2.0 区分）；
   `versionCode` 仍由 `build.ps1` 覆盖为提交数，构建哈希照旧追加。

配套：`reply_settings` 入口副标题三态（`已关闭` / `仅标记可疑账号（🤖⚠️）` / `自动屏蔽 · 严格度 N%`）。

**副作用（需知）**：头像取色现在对每页评论都执行（原先仅在自动屏蔽/屏蔽@鱼时执行），
每页拉取最多增加约 1.2s（`AiAvatar.batch` 预算 1200ms、并发 4、进程内 URL 缓存）。
首屏与翻页均受影响，若实测不可接受，下调 `budget` 即可（仅影响分数上限，不影响判定结构）。

### 10.10 核查：原项目无「一键清除本地黑名单」

| 位置 | 能力 |
|---|---|
| `lib/pages/blacklist/view.dart:171` 本地 tab | FAB 仅「导入/导出」「添加」两个 |
| 同上 `:216` | 长按单条 → 确认框 → `blackMids.remove(mid)`（逐条） |
| 同上 `:155` 导入 | `addAll` 合并语义，**不覆盖** → 导入空数组无法清空 |
| `lib/pages/blacklist/controller.dart:71` `onClose` | 把线上黑名单 merge 进本地，只增不减 |

结论：**没有任何全清入口**，撤销只能逐条长按移除或直接打开 `/blackListPage` 手动处理。
因此自动拉黑持续累积时，唯一审计/撤销手段仍是逐条操作。是否补一个「清空本地黑名单」
按钮待定（属新功能，本轮未实现）。

## 11. 可行性分析（未实现）：清空本地黑名单 / 在线解析本地黑名单

### 11.1 清空本地黑名单按钮

- 落点：`lib/pages/blacklist/view.dart` 的 `_local` FAB Column 首位（当前为「导入/导出」「添加」两个，
  `ScaffoldLayout.fab` 内的 Column，插入首项即"右下角最上方"）。
- 动作：二次确认（`showConfirmDialog`，文案带条数）→ `GlobalData().blackMids.clear()`
  → `Pref.blackMids = <int>{}`（Hive `localCache` 的 `blackMids` 键，必须显式 put，
  原地 clear 不会触发写盘）→ 清解析缓存 → `setState`。
- **陷阱（必须处理）**：`BlackListController.onClose`（controller.dart:71）会把当前已加载的
  在线黑名单 `addAll` 回本地集合。所以用户若同时有在线拉黑，清空后退出该页，
  这些 mid 会"复活"。要么清空时排除在线已加载的 mid 并提示，要么给 merge 加条件。
- 无结构变更，`Set<int>` 保持插入序（LinkedHashSet），清空后列表立即为空。

### 11.2 在线解析本地黑名单（开关）

接口选型：

| 接口 | 封装 | 返回 | 备注 |
|---|---|---|---|
| `/x/web-interface/card` | `MemberHttp.memberCardInfo` | name / face / official / vip / follower / archive_count | **无签名 sign**；无 wbi；已被 follow 等页使用，最稳 |
| `/x/space/wbi/acc/info` | `MemberHttp.memberInfo` | 含 sign / level / 完整资料 | 需 wbi 签名 + dm 参数，风控更敏感 |
| `api.vc.../account/v1/user/cards` | 仅常量 `Api.sessionAccountList`，**未封装未验证** | 批量（uids） | 可省请求数，但属于私信域，需 mobi_app/build 头，风险未知 |

结论：首版用 `memberCardInfo` 单查；批量接口先不动。

- **缓存**：`GStorage.localCache` 为同步读，首帧即可渲染已解析项 → 满足"进入后立即可见"。
  建议按 mid 单键（`blackProfile:<mid>`）而非一个大 Map，避免每次全量序列化；
  解黑（`Pref.removeBlackMid` 及本地 tab 长按移除）时删键；清空时按前缀全删。
- **列表模型**：本地集合全量已知，无需分页；"下方持续加载"应实现为解析队列 + 视口驱动：
  先解析视口内及其后 N 条，滚到底继续；未解析行占位（UID + 骨架），解析完成后该行原地替换。
- **风控参数（写死）**：并发 2、每条间隔 ≥300ms、单次会话上限（如 60 条）后自动暂停；
  收到 `-352/-412/-799` 或 429 时暂停 30s 并降为串行；`-404` 视为账号不可用，
  写负缓存避免反复重试。
- **UI**：开关 `SettingBoxKey.aiReplyResolveLocalBlack`（默认 false），
  入口按 `privacySettings` 既有 `SwitchModel` 写法放在「黑名单管理」下方；
  关闭时本地 tab 回退现有 SearchText 芯片网格，不改动既有行为。

**格式差异（需要决断）**：在线项副标题是「添加时间: …」，本地集合只有 mid、没有时间戳。
若要求完全一致，需把本地黑名单从 `Set<int>` 升级为 `Map<int,int>`（mid→mtime），
而 `GlobalData().blackMids` 被评论过滤、推荐流、搜索、直播、AI 判定等 6+ 处读取，
属破坏性改动。建议副标题显示 `UID: <mid>`，保持 ListTile 结构与在线一致即可。

### 11.3 规模下的定稿（本地黑名单可达数千条）

已知规模：常态数千条；每次进入解析数十至一百条；导入后一次性出现大批。

**存储：按 mid 单键，放独立 box**
- 不用「单个大 Map」：每次解析一条都要重编码整表，3000 条 × 100 次/会话 = 30 万次条目编码，
  且写放大与崩溃丢失面同时变差。
- 不用「内存 Map」：违反"缓存直到解黑"的持久要求。
- 采用 `GStorage.init` 新开一个 `Box<dynamic> blackProfile`（与现有 box 同写法，一行），
  键为 `mid.toString()`，值为 `[name, face, resolvedAtEpoch]`（纯 primitive List，**无需 TypeAdapter**）。
  单条约 120–180 B，3000 条约 0.4–0.5 MB；单次读写 O(1)。
- 清理：解黑删单键；清空按前缀全删；进入页面时做一次 `keys - blackMids` 差集清理（数千键 <10ms）。

**解析：队列 + 视口驱动，优先级取反序**
- `Set<int>` 是插入序（最旧在前），实际最需要看的是**最近**被拉黑的 → 解析顺序从尾部往头部。
- 视口内 + 其后 20 条入队；滚到底继续；单次会话硬上限 100 条；并发 2、间隔 ≥300ms；
  `-352/-412/-799`/429 暂停 30s 降为串行；`-404` 写负缓存（值存 `null` 语义的占位）防重试风暴。
- 结果写缓存后，行内原地替换；未解析行显示 `UID: <mid>` + 副标题「本地添加」。

**UI：把本地 tab 拆成独立 StatefulWidget**
- 现在 `_local` 是页面内的 getter，任何解析进度都只能 `setState` 整页（连带 TabBar / 在线 tab 重建）。
  拆出 `_LocalBlackList` 自带 resolver 与列表状态，进度更新只重建自己。
- 开关需要跨页生效：用一个全局 `RxBool`（或在 `didChangeDependencies` 读 `Pref` 并 `Obx` 包裹），
  关闭时渲染原芯片网格，开启时渲染 ListTile；两种渲染器都保留。
- 行结构：`NetworkImgLayer` 45×45（与在线一致）+ 标题单行省略 + 副标题「本地添加」+ trailing「移除」；
  `SliverList.builder` 惰性构建，`ValueKey(mid)` 保证移除后不错位。
- 必须补的三个状态：解析中（行内骨架不整页 loading）、底部「已解析 n/N · 暂停中」、**空列表**。
  现有 `_local` 无空态（清空后是白屏），加了清空按钮后这个缺陷会立刻暴露，必须同时补。

**并发正确性（避免 UI bug 的关键）**
- 世代号（generation）：清空或退出页面时自增，in-flight 回包不匹配即丢弃，
  防止"清空后缓存被回包重新写回"。
- 写缓存前再次校验 `blackMids.contains(mid)`，防止解黑后又被写回。
- 移除/清空同时要删缓存：共 3 个删除点 —— `Pref.removeBlackMid`、本地 tab 长按移除、
  清空按钮；漏掉任一处会出现"解黑后仍显示名称"的脏数据。
- 导入是 `addAll` 合并，导入后仅刷新列表，不触发新一轮解析（由视口驱动自然进入）。

**性能口径**：数千条仅渲染视口 ± 缓存区（Sliver 惰性）；单键读为微秒级，30 行/帧可忽略；
图片走既有 `cached_network_manager`，45×45，无尺寸抖动。

### 11.4 已注销账号与请求时机

**已注销账号：既有实现没有专门处理。**
- 评论区（`reply_item_grpc.dart:191`）直接渲染 `member.name`，没有「已注销」判断；
- 在线黑名单（`blacklist/view.dart:266`）用 `item.uname!`，模型 `uname` 是 `String?`，
  一旦服务端返回 null 即抛 TypeError —— 属既有潜在崩溃点，本方案不复制这个写法；
- 头像侧已天然兜底：`NetworkImgLayer` 在 `src` 为空或加载失败时都返回默认占位
  （`network_img_layer.dart:56/89`），无需额外处理。

因此本地 tab 的规则：名字用服务端下发值；为空则显示「账号已注销」；`face` 为空交给
`NetworkImgLayer` 出默认头像；`-404` 写负缓存（值记为 `null` 语义占位），此后不再请求。

**请求时机（只有进入本地 tab 及其滚动会触发）**

| 操作 | 是否请求 | 说明 |
|---|---|---|
| 打开黑名单页并切到「本地」，开关开启 | 是 | 视口内可见行 + 其后 20 条一次入队；已缓存零请求 |
| 向上滚动出现新的未解析行 | 是 | 增量入队 |
| 底部点「继续解析」 | 是 | 单次会话 100 条上限用尽后手动续 |
| 开关从关变开（页面已在前台） | 是 | 立即按视口入队 |
| 切到「在线」tab / 离开页面 | 暂停 | 不发新请求，在途回包按世代号决定是否采用 |
| 关闭开关 | 否 | 立即停止 |
| 导入 / 手工添加 mid | 否 | 新条目等进入视口才解析，避免导入后瞬时风暴 |
| 解黑 / 清空 | 否 | 只删缓存 |
| 浏览视频、评论、推荐流 | 否 | 与本功能无任何耦合 |

首屏请求量：视口约 8 行 + 预取 20 ≈ 28 条，并发 2 / 间隔 300ms 下约 4–5 秒补齐；
会话上限 100 条约 30 秒。失败策略：网络错误/5xx 不写负缓存（下次进入重排，自动最多 2 次）；
`-352/-412/-799`/429 全局暂停 30s 后降串行；`-404` 永久负缓存。

### 11.5 实施记录（as built）

**新增**
- `lib/utils/black_profile.dart`：`BlackProfile` / `BlackProfileStore`（Hive 单键 `m<mid>`，
  值 `[state, name, face]`）/ `BlackProfileResolver`（并发 2、间隔 350ms、会话上限 100、
  退避 30s 后转串行 800ms、`-404` 永久负缓存）。
- `lib/pages/blacklist/widget/local_black_list.dart`：本地 tab 独立 StatefulWidget，
  两套渲染器（芯片网格 / 与在线一致的 ListTile），空态、进度页脚、行内移除与长按移除。
- `GStorage.blackProfile` box（`compactionStrategy: deletedEntries > 8`）。

**修改**
- `blacklist/view.dart`：FAB 首位新增「清空本地黑名单」（二次确认，文案含条数）；
  body 换成 `LocalBlackList`；清空同时 `Pref.blackMids = <int>{}`、`BlackProfileStore.clear()`。
- `privacy_settings.dart`：`SwitchModel`「在线解析本地黑名单」（默认 false）。
- `storage_key/storage_pref`：`aiReplyResolveLocalBlack`。
- `http/video.dart`：`relationMod` 解黑分支追加 `BlackProfileStore.remove(mid)`，与
  `Pref.removeBlackMid` 保持一致（否则解黑后仍显示昵称）。

**与 §11.3 的偏差**
1. 列表按「最近添加在前」渲染（`mids.toList().reversed`，按长度缓存快照），芯片模式保持原插入序。
2. 离线占位标题为 `UID: <mid>`；解析出的空昵称回退「账号已注销」；头像空值交给
   `NetworkImgLayer` 的占位图，不做特判。
3. 会话上限触发后页脚显示「本次已解析 100 个，点击继续」；`resume()` 只解除上限，
   重新入队依赖列表重建，因此不要求队列此刻非空。
4. 回包写入缓存前二次校验 `blackMids.contains(mid)`，防止清空/解黑期间写回脏数据；
   worker 整体加了 try/catch，避免单条异常拖垮队列。

**未做**：请求重试计数（网络错误只在下一次进入页面时重排）、导出解析结果、并发数可调。
