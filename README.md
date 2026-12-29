# 缪斯翻译（MuseTranslate）

为 Yucheng 写的原生 iOS 翻译 App，Swift / SwiftUI，自己写的代码，不依赖任何现成翻译 App。

## 功能

1. **屏幕图层实时翻译**
   - Broadcast Upload Extension（ReplayKit）读屏，节流 2fps、帧宽压到 720px（扩展内存上限约 50MB）
   - Vision OCR 识别屏幕英文，Apple Translation framework（iOS 18+）翻译成中文
   - 画中画（PiP）悬浮窗显示「截图 + 中文译文盖在英文原位置」，浮在其他 App 之上、不挡点击，可拖动、可滑到屏幕边缘隐藏
2. **语音翻译**：说中文（Speech 识别）→ 英文大字显示 → 「3 秒后朗读」延迟朗读给 Siri（点后长按侧边键唤醒 Siri，可取消；优先 premium/enhanced 美式嗓音、rate 0.42、走扬声器）+ 慢速立即朗读跟读 + 复制。同机播放受回声消除影响，Siri 不保证识别，识别不了可用复制 + Type to Siri。
3. **记录**：中英文对照历史（SwiftData），可回放朗读、复制、删除、搜索
4. **反向翻译**：英文粘贴进来翻中文，可朗读中文
5. 界面全简体中文、大字体

## 工程结构

```
MuseTranslate/        主 App（SwiftUI）
BroadcastExtension/   广播上传扩展（读屏 + OCR）
Shared/               App 与扩展共享（回环帧协议 + App Group 回退）
project.yml           XcodeGen 工程定义（生成 .xcodeproj）
.github/workflows/    GitHub Actions：macos runner 编译未签名 IPA
```

- 主 App Bundle ID：`com.muse.translate`
- 扩展 Bundle ID：`com.muse.translate.broadcast`
- App Group（工程声明值）：`group.com.muse.translate`
- 最低系统：iOS 18.0（Translation framework 需要）
- 当前版本：1.2（build 13）

### 免费签名的 App Group 改写（1.1 修复）

iloader / AltStore / SideStore 这类免费 Apple ID 签名工具会把 App Group
改写成带 Team ID 后缀的实际标识，并把实际值写进主 App 与扩展各自
Info.plist 的 `ALTAppGroups`；bundle ID 也可能被同样改写。1.0 版代码
硬编码原始 group，真机上主 App 与广播扩展读不到同一共享容器，表现为
广播能启动（红色标记）但预览全黑、切 App 后没有悬浮窗。

1.1 起 `Shared/SharedModels.swift` 在运行时解析：优先读 `ALTAppGroups`
（兼容数组/字符串），再试原始 group，选第一个能拿到容器 URL 的候选；
广播扩展 bundle ID 由当前 bundle ID 推导（`X` → `X.broadcast`）。
界面只显示「共享通道正常/异常」，不显示实际 group 标识。

### 本机回环传输（1.2 修复）

1.1 真机复测：PiP 悬浮窗能出现但全黑，诊断仍是「共享通道异常 ·
还没收到画面」——iloader 免费签名后 App Group 容器实际不可用，
运行时解析 ALTAppGroups 也救不回来。1.2 起改掉对 App Group 的依赖：
主 App 启动时在 `127.0.0.1:18765` 起 NWListener（只绑回环地址），
广播扩展作为客户端把降采样 JPEG 帧 + OCR 结果以长度前缀包发过来
（协议见 `Shared/SharedModels.swift` 的 `FrameTransport`，
服务端见 `MuseTranslate/FrameHub.swift`）。发送中丢弃新帧不堆积，
断开自动重连；App Group 文件仅保留为可选回退。
屏幕翻译与屏幕指引共用同一帧来源。诊断文字区分
「等待广播连接 / 已连接等待画面 / 已收到画面 时间 · OCR 条数」。
主 App Info.plist 带中文 `NSLocalNetworkUsageDescription`，
启动后前台自连一次触发可能的本地网络授权弹窗。

## 编译

本地（有 Mac 时）：

```bash
brew install xcodegen
xcodegen generate
open MuseTranslate.xcodeproj
```

没有 Mac 时用 GitHub Actions：把本目录推到 GitHub 仓库，Actions 里手动运行
`Build unsigned IPA`，下载产物 `MuseTranslate-unsigned.ipa`。

## 自签安装（SideStore，免费 Apple ID）

1. 电脑上装 SideStore / AltServer，或按 SideStore 官网说明在 iPhone 上完成配对
2. 用免费 Apple ID 登录 SideStore，把 `MuseTranslate-unsigned.ipa` 导入安装
3. 免费签名有效期 **7 天**，到期前在 SideStore 里点刷新续签（同一 Wi-Fi 下自动刷新）
4. 免费账号同时最多装 3 个自签 App。签名工具改写 App Group / bundle ID
   已由代码在运行时解析（见上），不需要改 `project.yml` 里的声明值。

## 首次使用

1. 打开 App，「说话翻译」页允许麦克风和语音识别权限
2. 首次翻译时系统可能提示下载中英文语言包，联网下载一次，之后可离线翻译
3. 「屏幕翻译」页：点广播按钮 → 选「缪斯屏幕翻译」→ 开始广播 → 打开悬浮窗 → 切到别的 App

## 已知限制

- 1.0 已真机验证：说话翻译可用；屏幕翻译因 App Group 改写问题预览全黑、
  无悬浮窗，1.1 已针对性修复（运行时解析 group、PiP timebase/占位图/
  delegate 状态、单例保活、诊断行），待真机复测确认。
- 「屏幕翻译」页有诊断行：共享通道、最近收到画面时间、识别文字数量、
  悬浮窗真实状态，复测时看这一行即可定位卡在哪一环。
- 银行类 App、部分视频 App 会隐藏屏幕内容不让读屏，悬浮窗里会是黑的（苹果系统限制）
- 读屏时系统显示红色录制标记，无法隐藏（苹果规定）
- PiP 悬浮窗是系统小窗，不是全屏覆盖层；译文盖在小窗里的截图对应位置
- 语音识别默认中文；英文朗读用系统 en-US 声音
- Translation framework 语言包未下载时翻译会失败，App 内有提示；代码留了
  `TranslatorService` 接口，将来可接自有服务器翻译

## 屏幕指引模式（服务器协议）

「屏幕指引」标签页：开启广播读屏后，App 每 1.5 秒把最新一帧
（宽 720px JPEG，来自广播扩展经 App Group 传递）上传到用户填写的服务器，
再拉取指令，在 PiP 悬浮窗截图上画红圈+箭头，并用中文语音朗读指令。

服务器地址与令牌在 App 内填写（默认留空，未填不能开启）。
会话号 App 自动生成并显示，用于区分不同设备/会话。

接口定义（中转服务按此实现即可）：

### POST /frame — 上传屏幕帧
- 请求头：`Content-Type: image/jpeg`，`X-Session: <会话号>`
- 可选鉴权：`Authorization: Bearer <令牌>`
- 请求体：JPEG 图片原始字节
- 返回：任意 200 即可（App 不读响应体）

### GET /instruction?session=<会话号> — 拉取指引指令
- 可选鉴权：`Authorization: Bearer <令牌>`
- 返回 200 + JSON：
  ```json
  {"text": "点右上角的加号", "x": 0.9, "y": 0.08, "action": "tap"}
  ```
  - `text`：中文指令，显示在悬浮窗底部并语音朗读（相同文本不重复念）
  - `x` / `y`：目标位置归一化坐标，原点左上，0~1；可省略（只说话不画圈）
  - `action`：`tap` / `wait` / `done` 等，可省略
- 无新指令时返回上一条指令或 204；App 每 1.5 秒轮询一次

中转服务职责：存最新帧 → Muse 看图判断下一步 → 写入指令。
隐私：仅指引开启期间发送画面，点「停止」立即停发；不要在指引时打开敏感页面。

- build 5：悬浮窗改纯手动——禁止切 App 自动弹出和自动重试，只能点「打开悬浮窗」；有「关闭悬浮窗」按钮；停止广播（6 秒无新帧）或切回 App 自动关闭，手动关掉后不会自己再弹。

### 实时搜索（下一版计划，尚未实现）

屏幕指引页计划加「实时搜索」：单点模式点一次识别当前屏幕题目并搜索解析；
连续模式持续识别，文本变化才触发，最短间隔 5 秒、文本去重，有停止按钮。
复用回环帧通道的 OCR 结果（需扩展 OCR 语言为中英文），无服务器地址时明确提示、不假装搜索。
协议（与 /frame、/instruction 同一中转服务器，服务器端尚未搭建）：

- `POST /search`，JSON：`{"session":"...","mode":"once|continuous","text":"OCR全文","items":[{"text":"...","x":0.1,"y":0.2,"w":0.3,"h":0.05}]}`，可选 `Authorization: Bearer <token>`
- 返回 JSON：`{"answer":"解析文本","x":0.9,"y":0.08,"action":"tap"}`（坐标可选）
- 解析显示在悬浮窗/页面大字区并可中文语音朗读。

- build 10（1.2）：修画面渲染黑屏。build 9 真机实测回环传输已通
  （诊断「本机通道已收到画面 · OCR 2 条」）但预览与悬浮窗全黑。修复：
  合成图/占位图/指引图固定 1 倍缩放（此前默认屏幕 3 倍，帧变成
  2160 宽、单帧约 40MB，像素缓冲入队失败被静默吞掉）；PiP 帧改用
  CoreImage 渲染进像素缓冲并明确 sRGB、宽度兜底压到 720；指引页
  不再挂 PiP 画面层（与翻译页抢同一个层会导致两边黑）；翻译页预览
  改为 SwiftUI 直接显示合成图并与画面层小窗对照；新增渲染诊断
  （帧 KB、解码成功/失败及开头字节、原图/合成图尺寸、画面层送入
  帧数与状态）。广播扩展出图明确 BGRA8 + sRGB。悬浮窗纯手动逻辑不变。

- build 11（1.2）：修指引/翻译冲突 + 指引自测 + 消除套娃。
  真机反馈：翻译可用，但试完翻译再开指引悬浮窗黑屏刷新不出来；
  悬浮窗会被广播拍到自己、无限套娃。修复：
  1. 统一占用管理：PiPManager 增加 activeSource（翻译/指引），
     同一时间只有一个功能能往悬浮窗塞帧，另一个的帧丢弃；
     切换时清空画面层并立刻喂对应占位图。开翻译自动停指引。
     PiP 画面层宿主移到 App 根部右下角小窗，翻译/指引共用，
     切页不重新挂载（build 10 宿主只在翻译页是指引黑屏主因之一）。
     切回 App 自动关窗改为根部统一处理。广播画面超过 6 秒没更新
     时指引页显示等待图并提示重开广播，不拿旧帧冒充实时画面，
     重开广播后自动恢复、无需重启 App。
  2. 指引自测模式（默认）：不连服务器、不发送画面，本地画模拟
     设置页，红圈箭头依次指 Wi-Fi/蓝牙/通用/开始按钮，每步
     约 3 秒并中文语音朗读；界面与服务器模式明确区分。
     服务器协议 /frame /instruction /search 不变。
  3. 译文面板模式（翻译默认）：悬浮窗只显示中文译文列表
     （720×960 纯色底、英文小字对照、按屏幕上下排序），
     不回放截图，从根本上消除套娃；代价是译文不盖在英文
     原位置。保留「截图对照」模式可切换，界面中文说明取舍。
     公开 API 拿不到 PiP 窗口在屏幕上的位置，无法可靠遮罩
     套娃区域，故不用遮罩方案、不用私有 API。
  4. 悬浮窗大小：iOS PiP 由系统控制，用户双指捏合缩放、
     拖动移位、滑到边缘隐藏，App 不能任意拉边框改大小；
     译文面板 3:4 比例让缩放档位更实用，界面已加中文提示。

- build 12（1.2）：自动/一键恢复 + 系统词固定译法。
  真机反馈：偶发故障重开 App 才好；General 被译成「将军」。
  恢复路径：FrameHub 监听失败 2 秒后自动重试；翻译页轮询
  看门狗自动拉起通道；广播扩展发送卡死超过 3 秒自动断开
  重连；未译完的词画面停住时每 5 秒自动重试；翻译/指引页
  均有「画面不对？一键恢复」按钮（重置 PiP controller +
  画面层 + 本机通道，广播扩展自动重连，不用杀 App）。
  译法：新增 SystemGlossary 高频系统界面词固定译法表
  （General=通用、Accessibility=辅助功能、StandBy=待机显示、
  Wallpaper=墙纸等约 150 条），整行精确匹配优先，其余走
  Apple Translation 机器翻译；界面有中文说明。

- build 13（1.2）：复杂句翻译质量（本地版）。
  真机反馈：复杂英文逐行翻译太蹩脚——长句跨行被切碎分别译、
  语序全乱，套娃区域碎片也被 OCR 塞满悬浮窗。改进（新增
  TextBlocks.swift）：
  1. 段落合并：OCR 行按位置排序后过滤再合并。只合并正文式
     长行（词数≥4 或字符≥25、宽度够、字号相近、左边缘对齐、
     行距小），菜单列表短行保持逐行，系统词表命中不合并；
     段落最多 6 行/600 字符，行尾连字符正确拼接。合并后的
     整段送 Apple Translation，译文面板按段显示（中文段大字、
     英文段小字对照）；截图对照模式仍逐行贴标签。
  2. 碎片过滤：太短、纯符号数字、字母占比低、中文多于英文
     （套娃里译文标签被再识别）、完全重复的都丢掉；被更长
     一行包含且字号小一截的套娃子串片段丢掉（正文重复日期
     等字号正常的短尾行不误删）。
  3. 云端翻译接口预留：屏幕翻译页可填服务器地址+令牌，
     填了才走云端整段翻译，失败自动回退本机并中文提示；
     没填明确提示当前是本机翻译、复杂句质量有限。
     不假装已接入大模型——服务器端尚未搭建。

### POST /translate — 云端整段翻译（与 /frame /instruction /search 同一中转服务器）
- 请求头：`Content-Type: application/json`，可选 `Authorization: Bearer <令牌>`
- 请求体 JSON：`{"text":"整段英文","from":"en","to":"zh-Hans"}`
- 返回 200 + JSON：`{"translation":"整段中文译文"}`
- App 端超时 8 秒；失败/超时自动回退本机 Apple Translation，
  30 秒内不重复请求同一段。服务器地址建议用 https
  （http 仅本机/局域网地址能通，iOS ATS 限制）。
- 隐私：只有用户填了服务器地址后，识别出的文字段落才会发送；
  屏幕画面本身不因此发送（指引模式另算）。

<!-- build 13 首次 CI 因 macOS runner 容量未获取到机器而失败，此行用于重新触发编译，代码不变。 -->
