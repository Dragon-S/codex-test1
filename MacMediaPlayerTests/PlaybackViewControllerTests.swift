import AppKit
import Testing
@testable import MacMediaPlayer

@MainActor
struct PlaybackViewControllerTests {
    @Test("主窗口首次布局保留播放画布和完整控制区")
    func launchKeepsPlaybackAreaVisible() throws {
        let window = try #require(NSApp.windows.first { $0.delegate is AppDelegate })
        let controller = try #require(window.contentViewController as? PlaybackViewController)
        window.layoutIfNeeded()

        let content = controller.view.bounds
        #expect(content.size == NSSize(width: 1_080, height: 680))
        #expect(window.titleVisibility == .hidden)
        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(!controller.isPlaylistVisible)
        #expect(controller.videoView.bounds.width == content.width)
        #expect(controller.videoView.bounds.height >= content.height * 0.75)
    }

    @Test("应用菜单提供标准打开与全屏快捷键")
    func applicationMenuProvidesStandardCommandShortcuts() throws {
        let menu = AppDelegate(localization: AppLocalization(
            languageIdentifier: "zh-Hans",
            locale: Locale(identifier: "zh_CN")
        )).makeMainMenu()
        let fileMenu = try #require(menu.item(withTitle: "文件")?.submenu)
        let openItem = try #require(fileMenu.item(withTitle: "打开…"))
        #expect(openItem.keyEquivalent == "o")
        #expect(semanticModifiers(openItem.keyEquivalentModifierMask) == .command)

        let viewMenu = try #require(menu.item(withTitle: "显示")?.submenu)
        let fullScreenItem = try #require(viewMenu.item(withTitle: "进入全屏"))
        #expect(fullScreenItem.keyEquivalent == "f")
        #expect(semanticModifiers(fullScreenItem.keyEquivalentModifierMask) == [.control, .command])

        let englishMenu = AppDelegate(localization: AppLocalization(
            languageIdentifier: "en",
            locale: Locale(identifier: "en_US")
        )).makeMainMenu()
        let englishFileMenu = try #require(englishMenu.item(withTitle: "File")?.submenu)
        #expect(englishFileMenu.item(withTitle: "Open…")?.keyEquivalent == "o")
        let englishViewMenu = try #require(englishMenu.item(withTitle: "View")?.submenu)
        #expect(englishViewMenu.item(withTitle: "Enter Full Screen")?.keyEquivalent == "f")
    }

    @Test("根播放区域可接收焦点并显示焦点环")
    func playbackAreaHasVisibleKeyboardFocus() {
        let controller = makeController()
        controller.loadViewIfNeeded()

        #expect(controller.view.acceptsFirstResponder)
        #expect(controller.view.focusRingType == .exterior)
    }

    @Test("视频画布以当前媒体播放区域暴露给 VoiceOver")
    func playbackCanvasExposesMediaAreaSemantics() {
        let controller = makeController()
        controller.loadViewIfNeeded()

        #expect(controller.videoView.isAccessibilityElement())
        #expect(controller.videoView.accessibilityRole() == .group)
        #expect(controller.videoView.accessibilityLabel() == "当前媒体播放区域")

        let englishController = makeController(localization: AppLocalization(
            languageIdentifier: "en",
            locale: Locale(identifier: "en_US")
        ))
        englishController.loadViewIfNeeded()
        #expect(englishController.videoView.accessibilityLabel() == "Current media playback area")
        #expect(englishController.view.accessibilityLabel() == "Player")
    }

    @Test("音频标题栏去掉重复的文件名，画布仍提供原名，切回视频后恢复标题")
    func audioHeaderPreservesAccessibleFileName() async throws {
        let engine = LayoutFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let controller = makeController(coordinator: coordinator)
        controller.loadViewIfNeeded()
        func headerContains(_ text: String) -> Bool {
            controller.view.subviews.compactMap { $0 as? NSTextField }
                .contains { !$0.isHidden && $0.stringValue == text }
        }

        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/清晨.wav")))
        await engine.sendPresentation(kind: .audio)
        for _ in 0..<100 where !headerContains("本地音频") {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(headerContains("本地音频"))
        #expect(!headerContains("清晨.wav"))
        #expect(controller.videoView.accessibilityValue() as? String == "清晨.wav")

        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/山湖.mov")))
        await engine.sendPresentation(kind: .video)
        for _ in 0..<100 where !headerContains("山湖.mov") {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(headerContains("山湖.mov"))
        #expect(controller.videoView.accessibilityValue() as? String == "山湖.mov")
    }

    @Test("当前条目、播放状态与静音变化通过播放器元素通知 VoiceOver")
    func criticalPlaybackChangesUpdateAccessibleAnnouncement() async throws {
        let engine = LayoutFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let controller = makeController(coordinator: coordinator)
        controller.loadViewIfNeeded()

        #expect(controller.view.isAccessibilityElement())
        #expect(controller.view.accessibilityRole() == .group)
        #expect(controller.view.accessibilityLabel() == "播放器")

        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/夜航.mp4")))
        try await expectAccessibilityAnnouncement(
            "当前条目：夜航.mp4，第 1 项，共 1 项",
            from: controller
        )
        #expect(controller.videoView.accessibilityValue() as? String == "夜航.mp4")

        await engine.sendState(.playing)
        try await expectAccessibilityAnnouncement("正在播放", from: controller)

        await coordinator.setMuted(true)
        try await expectAccessibilityAnnouncement("已静音", from: controller)

        await engine.sendState(.paused)
        try await expectAccessibilityAnnouncement("已暂停", from: controller)
    }

    @Test("外挂字幕损坏时以界面语言向旁白说明文件名和播放状态", arguments: ["zh-Hans", "en"])
    func damagedSubtitleAnnouncesRecovery(_ language: String) async throws {
        let localization = AppLocalization(
            languageIdentifier: language,
            locale: Locale(identifier: language)
        )
        let coordinator = PlaybackCoordinator(engine: LayoutFakePlaybackEngine())
        let controller = makeController(coordinator: coordinator, localization: localization)
        controller.loadViewIfNeeded()
        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/clip.mp4")))

        await coordinator.selectExternalSubtitle(
            LocalExternalSubtitle(url: URL(fileURLWithPath: "/tmp/private/broken.srt"))
        )

        try await expectAccessibilityAnnouncement(
            localization.format("subtitle.externalDamaged", "broken.srt"),
            from: controller
        )
    }

    @Test("重复媒体条目切换时 VoiceOver 仍可分辨当前位置")
    func duplicateMediaChangesExposeCurrentEntryPosition() async throws {
        let engine = LayoutFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let controller = makeController(coordinator: coordinator)
        controller.loadViewIfNeeded()
        let media = LocalMedia(url: URL(fileURLWithPath: "/tmp/重复.mp4"))

        await coordinator.open([media, media])
        try await expectAccessibilityAnnouncement(
            "当前条目：重复.mp4，第 1 项，共 2 项",
            from: controller
        )

        await coordinator.next()

        try await expectAccessibilityAnnouncement(
            "当前条目：重复.mp4，第 2 项，共 2 项",
            from: controller
        )
    }

    @Test("文件缺失与持久化失败会请求 VoiceOver 播报")
    func recoveryBlockingChangesUpdateAccessibleAnnouncement() async throws {
        let missingReference = PersistentLocalMediaReference(
            id: LocalMediaReferenceID(),
            bookmark: Data("bookmark".utf8),
            lastKnownPath: "/tmp/失联.mp4",
            availability: .missing
        )
        let missingEntry = PlaylistEntry(media: missingReference)
        let playlist = Playlist(name: "待看", entries: [missingEntry])
        let coordinator = PlaybackCoordinator(
            engine: LayoutFakePlaybackEngine(),
            playlistStore: InMemoryPlaylistStore(library: PlaylistLibrary(playlists: [playlist]))
        )
        let controller = makeController(coordinator: coordinator)
        controller.loadViewIfNeeded()
        try await coordinator.restorePersistentState()

        try await coordinator.playEntry(missingEntry.id, in: playlist.id)

        try await expectAccessibilityAnnouncement("文件缺失：失联.mp4", from: controller)

        let unavailableCoordinator = PlaybackCoordinator(
            engine: LayoutFakePlaybackEngine(),
            playlistStore: UnavailablePlaylistStore(message: "持久化离线")
        )
        let unavailableController = makeController(coordinator: unavailableCoordinator)
        unavailableController.loadViewIfNeeded()
        _ = try? await unavailableCoordinator.createPlaylist(named: "失败")

        try await expectAccessibilityAnnouncement("存储失败：持久化离线", from: unavailableController)
    }

    @Test("收起列表时底栏仍显示缺失数量或保存失败，全屏下也会唤回控制", arguments: [false, true])
    func blockingNoticeRemainsVisibleWithCollapsedSidebar(storageFailure: Bool) async throws {
        let entry = PlaylistEntry(media: PersistentLocalMediaReference(
            id: LocalMediaReferenceID(), bookmark: Data([1]), lastKnownPath: "/tmp/正常.mp4"
        ))
        let missing = PlaylistEntry(media: PersistentLocalMediaReference(
            id: LocalMediaReferenceID(), bookmark: Data([2]), lastKnownPath: "/tmp/缺失.mp4", availability: .missing
        ))
        let playlist = Playlist(name: "检查提示", entries: [entry, missing], currentEntryID: entry.id)
        let store: any PlaylistStore = storageFailure ? UnavailablePlaylistStore(message: "持久化离线")
            : InMemoryPlaylistStore(library: PlaylistLibrary(playlists: [playlist], activePlaylistID: playlist.id))
        let coordinator = PlaybackCoordinator(engine: LayoutFakePlaybackEngine(), playlistStore: store)
        if !storageFailure { try await coordinator.restorePersistentState() }
        let controller = makeController(coordinator: coordinator)
        let size = NSSize(width: 720, height: 460)
        let window = host(controller, size: size)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let controls = try #require(controller.view.subviews.first { $0.accessibilityIdentifier() == "player.controls" })
        controller.setFullScreenMode(true)
        try await Task.sleep(for: .milliseconds(60))
        layout(controller, in: window, size: size)
        let ordinaryHeight = controls.frame.height
        #expect(controller.handleEscapeKey() == .dismissedControls)
        #expect(controls.isHidden)
        if storageFailure {
            await coordinator.setPlayerVolume(0.5)
        } else {
            await coordinator.next()
        }
        let message = storageFailure ? "存储失败：持久化离线" : "没有可播放条目；已跳过 1 个文件缺失条目"
        try await expectAccessibilityAnnouncement(message, from: controller)
        for _ in 0..<50 where controls.isHidden || controls.frame.height <= ordinaryHeight {
            try await Task.sleep(for: .milliseconds(10))
            layout(controller, in: window, size: size)
        }
        #expect(!controller.isPlaylistVisible)
        #expect(!controls.isHidden && controls.frame.height > ordinaryHeight)
        #expect(controller.view.bounds.contains(controls.frame))
    }

    @Test("核心播放键只匹配规定按键与修饰组合")
    func matchesCorePlaybackShortcutsExactly() throws {
        #expect(PlaybackKeyboardShortcut(event: try keyEvent(keyCode: 49, characters: " ")) == .togglePlayback)
        #expect(PlaybackKeyboardShortcut(event: try keyEvent(keyCode: 123, characters: "")) == .skipBackward)
        #expect(PlaybackKeyboardShortcut(event: try keyEvent(keyCode: 124, characters: "")) == .skipForward)
        #expect(PlaybackKeyboardShortcut(event: try keyEvent(keyCode: 126, characters: "")) == .increasePlayerVolume)
        #expect(PlaybackKeyboardShortcut(event: try keyEvent(keyCode: 125, characters: "")) == .decreasePlayerVolume)
        #expect(PlaybackKeyboardShortcut(event: try keyEvent(keyCode: 35, characters: "p")) == .togglePlaylist)
        #expect(PlaybackKeyboardShortcut(event: try keyEvent(
            keyCode: 3,
            characters: "f",
            modifiers: [.control, .command]
        )) == .toggleFullScreen)
        #expect(PlaybackKeyboardShortcut(event: try keyEvent(
            keyCode: 31,
            characters: "o",
            modifiers: .command
        )) == .openMedia)

        #expect(PlaybackKeyboardShortcut(event: try keyEvent(
            keyCode: 49,
            characters: " ",
            modifiers: .option
        )) == nil)
        #expect(PlaybackKeyboardShortcut(event: try keyEvent(
            keyCode: 35,
            characters: "p",
            modifiers: .command
        )) == nil)
        #expect(PlaybackKeyboardShortcut(event: try keyEvent(keyCode: 31, characters: "o")) == nil)
    }

    @Test("键盘命令驱动播放接缝并保留局部 Playlist 与打开操作")
    func performsKeyboardCommandsThroughPublicActions() async {
        let engine = LayoutFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        var openCount = 0
        let controller = makeController(
            coordinator: coordinator,
            openMedia: { openCount += 1 }
        )
        controller.loadViewIfNeeded()
        let media = LocalMedia(url: URL(fileURLWithPath: "/tmp/keyboard.mp4"))
        await coordinator.open(media)

        await controller.performKeyboardShortcut(.togglePlayback)
        await controller.performKeyboardShortcut(.skipForward)
        await controller.performKeyboardShortcut(.decreasePlayerVolume)
        await controller.performKeyboardShortcut(.togglePlaylist)
        await controller.performKeyboardShortcut(.openMedia)

        let commands = await engine.commands
        #expect(commands.contains(.load(media)))
        #expect(commands.contains(.play))
        #expect(commands.contains(.seek(10)))
        #expect(commands.contains(.setPlayerVolume(0.95)))
        #expect(controller.isPlaylistVisible)
        #expect(openCount == 1)
    }

    @Test("文本输入优先消费 Space 而不触发全局播放")
    func textInputTakesPrecedenceOverGlobalPlaybackShortcut() async throws {
        let engine = LayoutFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let controller = makeController(coordinator: coordinator)
        let window = host(controller, size: NSSize(width: 800, height: 500))
        let textField = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        controller.view.addSubview(textField)
        window.makeKeyAndOrderFront(nil)
        #expect(window.makeFirstResponder(textField))

        let event = try keyEvent(
            keyCode: 49,
            characters: " ",
            windowNumber: window.windowNumber
        )
        #expect(!window.performKeyEquivalent(with: event))
        window.sendEvent(event)

        #expect(textField.stringValue == " ")
        #expect(await engine.commands.isEmpty)
        window.orderOut(nil)
    }

    @Test("不相关的子视图吞掉 keyDown 前窗口仍执行全局播放快捷键")
    func windowHandlesGlobalShortcutBeforeUnrelatedChildView() async throws {
        let engine = LayoutFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let controller = makeController(coordinator: coordinator)
        let window = host(controller, size: NSSize(width: 800, height: 500))
        let child = ShortcutSwallowingView(frame: NSRect(x: 20, y: 20, width: 100, height: 100))
        controller.view.addSubview(child)
        #expect(window.makeFirstResponder(child))
        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/global.mp4")))

        #expect(window.performKeyEquivalent(with: try keyEvent(
            keyCode: 49,
            characters: " ",
            windowNumber: window.windowNumber
        )))
        for _ in 0..<100 where !(await engine.commands.contains(.play)) {
            await Task.yield()
        }

        #expect(await engine.commands.contains(.play))
    }

    @Test("Button 的 Space 局部语义优先于全局播放")
    func buttonSpaceTakesPrecedenceOverGlobalPlaybackShortcut() throws {
        let controller = makeController()
        let window = host(controller, size: NSSize(width: 800, height: 500))
        let button = NSButton(title: "局部操作", target: nil, action: nil)
        controller.view.addSubview(button)
        #expect(window.makeFirstResponder(button))

        #expect(!window.performKeyEquivalent(with: try keyEvent(
            keyCode: 49,
            characters: " ",
            windowNumber: window.windowNumber
        )))
    }

    @Test("普通窗口收起 Playlist 后画布恢复完整宽度")
    func collapsingPlaylistRestoresCanvasWidth() {
        let controller = makeController()
        let size = NSSize(width: 1_000, height: 700)
        let window = host(controller, size: size)
        controller.setPlaylistVisible(true)
        layout(controller, in: window, size: size)
        #expect(!controller.isCanvasUsingFullWidth)

        controller.setPlaylistVisible(false)
        layout(controller, in: window, size: size)

        #expect(controller.isCanvasUsingFullWidth)
        #expect(!controller.isPlaylistVisible)
        #expect(window.contentView === controller.view)
    }

    @Test("中英文小窗口展开侧栏时没有画面被遮挡，底栏仍然可用")
    func compactWindowKeepsMediaAndPlaylistVisible() async throws {
        for language in ["en", "zh-Hans"] {
            let playlist = Playlist(name: "Interface Layout", entries: [])
            let coordinator = PlaybackCoordinator(
                engine: LayoutFakePlaybackEngine(),
                playlistStore: InMemoryPlaylistStore(library: PlaylistLibrary(playlists: [playlist]))
            )
            try await coordinator.restorePersistentState()
            coordinator.browsePlaylist(playlist.id)
            let controller = makeController(coordinator: coordinator, localization: AppLocalization(languageIdentifier: language))
            let size = NSSize(width: 720, height: 460)
            let window = host(controller, size: size)
            controller.setPlaylistVisible(true)
            layout(controller, in: window, size: size)
            let sidebar = try #require(controller.view.subviews.first {
                $0.accessibilityLabel() == (language == "en" ? "Playlist sidebar" : "播放列表侧栏")
            })
            #expect(sidebar.frame.width <= size.width * 0.37)
            #expect(sidebar.fittingSize.width <= sidebar.frame.width)
            #expect(controller.videoView.frame.width >= 456)
            #expect(controller.videoView.frame.maxX == sidebar.frame.minX)
            #expect(sidebar.frame.height >= 260)
            let controls = try #require(controller.view.subviews.first { $0.accessibilityIdentifier() == "player.controls" })
            #expect(!controls.isHidden)
            #expect(controls.frame.width == size.width)
            #expect(!controls.frame.intersects(sidebar.frame))
            #expect(!controls.frame.intersects(controller.videoView.frame))
        }
    }

    @Test("原生窗口反复跨过双栏宽度时底栏不吞掉画面，侧栏不会盖住恢复操作")
    func resizingWithSidebarPreservesRecoveryArea() async throws {
        let engine = LayoutFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let controller = makeController(coordinator: coordinator)
        let window = PlaybackWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_080, height: 680),
            styleMask: [.titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        window.contentMinSize = NSSize(width: 720, height: 460)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let controls = try #require(controller.view.subviews.first { $0.accessibilityIdentifier() == "player.controls" })
        let sidebar = try #require(controller.view.subviews.first { $0.accessibilityLabel() == "播放列表侧栏" })
        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/不支持的文件.mp4")))
        await engine.sendState(.failed(.unsupported))
        for width in [720, 1_080, 899, 900, 720] {
            window.setContentSize(NSSize(width: width, height: 460))
            controller.setPlaylistVisible(true)
            try await Task.sleep(for: .milliseconds(75))
            window.layoutIfNeeded()
            #expect(controls.frame.height < 115)
            #expect(controller.videoView.frame.height >= 300)
            #expect(sidebar.frame.height >= 290)
            #expect(!controls.frame.intersects(sidebar.frame))
            let stage = try #require(controller.view.subviews.first { $0.accessibilityIdentifier() == "player.stage" })
            #expect(!stage.frame.intersects(sidebar.frame))
            #expect(controller.videoView.frame.maxX == sidebar.frame.minX)
            controller.setPlaylistVisible(false)
            window.layoutIfNeeded()
            #expect(stage.frame.width == controller.view.bounds.width)
        }
    }

    @Test("缩小窗口后选中的长标题和状态仍在播放列表的可见范围内")
    func resizingKeepsSelectedRowVisible() async throws {
        let entries = (1...8).map { index in
            PlaylistEntry(media: PersistentLocalMediaReference(
                id: LocalMediaReferenceID(),
                bookmark: Data("entry-\(index)".utf8),
                lastKnownPath: index == 3 ? "/tmp/秋日沿途 · 第二天的海岸公路与落日_含环境原声_剪辑第三版.mov" : "/tmp/第\(index)首.mp4"
            ))
        }
        let playlist = Playlist(name: "窗口测试", entries: entries, currentEntryID: entries[0].id)
        let coordinator = PlaybackCoordinator(
            engine: LayoutFakePlaybackEngine(),
            playlistStore: InMemoryPlaylistStore(library: PlaylistLibrary(
                playlists: [playlist], activePlaylistID: playlist.id
            ))
        )
        let controller = makeController(coordinator: coordinator)
        let large = NSSize(width: 1080, height: 680)
        let window = host(controller, size: large)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await coordinator.restorePersistentState()
        controller.setPlaylistVisible(true)
        layout(controller, in: window, size: large)
        let sidebar = try #require(controller.view.subviews.first { $0.accessibilityLabel() == "播放列表侧栏" })
        func entryTable() -> NSTableView? {
            viewDescendants(of: sidebar).compactMap { $0 as? NSTableView }.first { $0.numberOfRows == entries.count }
        }
        for _ in 0..<50 where entryTable() == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let table = try #require(entryTable())
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        try await Task.sleep(for: .milliseconds(100))
        try #require(table.visibleRect.contains(table.rect(ofRow: 2)))
        let originalHeight = table.visibleRect.height
        layout(controller, in: window, size: NSSize(width: 720, height: 460))
        for _ in 0..<40 where table.visibleRect.height >= originalHeight || !table.visibleRect.contains(table.rect(ofRow: 2)) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(table.selectedRow == 2)
        let visible = table.visibleRect
        let selected = table.rect(ofRow: 2)
        #expect(visible.height < originalHeight)
        #expect(visible.contains(selected), "可见范围 \(visible)，选中行 \(selected)")
        #expect(coordinator.displayedEntryID == entries[0].id)
    }

    @Test("重启恢复后 Playlist 条目列表保留至少一行可见高度")
    func restoredPlaylistEntryListKeepsVisibleHeight() async throws {
        let entry = PlaylistEntry(media: PersistentLocalMediaReference(
            id: LocalMediaReferenceID(),
            bookmark: Data("restored-bookmark".utf8),
            lastKnownPath: "/tmp/restored-after-restart.mp4"
        ))
        let playlist = Playlist(
            name: "重启恢复",
            entries: [entry],
            currentEntryID: entry.id
        )
        let coordinator = PlaybackCoordinator(
            engine: LayoutFakePlaybackEngine(),
            playlistStore: InMemoryPlaylistStore(library: PlaylistLibrary(
                playlists: [playlist],
                activePlaylistID: playlist.id
            ))
        )
        let controller = makeController(coordinator: coordinator)
        let size = NSSize(width: 640, height: 400)
        let window = host(controller, size: size)
        layout(controller, in: window, size: size)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        #expect(window.isVisible)
        try await coordinator.restorePersistentState()
        controller.setPlaylistVisible(true)
        layout(controller, in: window, size: size)
        let sidebar = try #require(controller.view.subviews.first {
            $0.accessibilityLabel() == "播放列表侧栏"
        })
        let windowContentView = try #require(window.contentView)
        let minimumVisibleEntryListHeight: CGFloat = 40

        var entryList: NSScrollView?
        var visibleEntryListHeight: CGFloat = 0
        for _ in 0..<100 where visibleEntryListHeight < minimumVisibleEntryListHeight {
            sidebar.layoutSubtreeIfNeeded()
            entryList = viewDescendants(of: sidebar)
                .compactMap { $0 as? NSScrollView }
                .first(where: \.hasVerticalScroller)
            if let entryList {
                let visibleListRect = entryList.convert(entryList.visibleRect, to: windowContentView)
                    .intersection(windowContentView.bounds)
                visibleEntryListHeight = visibleListRect.height
            }
            if visibleEntryListHeight < minimumVisibleEntryListHeight {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        _ = try #require(entryList)

        #expect(visibleEntryListHeight >= minimumVisibleEntryListHeight)
    }

    @Test("打开 Playlist 侧栏时焦点进入侧栏，关闭时返回触发按钮")
    func playlistSidebarMovesFocusInAndBack() throws {
        let controller = makeController()
        let window = host(controller, size: NSSize(width: 1_000, height: 700))
        controller.setPlaylistVisible(false)
        let toggleButton = try #require(controller.view.subviews
            .compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "显示播放列表" })
        #expect(toggleButton.accessibilityLabel() == "显示播放列表")
        #expect(toggleButton.accessibilityValue() as? String == "已折叠")
        #expect(window.makeFirstResponder(toggleButton))

        controller.setPlaylistVisible(true)

        #expect(toggleButton.accessibilityLabel() == "隐藏播放列表")
        #expect(toggleButton.accessibilityValue() as? String == "已展开")

        let sidebar = try #require(controller.view.subviews.first {
            $0.accessibilityLabel() == "播放列表侧栏"
        })
        #expect(sidebar.isAccessibilityElement())
        #expect(sidebar.accessibilityRole() == .group)
        #expect(window.firstResponder === sidebar)

        controller.setPlaylistVisible(false)

        #expect(window.firstResponder === toggleButton)
    }

    @Test("在画面按 P 查看列表后，收起时仍可直接用空格和方向键")
    func playlistShortcutReturnsToPlaybackArea() async throws {
        let controller = makeController()
        let window = host(controller, size: NSSize(width: 1_000, height: 700))
        let space = try keyEvent(keyCode: 49, characters: " ", windowNumber: window.windowNumber)
        let right = try keyEvent(keyCode: 124, characters: "", windowNumber: window.windowNumber)
        #expect(window.makeFirstResponder(controller.view))
        await controller.performKeyboardShortcut(.togglePlaylist)
        #expect(controller.isPlaylistVisible)
        #expect(controller.handleEscapeKey() == .dismissedPlaylist)
        #expect(window.firstResponder === controller.view)
        #expect(window.performKeyEquivalent(with: right))
        await controller.performKeyboardShortcut(.togglePlaylist)
        await controller.performKeyboardShortcut(.togglePlaylist)
        #expect(window.firstResponder === controller.view)
        #expect(window.performKeyEquivalent(with: space))

        let toggle = try #require(controller.view.subviews.first { $0.accessibilityLabel() == "显示播放列表" })
        #expect(window.makeFirstResponder(toggle))
        controller.setPlaylistVisible(true)
        #expect(window.makeFirstResponder(controller.view))
        await controller.performKeyboardShortcut(.togglePlaylist)
        #expect(window.firstResponder === toggle)
    }

    @Test("关闭重定位面板后焦点返回原触发控件")
    func relocationPanelReturnsFocusToTrigger() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let trigger = NSButton(title: "重新定位…", target: nil, action: nil)
        let panelControl = NSTextField(string: "面板内容")
        window.contentView?.addSubview(trigger)
        window.contentView?.addSubview(panelControl)
        #expect(window.makeFirstResponder(trigger))
        let focusReturn = WindowAccessibilityFocusReturn(window: window)
        #expect(window.makeFirstResponder(panelControl))

        #expect(focusReturn.restore())

        #expect(window.firstResponder === trigger)
    }

    @Test("重定位面板优先返回捕获的 VoiceOver 焦点")
    func relocationPanelPrefersCapturedAccessibilityFocus() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let voiceOverTrigger = NSButton(title: "重新定位外部字幕…", target: nil, action: nil)
        let keyboardFocus = NSTextField(string: "键盘焦点")
        let panelControl = NSTextField(string: "面板内容")
        window.contentView?.addSubview(voiceOverTrigger)
        window.contentView?.addSubview(keyboardFocus)
        window.contentView?.addSubview(panelControl)
        #expect(window.makeFirstResponder(keyboardFocus))
        let focusReturn = WindowAccessibilityFocusReturn(
            window: window,
            accessibilityFocusedElement: voiceOverTrigger
        )
        #expect(window.makeFirstResponder(panelControl))

        #expect(focusReturn.restore())
        #expect(window.firstResponder === voiceOverTrigger)
    }

    @Test("触发控件失效时不声称焦点已恢复")
    func focusReturnReportsFailedRestoration() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let trigger = ConditionalFirstResponderView(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        let panelControl = NSTextField(string: "面板内容")
        window.contentView?.addSubview(trigger)
        window.contentView?.addSubview(panelControl)
        #expect(window.makeFirstResponder(trigger))
        let focusReturn = WindowAccessibilityFocusReturn(window: window)
        #expect(window.makeFirstResponder(panelControl))
        trigger.allowsFirstResponder = false

        #expect(!focusReturn.restore())
        #expect(window.firstResponder !== trigger)
    }

    @Test("全屏按钮按实际窗口状态给出可执行操作", arguments: ["zh-Hans", "en"])
    func fullScreenControlAnnouncesNextAction(_ language: String) throws {
        let controller = makeController(localization: AppLocalization(languageIdentifier: language))
        controller.loadViewIfNeeded()
        let enter = language == "en" ? "Enter Full Screen" : "进入全屏"
        let exit = language == "en" ? "Exit Full Screen" : "退出全屏"
        let toggle = try #require(controller.view.subviews.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == enter })
        controller.setFullScreenMode(true)
        #expect(toggle.accessibilityLabel() == exit)
        #expect(toggle.toolTip == exit)
        controller.setFullScreenMode(false)
        #expect(toggle.accessibilityLabel() == enter)
    }

    @Test("全屏 Playlist 以覆盖层显示且不改变画布尺寸")
    func fullscreenPlaylistOverlaysCanvasWithoutResizingIt() {
        let controller = makeController()
        let size = NSSize(width: 1_200, height: 800)
        let window = host(controller, size: size)
        controller.setFullScreenMode(true)
        controller.setPlaylistVisible(false)
        layout(controller, in: window, size: size)
        let canvasFrameWithoutPlaylist = controller.videoView.frame

        controller.setPlaylistVisible(true)
        layout(controller, in: window, size: size)

        #expect(controller.videoView.frame == canvasFrameWithoutPlaylist)
        #expect(controller.videoView.frame == controller.view.bounds)
        _ = window
    }

    @Test("普通窗口 Esc 收起侧栏并保留底栏，编辑名称期间让文本框先处理")
    func escapeClosesWindowedSidebarWithoutHidingControls() throws {
        let controller = makeController()
        let window = host(controller, size: NSSize(width: 720, height: 460))
        let escape = try keyEvent(keyCode: 53, characters: "\u{1b}", windowNumber: window.windowNumber)
        controller.setPlaylistVisible(true)
        #expect(!controller.handleKeyboardEquivalent(escape, firstResponder: NSTextField()))
        #expect(controller.isPlaylistVisible)
        #expect(window.performKeyEquivalent(with: escape))
        #expect(!controller.isPlaylistVisible)
        #expect(controller.isControlsVisible)
        #expect(controller.handleEscapeKey() == .ignored)
    }

    @Test("全屏 Esc 依次关闭 Playlist 与控制器后才退出全屏")
    func escapeDismissesOverlaysBeforeExitingFullscreen() {
        let controller = makeController()
        controller.loadViewIfNeeded()
        controller.setFullScreenMode(true)
        controller.setPlaylistVisible(true)

        #expect(controller.handleEscapeKey() == .dismissedPlaylist)
        #expect(!controller.isPlaylistVisible)
        #expect(controller.isControlsVisible)

        #expect(controller.handleEscapeKey() == .dismissedControls)
        #expect(!controller.isControlsVisible)

        controller.handlePointerActivity()
        #expect(controller.isControlsVisible)
        _ = controller.handleEscapeKey()
        #expect(controller.handleEscapeKey() == .exitFullScreen)
    }

    @Test("全屏控制区隐藏时焦点迁回可见播放区域")
    func hidingFullscreenControlsMovesFocusToPlaybackArea() throws {
        let controller = makeController()
        let window = host(controller, size: NSSize(width: 1_000, height: 700))
        controller.setFullScreenMode(true)
        controller.setPlaylistVisible(false)
        let playlistToggle = try #require(controller.view.subviews
            .compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "显示播放列表" })
        #expect(window.makeFirstResponder(playlistToggle))

        #expect(controller.handleEscapeKey() == .dismissedControls)

        #expect(window.firstResponder === controller.view)
        #expect(controller.view.focusRingType == .exterior)
    }

    @Test("生产偏好监听工作区的显示辅助功能通知")
    func displayPreferencesObserveWorkspaceAccessibilityChanges() {
        let displayOptions = MutableDisplayOptions()
        let displayPreferences = DisplayAccessibilityPreferences(
            reduceMotionProvider: { displayOptions.shouldReduceMotion }
        )
        #expect(!displayPreferences.isReduceMotionEnabled)

        displayOptions.shouldReduceMotion = true
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared
        )

        #expect(displayPreferences.isReduceMotionEnabled)
    }

    @Test("运行中切换外观与减弱动态效果会保留播放上下文和焦点")
    func displayPreferenceChangesPreservePlaybackContextAndFocus() async throws {
        let displayOptions = MutableDisplayOptions()
        let notifications = NotificationCenter()
        let displayPreferences = DisplayAccessibilityPreferences(
            notificationCenter: notifications,
            reduceMotionProvider: { displayOptions.shouldReduceMotion }
        )
        let engine = LayoutFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let controller = makeController(
            coordinator: coordinator,
            displayPreferences: displayPreferences
        )
        let window = host(controller, size: NSSize(width: 1_000, height: 700))
        window.appearance = NSAppearance(named: .aqua)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua)
        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/appearance.mp4")))
        await engine.sendState(.playing)
        await engine.sendTimeline(position: 42, duration: 120)
        try await expectPlaybackContext(
            state: .playing,
            position: 42,
            coordinator: coordinator
        )
        controller.setPlaylistVisible(false)
        #expect(window.makeFirstResponder(controller.view))
        let commandsBeforeChanges = await engine.commands

        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)

        displayOptions.shouldReduceMotion = true
        notifications.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)

        #expect(controller.isReduceMotionEnabled)
        #expect(coordinator.state == .playing)
        #expect(coordinator.position == 42)
        #expect(!controller.isPlaylistVisible)
        #expect(window.firstResponder === controller.view)
        #expect(await engine.commands == commandsBeforeChanges)
        #expect(controller.videoView.appearance == nil)
    }

    @Test("启动时列表收起，普通窗口底栏不遮挡画面，全屏改为浮动")
    func approvedLayoutKeepsCanvasClearAndControlsReachable() throws {
        let controller = makeController()
        let size = NSSize(width: 1_080, height: 680)
        let window = host(controller, size: size)
        layout(controller, in: window, size: size)
        let controls = try #require(controller.view.subviews.first { $0.accessibilityIdentifier() == "player.controls" })
        #expect(!controller.isPlaylistVisible)
        #expect(controller.isCanvasUsingFullWidth)
        #expect(!controls.frame.intersects(controller.videoView.frame))
        #expect(controls.frame.width == size.width)
        #expect(controls.frame.height < 130)

        controller.setFullScreenMode(true)
        layout(controller, in: window, size: size)
        #expect(controller.videoView.frame == controller.view.bounds)
        #expect(controls.frame.width < size.width)
        #expect(controls.frame.minX > 0)
        #expect(controls.frame.minY > 0)
        #expect(controls.frame.intersects(controller.videoView.frame))

        controller.setFullScreenMode(false)
        layout(controller, in: window, size: size)
        #expect(!controls.frame.intersects(controller.videoView.frame))
        #expect(!controller.isPlaylistVisible)
    }

    @Test("空窗口切到视频时不会被托管内容压缩")
    func loadingVideoPreservesNativeWindowSize() async throws {
        let engine = LayoutFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let controller = makeController(coordinator: coordinator)
        let size = NSSize(width: 1_080, height: 680)
        let window = host(controller, size: size)
        window.contentMinSize = NSSize(width: 720, height: 460)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        let originalSize = window.frame.size
        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/window-size.mp4")))
        await engine.sendPresentation(kind: .video)
        await engine.sendState(.playing)
        try await expectPlaybackContext(state: .playing, position: 0, coordinator: coordinator)
        try await Task.sleep(for: .milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.frame.size == originalSize)
        #expect(controller.view.bounds.width >= 720)
    }

    @Test("进度预览按滑块可用宽度换算，指针越界时钳制到起点和终点")
    func timelinePreview() {
        #expect(TimelinePreview.time(x: -8, width: 300, duration: 180) == 0)
        #expect(TimelinePreview.time(x: 150, width: 300, duration: 180) == 90)
        #expect(TimelinePreview.time(x: 308, width: 300, duration: 180) == 180)
        #expect(TimelinePreview.time(x: 45, width: 0, duration: 180) == nil)
        #expect(TimelinePreview.time(x: 45, width: 300, duration: 0) == nil)
        #expect(TimelinePreview.sliderRange(duration: 0.5) == 0...0.5)
        #expect(TimelinePreview.time(x: 150, width: 300, duration: 0.5) == 0.25)
        #expect(TimelinePreview.sliderRange(duration: 0) == 0...1)
    }

    @Test("拖动期间仅刷新本地预览，松手后只提交最终位置，换条目取消旧定位")
    func timelineScrub() {
        let chrome = PlaybackChromePresentation()
        let first = PlaylistEntryID()
        let second = PlaylistEntryID()
        #expect(chrome.adjustTimeline(to: 25) == 25)
        chrome.beginScrubbing(entryID: first)
        for second in 26...70 {
            #expect(chrome.adjustTimeline(to: Double(second)) == nil)
        }
        #expect(chrome.previewPosition(for: first) == 70)
        #expect(chrome.previewPosition(for: second) == nil)
        #expect(chrome.endScrubbing(entryID: first) == 70)
        #expect(chrome.endScrubbing(entryID: first) == nil)
        #expect(chrome.previewPosition(for: first) == nil)
        chrome.beginScrubbing(entryID: first)
        #expect(chrome.adjustTimeline(to: 80) == nil)
        #expect(chrome.endScrubbing(entryID: second) == nil)
        #expect(chrome.adjustTimeline(to: 10) == 10)
    }

    @Test("自动隐藏不会打断暂停、音频、侧栏或控制区焦点")
    func automaticHidingRespectsPlaybackAndInteraction() async throws {
        let engine = LayoutFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let controller = makeController(coordinator: coordinator)
        let window = host(controller, size: NSSize(width: 1_080, height: 680))
        controller.setFullScreenMode(true)
        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/autohide.mp4")))
        await engine.sendPresentation(kind: .video)
        await engine.sendState(.paused)
        try await expectPlaybackContext(state: .paused, position: 0, coordinator: coordinator)
        #expect(!controller.canAutomaticallyHideControls(pointerInControls: false))
        await engine.sendState(.playing)
        try await expectPlaybackContext(state: .playing, position: 0, coordinator: coordinator)
        #expect(window.makeFirstResponder(controller.view))
        #expect(!controller.canAutomaticallyHideControls(pointerInControls: true))
        layout(controller, in: window, size: NSSize(width: 1_080, height: 680))
        let toolbarButtons = controller.view.subviews.compactMap { $0 as? NSButton }
        #expect(toolbarButtons.count == 3)
        for button in toolbarButtons {
            let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
            #expect(!controller.canAutomaticallyHideControls(at: button.convert(center, to: nil)))
        }
        if !NSWorkspace.shared.isVoiceOverEnabled {
            #expect(controller.canAutomaticallyHideControls(pointerInControls: false))
            #expect(controller.canAutomaticallyHideControls(at: NSPoint(x: 540, y: 340)))
        }
        controller.setPlaylistVisible(true)
        #expect(!controller.canAutomaticallyHideControls(pointerInControls: false))
        let size = NSSize(width: 1_080, height: 680)
        layout(controller, in: window, size: size)
        let sidebar = try #require(controller.view.subviews.first { $0.accessibilityLabel() == "播放列表侧栏" })
        let rowPoint = NSPoint(x: sidebar.bounds.midX, y: sidebar.bounds.midY)
        controller.handleCanvasClick(at: sidebar.convert(rowPoint, to: nil))
        #expect(window.firstResponder === sidebar)
        controller.setPlaylistVisible(false)
        // 收起列表后焦点位于触发按钮，控制区保持可见。
        #expect(!controller.canAutomaticallyHideControls(pointerInControls: false))
        let controls = try #require(controller.view.subviews.first { $0.accessibilityIdentifier() == "player.controls" })
        let sliderPoint = NSPoint(x: controls.bounds.midX, y: controls.bounds.midY)
        controller.handleCanvasClick(at: controls.convert(sliderPoint, to: nil))
        #expect(!controller.canAutomaticallyHideControls(pointerInControls: false))
        let center = NSPoint(x: controller.videoView.bounds.midX, y: controller.videoView.bounds.midY)
        controller.handleCanvasClick(at: controller.videoView.convert(center, to: nil))
        #expect(window.firstResponder === controller.view)
        if !NSWorkspace.shared.isVoiceOverEnabled {
            #expect(controller.canAutomaticallyHideControls(pointerInControls: false))
        }
        await engine.sendPresentation(kind: .audio)
        for _ in 0..<100 where coordinator.mediaPresentation?.kind != .audio {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(!controller.canAutomaticallyHideControls(pointerInControls: false))
    }

    private func makeController(
        coordinator: PlaybackCoordinator? = nil,
        openMedia: @escaping () -> Void = {},
        displayPreferences: DisplayAccessibilityPreferences = DisplayAccessibilityPreferences(),
        localization: AppLocalization = AppLocalization(
            languageIdentifier: "zh-Hans",
            locale: Locale(identifier: "zh_CN")
        )
    ) -> PlaybackViewController {
        let coordinator = coordinator ?? PlaybackCoordinator(engine: LayoutFakePlaybackEngine())
        return PlaybackViewController(
            coordinator: coordinator,
            openMedia: openMedia,
            openExternalSubtitle: {},
            relocateExternalSubtitle: {},
            addMediaToPlaylist: { _ in },
            relocateMissingMedia: { _ in },
            confirmMediaReplacement: { _ in },
            cancelMediaReplacement: {},
            videoView: PlaybackCanvasView(frame: .zero),
            displayPreferences: displayPreferences,
            localization: localization
        )
    }

    private func host(_ controller: PlaybackViewController, size: NSSize) -> NSWindow {
        let window = PlaybackWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        controller.loadViewIfNeeded()
        controller.installKeyboardHandling(on: window)
        window.contentView = controller.view
        window.setContentSize(size)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func layout(
        _ controller: PlaybackViewController,
        in window: NSWindow,
        size: NSSize
    ) {
        window.contentMinSize = size
        window.contentMaxSize = size
        window.setContentSize(size)
        controller.view.setFrameSize(size)
        controller.view.needsLayout = true
        controller.view.layoutSubtreeIfNeeded()
    }

    private func keyEvent(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func semanticModifiers(
        _ modifiers: NSEvent.ModifierFlags
    ) -> NSEvent.ModifierFlags {
        modifiers.intersection([.command, .control, .option, .shift])
    }

    private func expectAccessibilityAnnouncement(
        _ expected: String,
        from controller: PlaybackViewController
    ) async throws {
        for _ in 0..<100 where controller.view.accessibilityValue() as? String != expected {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(controller.view.accessibilityValue() as? String == expected)
    }

    private func expectPlaybackContext(
        state: PlaybackState,
        position: TimeInterval,
        coordinator: PlaybackCoordinator
    ) async throws {
        for _ in 0..<100 where coordinator.state != state || coordinator.position != position {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(coordinator.state == state)
        #expect(coordinator.position == position)
    }

    private func viewDescendants(of root: NSView) -> [NSView] {
        root.subviews.flatMap { [$0] + viewDescendants(of: $0) }
    }


}

@MainActor
private final class MutableDisplayOptions {
    var shouldReduceMotion = false
}

private final class ShortcutSwallowingView: NSView {
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {}
}

private final class ConditionalFirstResponderView: NSView {
    var allowsFirstResponder = true

    override var acceptsFirstResponder: Bool { allowsFirstResponder }

    override func becomeFirstResponder() -> Bool { allowsFirstResponder }
}

private enum LayoutEngineCommand: Equatable, Sendable {
    case load(LocalMedia)
    case play
    case pause
    case stop
    case seek(TimeInterval)
    case setPlayerVolume(Double)
}

private actor LayoutFakePlaybackEngine: PlaybackEngine {
    private(set) var commands: [LayoutEngineCommand] = []
    private var loadID: PlaybackLoadID?
    nonisolated let events: AsyncStream<PlaybackEngineEvent>
    private let continuation: AsyncStream<PlaybackEngineEvent>.Continuation

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    func load(_ media: LocalMedia, loadID: PlaybackLoadID) {
        commands.append(.load(media))
        self.loadID = loadID
    }
    func play() { commands.append(.play) }
    func pause() { commands.append(.pause) }
    func stop() { commands.append(.stop) }
    func seek(to position: TimeInterval) { commands.append(.seek(position)) }
    func setPlaybackRate(_ rate: Double) {}
    func setPlayerVolume(_ volume: Double) { commands.append(.setPlayerVolume(volume)) }
    func setMuted(_ isMuted: Bool) {}

    func sendState(_ state: PlaybackState) {
        guard let loadID else { return }
        continuation.yield(.playbackStateChanged(state, loadID: loadID))
    }

    func sendPresentation(kind: PlaybackMediaKind) {
        guard let loadID else { return }
        continuation.yield(.mediaPresentationChanged(PlaybackMediaPresentation(kind: kind, title: "测试媒体"), loadID: loadID))
    }

    func sendTimeline(position: TimeInterval, duration: TimeInterval) {
        guard let loadID else { return }
        continuation.yield(.timelineChanged(position: position, duration: duration, loadID: loadID))
    }
}
