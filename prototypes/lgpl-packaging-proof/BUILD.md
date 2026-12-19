# 可复现构建参数

本文记录本次实际使用的完整功能开关。`<ROOT>` 是隔离构建目录，`<SDK>`
来自 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun
--sdk macosx --show-sdk-path`，`<ARCH>` 依次为 `arm64`、`x86_64`。

所有 Meson 项目共用：

```text
--cross-file=<ROOT>/<ARCH>.cross
--prefix=<ROOT>/prefix/<ARCH>
--buildtype=release
--default-library=shared
--wrap-mode=nodownload
```

cross file 的编译器和内建参数为：

```text
c    = clang   -arch <ARCH> -isysroot <SDK>
cpp  = clang++ -arch <ARCH> -isysroot <SDK>
objc = clang   -arch <ARCH> -isysroot <SDK>
c_args/cpp_args/objc_args = -mmacosx-version-min=14.0
c_link_args/cpp_link_args/objc_link_args = -mmacosx-version-min=14.0
```

`x86_64` cross file 另设 `needs_exe_wrapper = true`，构建过程不运行
`x86_64` 目标程序，因此不要求 Rosetta。

## FFmpeg

配置前在锁定的 FFmpeg 源码根目录用 `git apply --index` 应用
[`ffmpeg-videotoolbox-preroll.patch`](ffmpeg-videotoolbox-preroll.patch)。
在内部 VideoToolbox 会话中，只有精确定位时明确标记可丢弃的 H.264 帧才使用
异步解码并省去图像输出。解码器仍处理参考帧。每批至多 16 个独立的压缩数据副本，
每个至多 1 MiB。较大的包沿用同步路径。普通输出帧返回前会等待异步任务完成并检查
回调错误。取消定位并销毁会话前也会等回调退出。

```text
configure
--prefix=<ROOT>/prefix/<ARCH>
--target-os=darwin
--arch=<ARCH>
--cc=clang -arch <ARCH>
--sysroot=<SDK>
--extra-cflags=-mmacosx-version-min=14.0
--extra-ldflags=-mmacosx-version-min=14.0
--disable-static
--enable-shared
--disable-gpl
--disable-nonfree
--disable-version3
--disable-autodetect
--disable-programs
--disable-doc
--disable-debug
--disable-network
--disable-x86asm
--enable-zlib
--enable-videotoolbox
--enable-audiotoolbox
```

`x86_64` 额外使用 `--enable-cross-compile`。构建后必须检查 `config.h`
中的 `CONFIG_GPL`、`CONFIG_NONFREE`、`CONFIG_VERSION3` 均为 `0`。

## 字幕与渲染依赖

```text
FreeType:
-Dzlib=disabled -Dbzip2=disabled -Dpng=disabled -Dbrotli=disabled
-Dharfbuzz=disabled -Dtests=disabled

FriBidi:
-Ddocs=false -Dbin=false -Dtests=false -Ddeprecated=false

HarfBuzz:
-Dglib=disabled -Dgobject=disabled -Dcairo=disabled -Dchafa=disabled
-Dicu=disabled -Dgraphite=disabled -Dgraphite2=disabled
-Dfreetype=enabled -Dgdi=disabled -Ddirectwrite=disabled
-Dcoretext=disabled -Dtests=disabled -Dintrospection=disabled
-Ddocs=disabled -Dutilities=disabled

libass:
-Dfontconfig=disabled -Dcoretext=enabled -Ddirectwrite=disabled
-Dlibunibreak=disabled -Dasm=disabled -Dtest=disabled
-Dcompare=disabled -Dprofile=disabled -Dfuzz=disabled -Dcheckasm=disabled

libplacebo:
-Dvulkan=disabled -Dopengl=enabled -Dgl-proc-addr=enabled
-Dd3d11=disabled -Dglslang=disabled -Dshaderc=disabled
-Dlcms=disabled -Ddovi=disabled -Dlibdovi=disabled
-Ddemos=false -Dtests=false -Dbench=false -Dfuzz=false
-Dunwind=disabled -Dxxhash=disabled
```

## mpv / libmpv

2026-12-16 起，构建脚本在检出 `sources.lock` 指定的 mpv v0.41.0 后，
在 mpv 源码根目录执行 `git apply --index` 应用同目录的
[`mpv-coreaudio-layout.patch`](mpv-coreaudio-layout.patch)。该补丁将
`AudioChannelLayout` 传给输入端的 `kAudioUnitProperty_AudioChannelLayout`。
原调用使用的 `kAudioOutputUnitProperty_ChannelMap` 需要声道编号数组，
在实测 macOS 27.2.1 上可能导致初始化失败。两种架构使用同一补丁。

手工构建时，两种架构还须在 Meson 配置前应用以下两个补丁，并保留下列功能开关。

- [`mpv-precise-seek.patch`](mpv-precise-seek.patch) 只为已完成硬解探测的
  H.264 视频标记定位预卷包。时间戳须可靠，同一视频轨道须已缓冲更晚的包，
  且当前包的结束时间距离目标超过 250 毫秒。最后一帧、目标附近的帧仍交给
  mpv 原有的选帧逻辑。复用缓存、软件回退及常规播放不继承丢弃标记。
- [`mpv-media-errors.patch`](mpv-media-errors.patch) 在没有可用输出时查询当前
  FFmpeg 构建能否解码声明的音视频轨道。未知编码和缺少解码器均提示不支持，
  空轨道索引仍提示损坏。封面轨道单独使用图片解码器，避免视频的硬解限制阻止
  JPEG 或 PNG 封面显示。对已声明段长的本地 Matroska 和 WebM，若段尾超出
  文件边界，打开阶段即报告损坏。未声明段长的文件仍可播放。

本次 `runtime-closure.sha256` 使用 Xcode 27.3（27C47）、macOS 27.3 SDK 生成，
最低系统仍为 14.0。换工具链时应先用旧补丁重建对照，按架构核对导出符号、动态依赖、
系统版本、头文件和许可材料，再核对新增补丁的影响。候选记录保存四份补丁各自的
SHA-256。重建须通过完整动态库哈希校验。

```text
-Dgpl=false -Dcplayer=false -Dlibmpv=true -Dbuild-date=false
-Dcdda=disabled -Dcplugins=disabled -Ddvbin=disabled -Ddvdnav=disabled
-Diconv=enabled -Djavascript=disabled -Djpeg=disabled -Dlcms2=disabled
-Dlibarchive=disabled -Dlibavdevice=disabled -Dlibbluray=disabled
-Dlua=disabled -Drubberband=disabled -Duchardet=disabled
-Dvapoursynth=disabled -Dx11-clipboard=disabled -Dzimg=disabled
-Dzlib=enabled
-Daudiounit=disabled -Davfoundation=disabled -Dcoreaudio=enabled
-Djack=disabled -Dpipewire=disabled -Dpulse=disabled -Dsndio=disabled
-Dcaca=disabled -Dcocoa=enabled -Dd3d11=disabled -Ddirect3d=disabled
-Ddmabuf-wayland=disabled -Degl=disabled -Dgbm=disabled
-Dgl=enabled -Dgl-cocoa=enabled -Dplain-gl=enabled
-Dshaderc=disabled -Dsixel=disabled -Dspirv-cross=disabled
-Dvdpau=disabled -Dvaapi=disabled -Dvulkan=disabled
-Dwayland=disabled -Dx11=disabled -Dxv=disabled
-Dcuda-hwaccel=disabled -Dcuda-interop=disabled
-Dd3d-hwaccel=disabled -Dd3d9-hwaccel=disabled
-Dios-gl=disabled -Dvideotoolbox-gl=enabled
-Dvideotoolbox-pl=disabled -Dmacos-cocoa-cb=disabled
-Dmacos-media-player=disabled -Dmacos-touchbar=disabled
-Dswift-build=enabled
-Dswift-flags=-target <ARCH>-apple-macos14.0
-Dhtml-build=disabled -Dmanpage-build=disabled -Dpdf-build=disabled
```

本次两侧配置最终都只启用：

```text
bsd-fstatfs cocoa coreaudio darwin ffmpeg gl gl-cocoa glob glob-posix
iconv libass libdl libplacebo mac-thread-name macos-10-15-4-features
macos-11-3-features macos-11-features macos-12-features posix posix-shm
swift vector videotoolbox-gl zlib
```

## 通用闭包与归档

每个第三方 dylib 分别执行：

```text
lipo -create <arm64-dylib> <x86_64-dylib> -output <universal-dylib>
install_name_tool -id @rpath/<name> <universal-dylib>
install_name_tool -change <old-absolute-dependency> @rpath/<dependency> \
  <universal-dylib>
```

必须对整个闭包运行 `otool -L`，确保没有 `<ROOT>` 绝对路径。Xcode 归档：

```text
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild \
  -project AppStoreProbe/AppStoreProbe.xcodeproj \
  -scheme AppStoreProbe \
  -configuration Release \
  -destination generic/platform=macOS \
  -archivePath <ROOT>/AppStoreProbe.xcarchive \
  archive \
  ENGINE_ROOT=<ROOT>/universal \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO
```

正式重跑不得使用 ad-hoc 或自签名身份。应让 Xcode 用真实 Apple 团队身份
对所有嵌套 dylib 与外层 App 同团队签名，然后检查：

```text
codesign --verify --deep --strict --verbose=4 <App>
codesign -dvvv <App>
codesign -d --entitlements :- <App>
otool -L <App>/Contents/MacOS/AppStoreProbe
xcodebuild -exportArchive ...
```
