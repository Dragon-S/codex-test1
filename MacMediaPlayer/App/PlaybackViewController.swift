import AppKit
import Combine
import SwiftUI

@MainActor
final class DisplayAccessibilityPreferences: ObservableObject {
    @Published private(set) var isReduceMotionEnabled: Bool

    private let reduceMotionProvider: @MainActor () -> Bool
    private var displayOptionsCancellable: AnyCancellable?

    init(
        notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        reduceMotionProvider: @escaping @MainActor () -> Bool = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    ) {
        self.reduceMotionProvider = reduceMotionProvider
        isReduceMotionEnabled = reduceMotionProvider()
        displayOptionsCancellable = notificationCenter.publisher(
            for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
        )
        .sink { [weak self] _ in
            self?.refresh()
        }
    }

    private func refresh() {
        isReduceMotionEnabled = reduceMotionProvider()
    }
}

private enum PlaybackKeyCode {
    static let space: UInt16 = 49
    static let escape: UInt16 = 53
    static let leftArrow: UInt16 = 123
    static let rightArrow: UInt16 = 124
    static let downArrow: UInt16 = 125
    static let upArrow: UInt16 = 126
    static let p: UInt16 = 35
}

enum PlaybackKeyboardShortcut: Equatable {
    case togglePlayback
    case skipBackward
    case skipForward
    case increasePlayerVolume
    case decreasePlayerVolume
    case toggleFullScreen
    case togglePlaylist
    case openMedia

    init?(event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let characters = event.charactersIgnoringModifiers?.lowercased()

        if modifiers.isEmpty {
            switch event.keyCode {
            case PlaybackKeyCode.space: self = .togglePlayback
            case PlaybackKeyCode.leftArrow: self = .skipBackward
            case PlaybackKeyCode.rightArrow: self = .skipForward
            case PlaybackKeyCode.upArrow: self = .increasePlayerVolume
            case PlaybackKeyCode.downArrow: self = .decreasePlayerVolume
            case PlaybackKeyCode.p where characters == "p": self = .togglePlaylist
            default: return nil
            }
            return
        }
        if modifiers == [.control, .command], characters == "f" {
            self = .toggleFullScreen
        } else if modifiers == .command, characters == "o" {
            self = .openMedia
        } else {
            return nil
        }
    }
}

final class PlaybackViewController: NSViewController {
    enum EscapeKeyResult: Equatable {
        case dismissedPlaylist
        case dismissedControls
        case exitFullScreen
        case ignored
    }

    let videoView: PlaybackCanvasView
    private(set) var isPlaylistVisible = false
    private(set) var isFullScreen = false
    private(set) var isControlsVisible = true
    var isCanvasUsingFullWidth: Bool {
        canvasFullWidthConstraint?.isActive == true
    }

    private let controlsView: NSHostingView<PlaybackHostingRoot<PlaybackControlsView>>
    private let audioNowPlayingView: NSHostingView<PlaybackHostingRoot<AudioNowPlayingView>>
    private let nowPlayingListView: FocusableHostingView<PlaybackHostingRoot<NowPlayingListView>>
    private let coordinator: PlaybackCoordinator
    private let openMedia: () -> Void
    private let localization: AppLocalization
    private let displayPreferences: DisplayAccessibilityPreferences
    private let playlistToggleButton = NSButton()
    private let openButton = NSButton()
    private let fullScreenButton = NSButton()
    private let titleField = NSTextField(labelWithString: "Mac Media Player")
    private let statusField = NSTextField(labelWithString: "")
    private let headerView = NSVisualEffectView()
    private let chrome = PlaybackChromePresentation()
    private var dockedConstraints: [NSLayoutConstraint] = []
    private var floatingConstraints: [NSLayoutConstraint] = []
    private var sidebarFullHeight: NSLayoutConstraint?
    private var sidebarAboveControls: NSLayoutConstraint?
    private var stageTrailing: NSLayoutConstraint?
    private var sidebarWidth: NSLayoutConstraint?
    private var dockedControlsTrailing: NSLayoutConstraint?
    private var isTrackingMenu = false
    private var playlistOpenedFromCanvas = false
    private var canvasBesidePlaylistConstraint: NSLayoutConstraint?
    private var canvasFullWidthConstraint: NSLayoutConstraint?
    private var controlsAutoHideWorkItem: DispatchWorkItem?
    private var accessibilityCancellables: Set<AnyCancellable> = []

    init(
        coordinator: PlaybackCoordinator,
        openMedia: @escaping () -> Void,
        openExternalSubtitle: @escaping () -> Void,
        relocateExternalSubtitle: @escaping () -> Void,
        addMediaToPlaylist: @escaping (PlaylistID) -> Void,
        importFolderToPlaylist: @escaping (PlaylistID) -> Void = { _ in },
        relocateMissingMedia: @escaping (LocalMediaReferenceID) -> Void,
        confirmMediaReplacement: @escaping (LocalMediaReferenceID) -> Void,
        cancelMediaReplacement: @escaping () -> Void,
        videoView: PlaybackCanvasView,
        displayPreferences: DisplayAccessibilityPreferences = DisplayAccessibilityPreferences(),
        localization: AppLocalization = .live
    ) {
        self.videoView = videoView
        self.coordinator = coordinator
        self.openMedia = openMedia
        self.localization = localization
        self.displayPreferences = displayPreferences
        controlsView = NSHostingView(
            rootView: PlaybackHostingRoot(
                content: PlaybackControlsView(
                    coordinator: coordinator,
                    chrome: chrome,
                    openMedia: openMedia,
                    openExternalSubtitle: openExternalSubtitle,
                    relocateExternalSubtitle: relocateExternalSubtitle,
                    localization: localization
                ),
                preferences: displayPreferences,
                localization: localization
            )
        )
        audioNowPlayingView = NSHostingView(
            rootView: PlaybackHostingRoot(
                content: AudioNowPlayingView(
                    coordinator: coordinator,
                    chrome: chrome,
                    localization: localization,
                    openMedia: openMedia
                ),
                preferences: displayPreferences,
                localization: localization
            )
        )
        nowPlayingListView = FocusableHostingView(
            rootView: PlaybackHostingRoot(
                content: NowPlayingListView(
                    coordinator: coordinator,
                    addMediaToPlaylist: addMediaToPlaylist,
                    importFolderToPlaylist: importFolderToPlaylist,
                    relocateMissingMedia: relocateMissingMedia,
                    confirmMediaReplacement: confirmMediaReplacement,
                    cancelMediaReplacement: cancelMediaReplacement,
                    localization: localization
                ),
                preferences: displayPreferences,
                localization: localization
            )
        )
        super.init(nibName: nil, bundle: nil)
        observeAccessibilityAnnouncements()
    }

    var isReduceMotionEnabled: Bool {
        displayPreferences.isReduceMotionEnabled
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未实现")
    }

    override func loadView() {
        let container = TheaterContainerView(localization: localization)
        container.pointerActivity = { [weak self] in self?.handlePointerActivity() }
        container.escapeKeyDown = { [weak self] in
            guard let self else { return false }
            return handleEscapeKey() != .ignored
        }
        container.keyboardShortcut = { [weak self] shortcut in
            Task { await self?.performKeyboardShortcut(shortcut) }
        }
        videoView.translatesAutoresizingMaskIntoConstraints = false
        controlsView.translatesAutoresizingMaskIntoConstraints = false
        audioNowPlayingView.translatesAutoresizingMaskIntoConstraints = false
        // 音频信息层由画布四边定位。没有音频时，空视图的尺寸约束会把整个窗口压缩。
        audioNowPlayingView.sizingOptions = []
        audioNowPlayingView.setAccessibilityIdentifier("player.stage")
        nowPlayingListView.translatesAutoresizingMaskIntoConstraints = false
        configureButton(playlistToggleButton, symbol: "sidebar.right",
                        label: localization.text("playlist.show"), action: #selector(togglePlaylist))
        nowPlayingListView.setAccessibilityRole(.group)
        nowPlayingListView.setAccessibilityLabel(localization.text("accessibility.playlistSidebar"))
        videoView.setAccessibilityLabel(localization.text("accessibility.playbackCanvas"))
        container.addSubview(videoView)
        container.addSubview(audioNowPlayingView)
        container.addSubview(controlsView)
        container.addSubview(nowPlayingListView)
        container.addSubview(playlistToggleButton)

        headerView.material = .headerView
        headerView.blendingMode = .withinWindow
        headerView.state = .followsWindowActiveState
        headerView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(headerView, positioned: .below, relativeTo: playlistToggleButton)
        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.lineBreakMode = .byTruncatingMiddle
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.textColor = .labelColor
        titleField.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(titleField)
        statusField.font = .systemFont(ofSize: 11, weight: .medium)
        statusField.textColor = .secondaryLabelColor
        statusField.setAccessibilityLabel(localization.text("播放状态"))
        statusField.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(statusField)
        configureButton(openButton, symbol: "folder", label: localization.text("ui.openFiles"), action: #selector(openFiles))
        configureButton(fullScreenButton, symbol: "arrow.up.left.and.arrow.down.right",
                        label: localization.text("menu.enterFullScreen"), action: #selector(toggleFullScreen))
        container.addSubview(openButton)
        container.addSubview(fullScreenButton)
        // 空状态切换为视频时，托管视图不能反向改变原生窗口的最小/最大尺寸。
        // 只有底栏按内容决定高度。侧栏中的列表和空状态必须跟随窗口，
        // 否则窗口变窄时，空列表的理想高度会把底栏撑高。
        controlsView.sizingOptions = [.intrinsicContentSize]
        controlsView.setContentHuggingPriority(.required, for: .vertical)
        controlsView.setContentCompressionResistancePriority(.required, for: .vertical)
        nowPlayingListView.sizingOptions = []
        controlsView.setAccessibilityIdentifier("player.controls")
        controlsView.wantsLayer = true
        controlsView.layer?.masksToBounds = true

        canvasBesidePlaylistConstraint = videoView.trailingAnchor.constraint(equalTo: nowPlayingListView.leadingAnchor)
        canvasFullWidthConstraint = videoView.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        sidebarFullHeight = nowPlayingListView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        sidebarAboveControls = nowPlayingListView.bottomAnchor.constraint(equalTo: controlsView.topAnchor)
        let width = nowPlayingListView.widthAnchor.constraint(equalToConstant: 300)
        sidebarWidth = width
        let trailing = controlsView.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        dockedControlsTrailing = trailing
        stageTrailing = audioNowPlayingView.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        stageTrailing?.isActive = true
        dockedConstraints = [
            videoView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            videoView.bottomAnchor.constraint(equalTo: controlsView.topAnchor),
            controlsView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            trailing,
            controlsView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ]
        let preferredWidth = controlsView.widthAnchor.constraint(equalToConstant: 640)
        preferredWidth.priority = .defaultHigh
        floatingConstraints = [
            videoView.topAnchor.constraint(equalTo: container.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            controlsView.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            controlsView.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -48),
            preferredWidth,
            controlsView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -24),
        ]
        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            audioNowPlayingView.leadingAnchor.constraint(equalTo: videoView.leadingAnchor),
            audioNowPlayingView.topAnchor.constraint(equalTo: videoView.topAnchor),
            audioNowPlayingView.bottomAnchor.constraint(equalTo: videoView.bottomAnchor),
            headerView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            headerView.topAnchor.constraint(equalTo: container.topAnchor),
            headerView.heightAnchor.constraint(equalToConstant: 40),
            // 为系统窗口按钮保留左侧区域，播放操作统一靠右。
            titleField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 86),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: statusField.leadingAnchor, constant: -16),
            titleField.centerYAnchor.constraint(equalTo: headerView.centerYAnchor, constant: -2),
            statusField.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),
            statusField.trailingAnchor.constraint(equalTo: openButton.leadingAnchor, constant: -12),
            openButton.trailingAnchor.constraint(equalTo: playlistToggleButton.leadingAnchor, constant: -4),
            openButton.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),
            fullScreenButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            fullScreenButton.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),
            playlistToggleButton.trailingAnchor.constraint(equalTo: fullScreenButton.leadingAnchor, constant: -4),
            playlistToggleButton.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),
            nowPlayingListView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            nowPlayingListView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            width,
        ])
        view = container
        updateTheaterLayout()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateSidebarLayout()
    }

    private func configureButton(_ button: NSButton, symbol: String, label: String, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.imagePosition = .imageOnly
        button.title = ""
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.image = button.image?.withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        button.widthAnchor.constraint(equalToConstant: 34).isActive = true
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.target = self
        button.action = action
    }

    @objc private func openFiles() { openMedia() }
    @objc private func toggleFullScreen() { view.window?.toggleFullScreen(nil) }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.acceptsMouseMovedEvents = true
        view.window?.makeFirstResponder(view)
        NotificationCenter.default.removeObserver(self)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidEnterFullScreen(_:)),
            name: NSWindow.didEnterFullScreenNotification,
            object: view.window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidExitFullScreen(_:)),
            name: NSWindow.didExitFullScreenNotification,
            object: view.window
        )
    }

    override func viewWillDisappear() {
        NotificationCenter.default.removeObserver(self)
        controlsAutoHideWorkItem?.cancel()
        super.viewWillDisappear()
    }

    override func cancelOperation(_ sender: Any?) {
        if handleEscapeKey() == .ignored {
            super.cancelOperation(sender)
        }
    }

    func setPlaylistVisible(_ isVisible: Bool, fromCanvas: Bool = false) {
        guard isPlaylistVisible != isVisible else { return }
        isPlaylistVisible = isVisible
        if isFullScreen { setControlsVisible(true) }
        updateTheaterLayout()
        if isVisible {
            playlistOpenedFromCanvas = fromCanvas
            view.window?.focusForAccessibility(nowPlayingListView)
        } else {
            // 从画面按 P 临时查看列表后，下一次空格或方向键仍控制播放。
            let target: NSView = playlistOpenedFromCanvas ? view : playlistToggleButton
            playlistOpenedFromCanvas = false
            view.window?.focusForAccessibility(target)
            scheduleControlsAutoHide()
        }
    }

    func setFullScreenMode(_ isFullScreen: Bool) {
        guard self.isFullScreen != isFullScreen else { return }
        self.isFullScreen = isFullScreen
        chrome.isFloating = isFullScreen
        let action = localization.text(isFullScreen ? "menu.exitFullScreen" : "menu.enterFullScreen")
        fullScreenButton.image = NSImage(systemSymbolName: isFullScreen
            ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        fullScreenButton.setAccessibilityLabel(action)
        fullScreenButton.toolTip = action
        setControlsVisible(true)
        updateTheaterLayout()
        scheduleControlsAutoHide()
    }

    @discardableResult
    func handleEscapeKey() -> EscapeKeyResult {
        if isPlaylistVisible {
            setPlaylistVisible(false)
            return .dismissedPlaylist
        }
        guard isFullScreen else { return .ignored }
        if isControlsVisible {
            setControlsVisible(false)
            return .dismissedControls
        }
        view.window?.toggleFullScreen(nil)
        return .exitFullScreen
    }

    func handlePointerActivity() {
        guard isFullScreen else { return }
        setControlsVisible(true)
        scheduleControlsAutoHide()
    }

    func handleCanvasClick(at point: NSPoint) {
        guard let window = view.window, window.attachedSheet == nil, coordinator.mediaPresentation != nil,
              case .none = coordinator.playbackFailureNotice,
              videoView.bounds.contains(videoView.convert(point, from: nil)) else { return }
        guard !isPointOverControls(point) else { return }
        window.makeFirstResponder(view)
        handlePointerActivity()
    }

    func performKeyboardShortcut(_ shortcut: PlaybackKeyboardShortcut) async {
        if isFullScreen { handlePointerActivity() }
        switch shortcut {
        case .togglePlayback:
            await coordinator.togglePlayback()
        case .skipBackward:
            guard coordinator.displayedMedia != nil else { return }
            await coordinator.skipBackward()
        case .skipForward:
            guard coordinator.displayedMedia != nil else { return }
            await coordinator.skipForward()
        case .increasePlayerVolume:
            await coordinator.setPlayerVolume(coordinator.playerVolume + 0.05)
        case .decreasePlayerVolume:
            await coordinator.setPlayerVolume(coordinator.playerVolume - 0.05)
        case .toggleFullScreen:
            view.window?.toggleFullScreen(nil)
        case .togglePlaylist:
            setPlaylistVisible(!isPlaylistVisible, fromCanvas: view.window?.firstResponder === view)
        case .openMedia:
            openMedia()
        }
    }

    func installKeyboardHandling(on window: PlaybackWindow) {
        window.canvasClickHandler = { [weak self] point in self?.handleCanvasClick(at: point) }
        window.playbackShortcutHandler = { [weak self] event, firstResponder in
            self?.handleKeyboardEquivalent(event, firstResponder: firstResponder) ?? false
        }
    }

    func handleKeyboardEquivalent(
        _ event: NSEvent,
        firstResponder: NSResponder?
    ) -> Bool {
        if event.type == .keyDown, event.keyCode == PlaybackKeyCode.escape,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           isPlaylistVisible, !isTrackingMenu, !isTextEditor(firstResponder),
           view.window?.attachedSheet == nil {
            return handleEscapeKey() == .dismissedPlaylist
        }
        guard let shortcut = PlaybackKeyboardShortcut(event: event) else { return false }
        guard !shouldDefer(shortcut, to: firstResponder) else { return false }
        Task { await performKeyboardShortcut(shortcut) }
        return true
    }

    private func shouldDefer(
        _ shortcut: PlaybackKeyboardShortcut,
        to firstResponder: NSResponder?
    ) -> Bool {
        switch shortcut {
        case .openMedia, .toggleFullScreen:
            return false
        case .togglePlaylist:
            return firstResponder is NSTextView || firstResponder is NSTextField
        case .togglePlayback:
            return isTextEditor(firstResponder)
                || firstResponder is NSButton
                || isFocusedInsideLocalControls(firstResponder)
        case .skipBackward, .skipForward, .increasePlayerVolume, .decreasePlayerVolume:
            return isTextEditor(firstResponder)
                || firstResponder is NSControl
                || isFocusedInsideLocalControls(firstResponder)
        }
    }

    private func isTextEditor(_ responder: NSResponder?) -> Bool {
        responder is NSTextView || responder is NSTextField
    }

    private func isFocusedInsideLocalControls(_ responder: NSResponder?) -> Bool {
        guard let focusedView = responder as? NSView else { return false }
        return focusedView === audioNowPlayingView
            || focusedView.isDescendant(of: audioNowPlayingView)
            || focusedView === controlsView
            || focusedView.isDescendant(of: controlsView)
            || focusedView === nowPlayingListView
            || focusedView.isDescendant(of: nowPlayingListView)
    }

    private func setControlsVisible(_ isVisible: Bool) {
        if !isVisible,
           let focusedView = view.window?.firstResponder as? NSView,
           focusedView === controlsView
            || focusedView.isDescendant(of: controlsView)
            || focusedView === playlistToggleButton
            || focusedView === openButton
            || focusedView === fullScreenButton
            || focusedView === audioNowPlayingView
            || focusedView.isDescendant(of: audioNowPlayingView) {
            view.window?.makeFirstResponder(view)
        }
        isControlsVisible = isVisible
        controlsView.isHidden = isFullScreen && !isVisible
        playlistToggleButton.isHidden = isFullScreen && !isVisible
        openButton.isHidden = isFullScreen && !isVisible
        fullScreenButton.isHidden = isFullScreen && !isVisible
    }

    private func isPointOverControls(_ point: NSPoint) -> Bool {
        let controls: [NSView] = [controlsView, nowPlayingListView, playlistToggleButton, openButton, fullScreenButton]
        return controls.contains { !$0.isHidden && $0.bounds.contains($0.convert(point, from: nil)) }
    }

    func canAutomaticallyHideControls(at point: NSPoint) -> Bool {
        canAutomaticallyHideControls(pointerInControls: isPointOverControls(point))
    }

    private static func hasBlockingNotice(
        _ persistence: PlaylistPersistenceNotice, _ missing: MissingMediaNotice
    ) -> Bool {
        if case .failed = persistence { return true }
        if case .noPlayableEntries = missing { return true }
        return false
    }

    // 自动隐藏只适用于闲置的视频观看；辅助技术或局部操作优先。
    func canAutomaticallyHideControls(pointerInControls: Bool) -> Bool {
        if Self.hasBlockingNotice(coordinator.persistenceNotice, coordinator.missingMediaNotice) { return false }
        guard isFullScreen, isControlsVisible, chrome.autoHide, coordinator.state == .playing,
              coordinator.mediaPresentation?.kind == .video,
              !isPlaylistVisible, !isTrackingMenu, !pointerInControls, chrome.scrubbingEntryID == nil,
              !NSWorkspace.shared.isVoiceOverEnabled, view.window?.attachedSheet == nil else { return false }
        if let focused = view.window?.firstResponder as? NSView,
           isFocusedInsideLocalControls(focused) || focused === playlistToggleButton
            || focused === openButton || focused === fullScreenButton { return false }
        return true
    }

    private func scheduleControlsAutoHide() {
        controlsAutoHideWorkItem?.cancel()
        guard isFullScreen, isControlsVisible else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, let window = self.view.window else { return }
            if self.canAutomaticallyHideControls(at: window.mouseLocationOutsideOfEventStream) {
                self.setControlsVisible(false)
            }
        }
        controlsAutoHideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: workItem)
    }

    private func updateTheaterLayout() {
        nowPlayingListView.isHidden = !isPlaylistVisible
        playlistToggleButton.toolTip = localization.text(isPlaylistVisible ? "playlist.hide" : "playlist.show")
        updatePlaylistToggleAccessibility()
        headerView.isHidden = isFullScreen
        titleField.isHidden = isFullScreen
        statusField.isHidden = isFullScreen
        NSLayoutConstraint.deactivate(isFullScreen ? dockedConstraints : floatingConstraints)
        NSLayoutConstraint.activate(isFullScreen ? floatingConstraints : dockedConstraints)
        controlsView.layer?.cornerRadius = isFullScreen ? 14 : 0
        updateSidebarLayout()
        view.needsLayout = true
    }

    private func updateSidebarLayout() {
        // 普通窗口始终完整显示画面。宽度不足时把底栏延伸到侧栏下方。
        let compact = view.bounds.width < 900
        let width = isFullScreen ? 300 : min(300, max(260, (view.bounds.width / 3).rounded()))
        sidebarWidth?.constant = width
        stageTrailing?.constant = isPlaylistVisible ? -width : 0
        dockedControlsTrailing?.constant = isPlaylistVisible && !compact ? -width : 0
        sidebarAboveControls?.constant = isFullScreen ? -12 : 0
        if isFullScreen || !isPlaylistVisible {
            canvasBesidePlaylistConstraint?.isActive = false
            canvasFullWidthConstraint?.isActive = true
        } else {
            canvasFullWidthConstraint?.isActive = false
            canvasBesidePlaylistConstraint?.isActive = true
        }
        let aboveControls = isFullScreen || compact
        if aboveControls {
            sidebarFullHeight?.isActive = false
            sidebarAboveControls?.isActive = true
        } else {
            sidebarAboveControls?.isActive = false
            sidebarFullHeight?.isActive = true
        }
    }

    private func observeAccessibilityAnnouncements() {
        for (name, tracking) in [(NSMenu.didBeginTrackingNotification, true), (NSMenu.didEndTrackingNotification, false)] {
            NotificationCenter.default.publisher(for: name).sink { [weak self] _ in
                self?.isTrackingMenu = tracking
                self?.handlePointerActivity()
            }.store(in: &accessibilityCancellables)
        }
        chrome.$autoHide
            .dropFirst()
            .sink { [weak self] _ in self?.handlePointerActivity() }
            .store(in: &accessibilityCancellables)
        chrome.$scrubbingEntryID
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleControlsAutoHide() }
            .store(in: &accessibilityCancellables)
        // 侧栏默认收起，保存失败和文件缺失数量始终显示在播放控制区。
        coordinator.$persistenceNotice
            .combineLatest(coordinator.$missingMediaNotice)
            .map { Self.hasBlockingNotice($0, $1) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] isBlocking in
                if isBlocking { self?.handlePointerActivity() }
                else { self?.scheduleControlsAutoHide() }
            }.store(in: &accessibilityCancellables)
        coordinator.$state.combineLatest(coordinator.$mediaPresentation)
            .receive(on: RunLoop.main)
            .sink { [weak self] state, _ in
                guard let self else { return }
                let text = PlaybackStatusText.status(for: state, localization: self.localization)
                self.statusField.stringValue = state == .idle ? "" : text
                guard self.isViewLoaded else { return }
                self.setControlsVisible(true)
                self.scheduleControlsAutoHide()
            }.store(in: &accessibilityCancellables)
        coordinator.$nowPlayingList
            .combineLatest(coordinator.$detachedNowPlayingEntry, coordinator.$mediaPresentation)
            .map { list, detached, media in
                ((list.currentMedia ?? detached?.media)?.url.lastPathComponent, media?.kind)
            }
            .removeDuplicates { $0 == $1 }
            .sink { [weak self, localization] name, kind in
                self?.titleField.stringValue = localization.windowMediaTitle(fileName: name, kind: kind)
                self?.titleField.toolTip = name
                self?.videoView.setAccessibilityValue(
                    name ?? self?.localization.text("accessibility.noCurrentMedia")
                )
            }
            .store(in: &accessibilityCancellables)

        coordinator.$nowPlayingList
            .map { [localization] list in
                guard let index = list.currentIndex,
                      list.entries.indices.contains(index) else { return nil }
                let entry = list.entries[index]
                guard entry.media.availability != .missing else { return nil }
                return localization.format(
                    "accessibility.currentEntry",
                    entry.media.url.lastPathComponent,
                    index + 1,
                    list.entries.count
                )
            }
            .removeDuplicates()
            .dropFirst()
            .compactMap { $0 }
            .sink { [weak self] message in self?.announceForAccessibility(message) }
            .store(in: &accessibilityCancellables)

        coordinator.$state
            .removeDuplicates()
            .dropFirst()
            .map { [localization] in
                PlaybackStatusText.announcement(for: $0, localization: localization)
            }
            .sink { [weak self] message in self?.announceForAccessibility(message) }
            .store(in: &accessibilityCancellables)

        coordinator.$isMuted
            .removeDuplicates()
            .dropFirst()
            .map { [localization] in
                localization.text($0 ? "accessibility.muted" : "accessibility.unmuted")
            }
            .sink { [weak self] message in self?.announceForAccessibility(message) }
            .store(in: &accessibilityCancellables)

        coordinator.$trackNotice
            .removeDuplicates()
            .dropFirst()
            .compactMap { [localization] in
                PlaybackStatusText.trackNotice($0, localization: localization)
            }
            .sink { [weak self] message in self?.announceForAccessibility(message) }
            .store(in: &accessibilityCancellables)

        coordinator.$persistenceNotice
            .removeDuplicates()
            .dropFirst()
            .compactMap { [localization] notice in
                PlaybackStatusText.storageFailure(notice, localization: localization)
            }
            .sink { [weak self] message in self?.announceForAccessibility(message) }
            .store(in: &accessibilityCancellables)

        coordinator.$missingMediaNotice
            .combineLatest(coordinator.$playlists)
            .map { [localization] notice, playlists in
                Self.accessibilityAnnouncement(
                    for: notice,
                    playlists: playlists,
                    localization: localization
                )
            }
            .removeDuplicates()
            .compactMap { $0 }
            .sink { [weak self] message in self?.announceForAccessibility(message) }
            .store(in: &accessibilityCancellables)
    }

    private func announceForAccessibility(_ message: String) {
        (viewIfLoaded as? TheaterContainerView)?.announce(message)
    }

    private static func accessibilityAnnouncement(
        for notice: MissingMediaNotice,
        playlists: [Playlist],
        localization: AppLocalization
    ) -> String? {
        switch notice {
        case .none:
            return nil
        case let .recoveryRequired(entryID, _):
            let name = playlists.lazy.flatMap(\.entries)
                .first(where: { $0.id == entryID })
                .map { URL(fileURLWithPath: $0.media.lastKnownPath).lastPathComponent }
                ?? localization.text("media.selectedFile")
            return localization.format("accessibility.fileMissing", name)
        case let .noPlayableEntries(missingCount):
            return PlaybackStatusText.noPlayableEntries(missingCount, localization: localization)
        case let .replacementConfirmationRequired(impact):
            return localization.format(
                "accessibility.confirmReplacement",
                localization.integer(impact.affectedPlaylistCount),
                localization.integer(impact.affectedEntryCount)
            )
        }
    }

    private func updatePlaylistToggleAccessibility() {
        let action = localization.text(isPlaylistVisible ? "playlist.hide" : "playlist.show")
        playlistToggleButton.setAccessibilityLabel(action)
        playlistToggleButton.setAccessibilityValue(localization.text(
            isPlaylistVisible ? "accessibility.expanded" : "accessibility.collapsed"
        ))
    }

    @objc private func togglePlaylist() {
        setPlaylistVisible(!isPlaylistVisible)
        if isFullScreen {
            handlePointerActivity()
        }
    }

    @objc private func windowDidEnterFullScreen(_ notification: Notification) {
        setFullScreenMode(true)
    }

    @objc private func windowDidExitFullScreen(_ notification: Notification) {
        setFullScreenMode(false)
    }
}

private final class FocusableHostingView<Content: View>: NSHostingView<Content> {
    override var acceptsFirstResponder: Bool { true }
}

private final class TheaterContainerView: NSView {
    var pointerActivity: (() -> Void)?
    var escapeKeyDown: (() -> Bool)?
    var keyboardShortcut: ((PlaybackKeyboardShortcut) -> Void)?

    override var acceptsFirstResponder: Bool { true }
    private var showsKeyboardFocus = false

    init(localization: AppLocalization) {
        super.init(frame: .zero)
        focusRingType = .exterior
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(localization.text("accessibility.player"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 未实现")
    }

    override var focusRingMaskBounds: NSRect {
        showsKeyboardFocus ? bounds.insetBy(dx: 2, dy: 2) : .zero
    }

    override func becomeFirstResponder() -> Bool {
        // 初始焦点用于接收播放快捷键。键盘遍历到播放区域时再绘制焦点环。
        showsKeyboardFocus = (NSApp.currentEvent?.type == .keyDown && window?.keyViewSelectionDirection != .directSelection)
            || NSWorkspace.shared.isVoiceOverEnabled
        noteFocusRingMaskChanged()
        return super.becomeFirstResponder()
    }

    override func drawFocusRingMask() {
        NSBezierPath(rect: focusRingMaskBounds).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        pointerActivity?()
        super.mouseMoved(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == PlaybackKeyCode.escape, escapeKeyDown?() == true {
            return
        }
        if window?.firstResponder === self,
           let shortcut = PlaybackKeyboardShortcut(event: event) {
            keyboardShortcut?(shortcut)
            return
        }
        super.keyDown(with: event)
    }

    func announce(_ message: String) {
        setAccessibilityValue(message)
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }
}

final class PlaybackWindow: NSWindow {
    var playbackShortcutHandler: ((NSEvent, NSResponder?) -> Bool)?
    var canvasClickHandler: ((NSPoint) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { canvasClickHandler?(event.locationInWindow) }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if playbackShortcutHandler?(event, firstResponder) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
