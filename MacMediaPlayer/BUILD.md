# Mac Media Player 构建与测试

产品目标使用 `prototypes/lgpl-packaging-proof` 已锁定并验证的 LGPL-only
通用 libmpv 动态闭包。先按该原型的 [`BUILD.md`](../prototypes/lgpl-packaging-proof/BUILD.md)
生成包含 `include/`、`lib/` 与 `notices/` 的通用目录，再把目录传给
`ENGINE_ROOT`。

## 测试

播放协调层与假引擎接缝：

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

真实 libmpv 契约与首帧渲染：

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project MacMediaPlayer/MacMediaPlayer.xcodeproj \
  -scheme MacMediaPlayer \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  test ENGINE_ROOT=/path/to/universal
```

## 通用签名归档

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project MacMediaPlayer/MacMediaPlayer.xcodeproj \
  -scheme MacMediaPlayer \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath /path/to/MacMediaPlayer.xcarchive \
  archive ENGINE_ROOT=/path/to/universal \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO
```

目标默认启用 App Sandbox、Hardened Runtime、library validation，以及
`com.apple.security.files.user-selected.read-only`。嵌入脚本会复制完整动态
依赖闭包及第三方声明，并使用与宿主相同的签名身份逐个签名 dylib。

当前锁定的 libmpv 闭包只提供 OpenGL 渲染后端，因此产品画布使用
`NSOpenGLView` 接入 render API。画布请求 OpenGL 3.2 Core，满足 libmpv 直接映射
VideoToolbox 帧所需的矩形纹理条件。播放器使用 `videotoolbox`，省去复制路径的
帧下载和再上传。视频硬解初始化失败仍由协调层发起一次软件解码重试。
AppKit 在主线程通知画布的实际像素尺寸。独立的串行队列负责绘制与换帧，
让文件选择面板打开和收起时视频仍能连续播放。绘制与字幕截图共用同一把上下文锁。
该平台 API 已弃用，但在迁移到经资格验证的
Metal/libplacebo 构建前，它是本切片与现有 LGPL 打包证明一致的静态装配路径。

## 离线内部 MVP 候选

候选构建必须从干净提交运行，并使用可用的 Apple 开发团队签名。默认入口会
从 `sources.lock` 下载并构建锁定的双架构引擎闭包：

```sh
DEVELOPMENT_TEAM=YOUR_TEAM_ID \
scripts/build-internal-candidate.sh
```

若要复用已经由同一流程构建且逐文件哈希相符的闭包，可额外传入
`ENGINE_ROOT=/path/to/universal`。单独生成闭包可运行
`scripts/build-locked-engine.sh /path/to/output`，产物位于输出目录的
`universal/`。

该入口验证源码、头文件、已验证动态闭包与许可材料的 SHA-256 锁、LGPL-only 功能
开关、安全权限和禁止项，
运行 SwiftPM 与 Xcode 全套契约测试，生成并启动通用 Release 归档。输出位于
`.build/internal-candidate/<commit>-<timestamp>/`，其中
`candidate-record.json` 绑定提交、构建身份、最低 macOS 版本和自动化结果，
`PHYSICAL-ACCEPTANCE.md` 从独立模板生成，并绑定当前候选身份及 #34 的逐场景
必需元数据；已完成候选的结果报告不会被当作下一候选的模板复用。自动化通过只表示
`AUTOMATED_PASS_PHYSICAL_PENDING`，不代表公开发布或 App Store 资格。
候选记录中的 mpv 与 FFmpeg 上游版本、来源和修订来自 `sources.lock`。
候选记录分别以 `build.coreAudioPatchSHA256`、`build.preciseSeekPatchSHA256`、
`build.mediaErrorsPatchSHA256` 与 `build.videoToolboxPrerollPatchSHA256`
绑定声道布局、定位、媒体错误和硬解预卷这四份本地补丁。
复用旧闭包前必须与当前运行时锁逐项比对。若指定 `LOCKED_ENGINE_SOURCE_CACHE`，
脚本也会查找其 `downloads/` 下的 Meson 与 Ninja 归档，校验不符时构建立即失败。
动态库输入锁在计算哈希前会移除代码签名，并清零链接器生成的 `LC_UUID` 与 Swift
模块时间戳符号；候选记录仍另外保存实际签名产物的闭包清单哈希，以绑定本次可执行
构建。

### 内部字幕帧记录

仅在隔离的验收容器中放置 `EnableInternalQualificationEvidence` 标记。启用后，
选择内嵌字幕会在画布重绘后读取 OpenGL 前缓冲区，按实际像素大小保存包含字幕的
PNG。画布上方的控制条和其他窗口不会进入图片。重启后继续使用空闲的文件编号。
只使用公开或生成的测试素材，验收完成后移除标记，截图保留在本机。

截图在后台保存，选轨操作无需等待。复核时将 `subtitle_frame_captured` 事件的
加载编号、播放位置和文件名与图片逐一对应。单调时间取自读取前缓冲区的时刻。
未确认换帧、读取位置延迟超过 50 毫秒或期间发生定位、切轨、换片时，本次取证失败。
布局检查使用暂停稳定帧。动态同步另需对照帧时间码和字幕的实际起止时间。
