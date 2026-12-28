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
