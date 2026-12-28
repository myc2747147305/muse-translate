# 缪斯翻译（MuseTranslate）

为 Yucheng 写的原生 iOS 翻译 App，Swift / SwiftUI，自己写的代码，不依赖任何现成翻译 App。

## 功能

1. **屏幕图层实时翻译**
   - Broadcast Upload Extension（ReplayKit）读屏，节流 2fps、帧宽压到 720px（扩展内存上限约 50MB）
   - Vision OCR 识别屏幕英文，Apple Translation framework（iOS 18+）翻译成中文
   - 画中画（PiP）悬浮窗显示「截图 + 中文译文盖在英文原位置」，浮在其他 App 之上、不挡点击，可拖动、可滑到屏幕边缘隐藏
2. **语音翻译**：说中文（Speech 识别）→ 英文大字显示 → 英文朗读（可读给 Siri）+ 慢速朗读 + 复制
3. **记录**：中英文对照历史（SwiftData），可回放朗读、复制、删除、搜索
4. **反向翻译**：英文粘贴进来翻中文，可朗读中文
5. 界面全简体中文、大字体

## 工程结构

```
MuseTranslate/        主 App（SwiftUI）
BroadcastExtension/   广播上传扩展（读屏 + OCR）
Shared/               App 与扩展共享（App Group 文件传递帧与 OCR 结果）
project.yml           XcodeGen 工程定义（生成 .xcodeproj）
.github/workflows/    GitHub Actions：macos runner 编译未签名 IPA
```

- 主 App Bundle ID：`com.muse.translate`
- 扩展 Bundle ID：`com.muse.translate.broadcast`
- App Group：`group.com.muse.translate`
- 最低系统：iOS 18.0（Translation framework 需要）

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
4. 免费账号同时最多装 3 个自签 App；App Group 与广播扩展在自签下可用，
   若 SideStore 提示 App Group 冲突，把 `project.yml` 里的 App Group 改成
   `group.<你的AppleID前缀>.muse.translate` 后重新编译

## 首次使用

1. 打开 App，「说话翻译」页允许麦克风和语音识别权限
2. 首次翻译时系统可能提示下载中英文语言包，联网下载一次，之后可离线翻译
3. 「屏幕翻译」页：点广播按钮 → 选「缪斯屏幕翻译」→ 开始广播 → 打开悬浮窗 → 切到别的 App

## 已知限制

- **未在真机编译验证**：代码按 iOS 18 API 编写，首次 GitHub Actions 编译可能需要修小问题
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
