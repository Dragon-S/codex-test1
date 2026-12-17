import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum PlaybackStatusText {
    static func trackNotice(_ notice: TrackNotice, localization: AppLocalization) -> String? {
        switch notice {
        case .none:
            nil
        case let .preferenceUnavailable(message), let .selectionFailed(message):
            message
        case let .externalSubtitleMissing(name):
            localization.format("subtitle.externalMissing", name)
        case let .externalSubtitleDamaged(name):
            localization.format("subtitle.externalDamaged", name)
        }
    }

    static func status(
        for state: PlaybackState,
        localization: AppLocalization = .live
    ) -> String {
        switch state {
        case .idle: localization.text("playback.idle")
        case .loading: localization.text("playback.loading")
        case .playing: localization.text("playback.playing")
        case .paused: localization.text("playback.paused")
        case .stopped: localization.text("playback.stopped")
        case let .failed(failure): self.failure(failure, localization: localization)
        }
    }

    static func announcement(
        for state: PlaybackState,
        localization: AppLocalization = .live
    ) -> String {
        guard case let .failed(failure) = state else {
            return status(for: state, localization: localization)
        }
        return localization.format(
            "playback.failed",
            self.failure(failure, localization: localization)
        )
    }

    static func failure(
        _ failure: PlaybackFailure,
        localization: AppLocalization = .live
    ) -> String {
        switch failure {
        case .unreadable: localization.text("playback.failure.unreadable")
        case .unsupported: localization.text("playback.failure.unsupported")
        case .corrupted: localization.text("playback.failure.corrupted")
        case .decoderInitializationFailed: localization.text("playback.failure.decoder")
        case .engineUnavailable: localization.text("playback.failure.engine")
        }
    }
}

enum PlaybackControlsLayout {
    static let playbackRates = [0.5, 1.0, 1.25, 1.5, 2.0]
    static let seekSteps = [5.0, 10.0, 30.0]

    static func seekStepLabel(_ value: Double, localization: AppLocalization) -> String {
        localization.format("duration.seconds", localization.integer(Int(value)))
    }
}

private extension View {
    func playerMenu(_ title: String) -> some View {
        labelStyle(.iconOnly)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(minWidth: 28, minHeight: 28)
            .accessibilityLabel(title)
            .help(title)
    }
}

private struct PlayerMenuLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        Label {
            Text(title)
        } icon: {
            // 菜单的原生按钮也会读出图像描述，使用操作名称代替系统图标名称。
            if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
                Image(nsImage: image)
            } else {
                Text(title)
            }
        }
    }
}

@MainActor
final class PlaybackChromePresentation: ObservableObject {
    @Published var isFloating = false
    @Published var autoHide = true
}

struct PlaybackControlsView: View {
    @ObservedObject var coordinator: PlaybackCoordinator
    @ObservedObject var chrome: PlaybackChromePresentation
    @State private var showsVolume = false
    let openMedia: () -> Void
    let openExternalSubtitle: () -> Void
    let relocateExternalSubtitle: () -> Void
    let localization: AppLocalization

    private var hasMedia: Bool { coordinator.displayedMedia != nil }
    private var isPlaying: Bool { coordinator.state == .playing }
    private var canTogglePlayback: Bool {
        switch coordinator.state {
        case .failed, .loading: false
        default: hasMedia
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            if chrome.isFloating {
                HStack {
                    Text(coordinator.displayedMedia?.url.lastPathComponent ?? "Mac Media Player")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(PlaybackStatusText.status(for: coordinator.state, localization: localization))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(localization.text("播放状态"))
                        .accessibilityValue(PlaybackStatusText.status(for: coordinator.state, localization: localization))
                }
                .font(.system(size: 12, weight: .medium))
            }
            timeline
            ViewThatFits(in: .horizontal) {
                controls(compact: false)
                controls(compact: true)
            }
            if let noticeText {
                Label(noticeText, systemImage: "info.circle")
                    .font(.callout)
                    .labelStyle(SemanticStatusLabelStyle(iconColor: .orange))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(localization.text("轨道提示"))
                    .accessibilityValue(noticeText)
            }
            playbackQualityNotice
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        .overlay(alignment: .top) { if !chrome.isFloating { Divider() } }
    }

    private var timeline: some View {
        HStack(spacing: 12) {
            Text(localization.mediaDuration(coordinator.position))
                .frame(minWidth: 36, alignment: .trailing)
            Slider(
                value: Binding(
                    get: { min(coordinator.position, max(coordinator.duration, 0)) },
                    set: { value in Task { await coordinator.seek(to: value) } }
                ),
                in: 0...max(coordinator.duration, 1)
            )
            .controlSize(.small)
            .disabled(coordinator.duration <= 0)
            .accessibilityLabel(localization.text("播放位置"))
            .accessibilityValue(positionDescription)
            .accessibilityHint(localization.text("调高或调低以定位播放位置"))
            Text(coordinator.duration > 0 ? localization.mediaDuration(coordinator.duration) : "–:––")
                .frame(minWidth: 36, alignment: .leading)
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private var positionDescription: String {
        let position = localization.spokenDuration(coordinator.position)
        guard coordinator.duration > 0 else {
            return localization.format("ui.unknownDuration", position)
        }
        return localization.format(
            "accessibility.positionAndDuration",
            position,
            localization.spokenDuration(coordinator.duration)
        )
    }

    private func controls(compact: Bool) -> some View {
        HStack(spacing: 12) {
            Group {
                if compact {
                    iconButton(volumeSymbol, localization.text("ui.audioControls")) {
                        showsVolume.toggle()
                    }
                    .popover(isPresented: $showsVolume) { volumeControls.padding(16) }
                } else {
                    volumeControls
                }
            }
            .frame(minWidth: compact ? 76 : 130, maxWidth: .infinity, alignment: .leading)

            transportButtons(compact: compact)

            HStack(spacing: 12) {
                if !compact { audioTrackMenu }
                subtitleMenu
                playbackOptionsMenu(compact: compact)
            }
            .frame(minWidth: compact ? 76 : 130, maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func transportButtons(compact: Bool) -> some View {
        HStack(spacing: 12) {
            iconButton("backward.end.fill", localization.text("上一首")) {
                Task { await coordinator.previous() }
            }
            .disabled(coordinator.nowPlayingList.currentIndex == nil)
            if !compact { jumpButton(forward: false) }
            Button {
                Task { await coordinator.togglePlayback() }
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .offset(x: isPlaying ? 0 : 1)
                    .frame(width: 40, height: 40)
                    .foregroundStyle(.white)
                    .background(Color.accentColor, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canTogglePlayback)
            .accessibilityLabel(localization.text(isPlaying ? "暂停" : "播放"))
            .accessibilityIdentifier("player.playPause")
            .help(localization.text(isPlaying ? "暂停" : "播放") + " · Space")
            if !compact { jumpButton(forward: true) }
            iconButton("forward.end.fill", localization.text("下一首")) {
                Task { await coordinator.next() }
            }
            .disabled(coordinator.nowPlayingList.currentIndex == nil)
        }
        .disabled(!hasMedia)
        .fixedSize()
    }

    private func jumpButton(forward: Bool) -> some View {
        let seconds = Int(coordinator.seekStep)
        let title = localization.format(
            forward ? "playback.seekForward" : "playback.seekBackward",
            localization.integer(seconds)
        )
        return iconButton((forward ? "goforward." : "gobackward.") + String(seconds), title) {
            Task {
                if forward { await coordinator.skipForward() }
                else { await coordinator.skipBackward() }
            }
        }
        .disabled(!canTogglePlayback)
    }

    private var volumeSymbol: String {
        if coordinator.isMuted || coordinator.playerVolume == 0 { return "speaker.slash" }
        if coordinator.playerVolume < 0.33 { return "speaker.wave.1" }
        return coordinator.playerVolume < 0.67 ? "speaker.wave.2" : "speaker.wave.3"
    }

    private var volumeControls: some View {
        HStack(spacing: 6) {
            iconButton(volumeSymbol, localization.text(coordinator.isMuted ? "playback.unmute" : "playback.mute")) {
                Task { await coordinator.setMuted(!coordinator.isMuted) }
            }
            .accessibilityValue(localization.text(coordinator.isMuted ? "accessibility.muted" : "accessibility.notMuted"))
            Slider(value: Binding(
                get: { coordinator.playerVolume },
                set: { volume in Task { await coordinator.setPlayerVolume(volume) } }
            ), in: 0...1)
            .controlSize(.small)
            .frame(width: 84)
            .accessibilityLabel(localization.text("播放器音量"))
            .accessibilityValue(localization.format(
                "accessibility.volumePercent", localization.integer(Int((coordinator.playerVolume * 100).rounded()))
            ))
            .accessibilityHint(localization.text("调高或调低播放器音量，不会修改系统音量"))
        }
        .fixedSize()
    }

    private func playbackOptionsMenu(compact: Bool) -> some View {
        Menu {
            Button(localization.text("打开…"), action: openMedia)
            if compact {
                Divider()
                Button(localization.format("playback.seekBackward", localization.integer(Int(coordinator.seekStep)))) {
                    Task { await coordinator.skipBackward() }
                }.disabled(!canTogglePlayback)
                Button(localization.format("playback.seekForward", localization.integer(Int(coordinator.seekStep)))) {
                    Task { await coordinator.skipForward() }
                }.disabled(!canTogglePlayback)
                audioTrackMenu
            }
            Divider()
            Picker(localization.text("速度"), selection: Binding(
                get: { coordinator.playbackRate },
                set: { rate in Task { await coordinator.setPlaybackRate(rate) } }
            )) {
                ForEach(PlaybackControlsLayout.playbackRates, id: \.self) { rate in
                    Text(localization.playbackRate(rate)).tag(rate)
                }
            }
            Picker(localization.text("跳转"), selection: Binding(
                get: { coordinator.seekStep },
                set: { step in Task { await coordinator.setSeekStep(step) } }
            )) {
                ForEach(PlaybackControlsLayout.seekSteps, id: \.self) { step in
                    Text(PlaybackControlsLayout.seekStepLabel(step, localization: localization)).tag(step)
                }
            }
            Toggle(localization.text("ui.autoHide"), isOn: $chrome.autoHide)
            Divider()
            Button(localization.text("停止")) { Task { await coordinator.stop() } }
                .disabled(!hasMedia)
        } label: {
            PlayerMenuLabel(title: localization.text("ui.playbackOptions"), symbol: "ellipsis")
        }
        .playerMenu(localization.text("ui.playbackOptions"))
    }

    private func iconButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 28, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .help(title)
    }


    private var audioTrackMenu: some View {
        Menu {
            if coordinator.availableAudioTracks.isEmpty {
                Text("没有可用音轨")
            } else {
                ForEach(coordinator.availableAudioTracks) { track in
                    Button {
                        Task { await coordinator.selectAudioTrack(track.id) }
                    } label: {
                        if coordinator.trackSelection.audioTrackID == track.id {
                            Label(localization.audioTrackDisplayName(track), systemImage: "checkmark")
                        } else {
                            Text(localization.audioTrackDisplayName(track))
                        }
                    }
                }
            }
        } label: {
            PlayerMenuLabel(title: localization.text("选择音轨"), symbol: "waveform")
        }
        .playerMenu(localization.text("选择音轨"))
        .disabled(!hasMedia)
        .accessibilityValue(selectedAudioTrackName)
        .accessibilityHint("打开菜单后选择当前媒体的音轨")
    }

    private var subtitleMenu: some View {
        Menu {
            Button {
                Task { await coordinator.disableSubtitles() }
            } label: {
                if coordinator.trackSelection.subtitle == .off {
                    Label("关闭字幕", systemImage: "checkmark")
                } else {
                    Text("关闭字幕")
                }
            }
            ForEach(coordinator.availableEmbeddedSubtitleTracks) { track in
                Button {
                    Task { await coordinator.selectEmbeddedSubtitle(track.id) }
                } label: {
                        if coordinator.trackSelection.subtitle == .embedded(track.id) {
                            Label(localization.subtitleTrackDisplayName(track), systemImage: "checkmark")
                        } else {
                            Text(localization.subtitleTrackDisplayName(track))
                    }
                }
            }
            if let externalSubtitleName = coordinator.preferredExternalSubtitleName {
                Label(
                    coordinator.isPreferredExternalSubtitleActive
                        ? localization.format("subtitle.externalShort", externalSubtitleName)
                        : localization.format("subtitle.externalRelocationPending", externalSubtitleName),
                    systemImage: coordinator.isPreferredExternalSubtitleActive
                        ? "checkmark"
                        : "exclamationmark.triangle"
                )
            }
            Divider()
            Button("选择外部字幕…", action: openExternalSubtitle)
            if coordinator.currentExternalSubtitleReferenceID != nil {
                Button("重新定位外部字幕…", action: relocateExternalSubtitle)
            }
        } label: {
            PlayerMenuLabel(title: localization.text("选择字幕"), symbol: "captions.bubble")
        }
        .playerMenu(localization.text("选择字幕"))
        .disabled(!hasMedia)
        .accessibilityValue(selectedSubtitleName)
        .accessibilityHint("打开菜单后选择、关闭或重新定位字幕")
    }

    private var selectedAudioTrackName: String {
        guard let id = coordinator.trackSelection.audioTrackID else {
            return localization.text("track.automatic")
        }
        return coordinator.availableAudioTracks.first(where: { $0.id == id }).map(
            localization.audioTrackDisplayName
        )
            ?? localization.text("track.selectedUnavailable")
    }

    private var selectedSubtitleName: String {
        switch coordinator.trackSelection.subtitle {
        case .off:
            localization.text("subtitle.off")
        case let .embedded(id):
            coordinator.availableEmbeddedSubtitleTracks.first(where: { $0.id == id }).map(
                localization.subtitleTrackDisplayName
            )
                ?? localization.text("subtitle.selectedUnavailable")
        case .external:
            coordinator.preferredExternalSubtitleName.map {
                localization.format("subtitle.externalNamed", $0)
            } ?? localization.text("subtitle.external")
        }
    }

    private var noticeText: String? {
        PlaybackStatusText.trackNotice(coordinator.trackNotice, localization: localization)
    }

    @ViewBuilder
    private var playbackQualityNotice: some View {
        switch coordinator.playbackQualityNotice {
        case .none:
            EmptyView()
        case .softwareDecodingFallback:
            Label(
                "硬件解码初始化失败，正在用软件解码确认媒体质量。",
                systemImage: "gauge.with.dots.needle.33percent"
            )
            .font(.caption)
            .labelStyle(SemanticStatusLabelStyle(iconColor: .orange))
        case .softwareDecodingFallbackFor4K:
            Label(
                "硬件解码初始化失败；4K 已明确降级为软件解码，若播放不稳定请跳过或移除。",
                systemImage: "gauge.with.dots.needle.33percent"
            )
            .font(.caption)
            .labelStyle(SemanticStatusLabelStyle(iconColor: .orange))
        case .softwareDecodingFallbackRequiresFullQualityGate:
            Label(
                "硬件解码初始化失败，已改用软件解码；1080p 及以下仍须通过完整质量门槛。",
                systemImage: "checkmark.seal"
            )
            .font(.caption)
            .labelStyle(SemanticStatusLabelStyle(iconColor: .secondary))
        }
    }
}

struct AudioNowPlayingView: View {
    @ObservedObject var coordinator: PlaybackCoordinator
    let localization: AppLocalization
    let openMedia: () -> Void

    var body: some View {
        switch coordinator.playbackFailureNotice {
        case let .recovery(recovery):
            failure(recovery)
        case let .exhausted(failures):
            stage(image: "stop.circle", title: localization.text("ui.failedTitle"),
                  detail: localization.format("playback.exhausted", localization.integer(failures.count))) {
                openAction
            }
        case .none:
            if let media = coordinator.displayedMedia {
                if let info = coordinator.mediaPresentation {
                    if info.kind == .audio { audio(info) }
                } else if coordinator.state == .loading {
                    ProgressView(localization.text("playback.loading"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.background)
                } else if case .failed(let failure) = coordinator.state {
                    stage(image: "exclamationmark.triangle", title: localization.text("ui.failedTitle"),
                          detail: PlaybackStatusText.failure(failure, localization: localization)) {
                        openAction
                    }
                } else {
                    stage(image: "play.circle", title: media.url.deletingPathExtension().lastPathComponent,
                          detail: coordinator.position > 0 ? localization.text("ui.resumeDetail")
                              : localization.text("ui.waitForPlay"), offersPlayback: true) {
                        EmptyView()
                    }
                }
            } else {
                stage(image: "play.rectangle.on.rectangle", title: localization.text("ui.welcome"),
                      detail: localization.text("ui.welcomeDetail")) {
                    openAction
                }
            }
        }
    }

    private var openAction: some View {
        Button(action: openMedia) {
            HStack(spacing: 12) {
                Label(localization.text("ui.fileOpenAction"), systemImage: "folder")
                Text("⌘O").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .accessibilityLabel(localization.text("ui.fileOpenAction"))
    }

    @ViewBuilder
    private func audio(_ info: PlaybackMediaPresentation) -> some View {
        if info.hasArtwork {
            // 封面由视频画布显示，文字靠下沿避开主体。
            VStack {
                Spacer(minLength: 0)
                VStack(spacing: 4) {
                    Text(info.title).font(.title3.weight(.semibold))
                    if let artist = info.artist { Text(artist).font(.callout) }
                    if let album = info.album { Text(album).font(.caption) }
                }
                .lineLimit(1)
                .padding(.horizontal, 24)
                .padding(.bottom, 22)
                .padding(.top, 58)
                .frame(maxWidth: .infinity)
                .foregroundStyle(.white)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.85)],
                                           startPoint: .top, endPoint: .bottom))
            }
        } else {
            let credit = [info.artist, info.album].compactMap { $0 }.joined(separator: " · ")
            stage(image: "waveform", title: info.title,
                  detail: credit.isEmpty ? localization.text("ui.localAudio") : credit) {
                EmptyView()
            }
        }
    }

    private func failure(_ recovery: PlaybackFailureRecovery) -> some View {
        let reason = PlaybackStatusText.failure(recovery.failure, localization: localization)
        return stage(image: "exclamationmark.triangle", title: reason,
                     detail: recovery.mediaURL.lastPathComponent) {
            HStack(spacing: 10) {
                if recovery.actions.contains(.retry) {
                    Button("重试") { Task { await coordinator.retryPlaybackFailure() } }
                        .buttonStyle(.borderedProminent)
                }
                if recovery.actions.contains(.skip) {
                    Button("跳过") { Task { await coordinator.skipPlaybackFailure() } }
                }
                if recovery.actions.contains(.revealInFinder) {
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([recovery.mediaURL])
                    }
                }
                if recovery.actions.contains(.removeEntryFromList) {
                    Button("从列表移除", role: .destructive) {
                        Task { try? await coordinator.removeFailedEntry() }
                    }
                    .help("只移除应用内条目，不删除源文件")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localization.format("playback.failed", reason))
    }

    private func stage<Actions: View>(
        image: String, title: String, detail: String, offersPlayback: Bool = false,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        let buttons = actions()
        return GeometryReader { proxy in
            let small = proxy.size.height < 340
            VStack(spacing: small ? 14 : 22) {
                let symbol = Image(systemName: image)
                    .font(.system(size: small ? 34 : 50, weight: .light))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: small ? 68 : 96, height: small ? 68 : 96)
                    .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: small ? 18 : 25))
                if offersPlayback {
                    Button { Task { await coordinator.play() } } label: { symbol.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(localization.text("ui.playMedia"))
                        .help(localization.text("ui.playMedia"))
                } else {
                    symbol.accessibilityHidden(true)
                }
                VStack(spacing: 7) {
                    Text(title)
                        .font(.system(size: small ? 18 : 23, weight: .semibold))
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(detail).font(.body).foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                .multilineTextAlignment(.center)
                buttons
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}


struct NowPlayingListView: View {
    @ObservedObject var coordinator: PlaybackCoordinator
    let addMediaToPlaylist: (PlaylistID) -> Void
    let importFolderToPlaylist: (PlaylistID) -> Void
    let relocateMissingMedia: (LocalMediaReferenceID) -> Void
    let confirmMediaReplacement: (LocalMediaReferenceID) -> Void
    let cancelMediaReplacement: () -> Void
    let localization: AppLocalization
    @State private var playlistName = ""
    @State private var showSavedNotice = false
    @State private var showsTemporaryList = false
    @State private var nameAction: NameAction?
    @FocusState private var nameFieldFocused: Bool

    private enum NameAction: String, Identifiable {
        case create, save, rename
        var id: String { rawValue }
    }
    @State private var playlistAwaitingDeletion: PlaylistID?
    @State private var selectedEntryID: PlaylistEntryID?
    @State private var lastRemoval: SidebarRemoval?
    @State private var isRestoring = false

    private var visibleEntryIDs: [PlaylistEntryID] {
        browsedPlaylist?.entries.map(\.id) ?? coordinator.nowPlayingList.entries.map(\.id)
    }

    private var browsedPlaylist: Playlist? {
        guard !showsTemporaryList, let id = coordinator.browsingPlaylistID else { return nil }
        return coordinator.playlists.first(where: { $0.id == id })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(localization.text("ui.playlists")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Menu {
                    Button(localization.text("ui.newPlaylist")) { beginNameAction(.create) }
                    Button(localization.text("ui.saveNowPlaying")) { beginNameAction(.save) }
                        .disabled(coordinator.nowPlayingList.entries.isEmpty || coordinator.activePlaylistID != nil)
                } label: {
                    PlayerMenuLabel(title: localization.text("ui.newPlaylist"), symbol: "plus")
                }
                .playerMenu(localization.text("ui.newPlaylist"))
            }
            .padding(.leading, 16).padding(.trailing, 10).padding(.top, 9)
            playlistPicker.padding(.horizontal, 14).padding(.top, 6)
            if browsedPlaylist != nil {
                sourceSummary
            } else {
                Spacer().frame(height: 12)
            }
            Divider()
            if let playlist = browsedPlaylist {
                playlistEditor(playlist)
            } else {
                temporaryEntries
            }
            Divider()
            if let removal = lastRemoval {
                HStack(spacing: 10) {
                    Text(localization.format("ui.removed", removal.name))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button(localization.text("ui.undo")) {
                        isRestoring = true
                        Task {
                            defer { isRestoring = false }
                            do {
                                try await coordinator.undoRemoval(removal)
                                if lastRemoval?.id == removal.id { lastRemoval = nil }
                            } catch {
                                // 保留撤销入口，存储错误由下方提示显示。
                            }
                        }
                    }
                    .disabled(isRestoring)
                    .keyboardShortcut("z", modifiers: .command)
                    Button { lastRemoval = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(localization.text("ui.dismissRemoval"))
                }
                .font(.callout)
                .padding(.horizontal, 14).padding(.top, 10)
            }
            HStack {
                let count = browsedPlaylist?.entries.count ?? coordinator.nowPlayingList.entries.count
                if showSavedNotice, case let .saved(name) = coordinator.persistenceNotice {
                    Label(localization.format("playlist.savedAs", name), systemImage: "checkmark.circle")
                        .lineLimit(1).truncationMode(.middle)
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(count == 1 ? localization.text("ui.singleItem")
                         : localization.format("ui.itemCount", localization.integer(count)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let playlist = browsedPlaylist {
                    Button { addMediaToPlaylist(playlist.id) } label: {
                        Label(localization.text("添加…"), systemImage: "plus")
                    }.buttonStyle(.borderless)
                } else if !coordinator.nowPlayingList.entries.isEmpty {
                    Button(localization.text("ui.saveNowPlaying")) { beginNameAction(.save) }
                        .buttonStyle(.borderless)
                        .disabled(coordinator.activePlaylistID != nil)
                }
            }
            .padding(14)
            persistenceNotice.font(.caption).lineLimit(2).truncationMode(.middle)
            missingMediaStatus.font(.caption)
        }
        .frame(minWidth: 260, idealWidth: 300, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .leading) { Color(nsColor: .separatorColor).frame(width: 1) }
        .task(id: coordinator.persistenceNotice) {
            guard case .saved = coordinator.persistenceNotice else {
                showSavedNotice = false
                return
            }
            showSavedNotice = true
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { showSavedNotice = false }
        }
        .sheet(item: $nameAction) { action in nameSheet(action) }
        .onChange(of: coordinator.activePlaylistID) { _, id in
            lastRemoval = nil
            showsTemporaryList = id == nil
        }
        .onAppear {
            showsTemporaryList = coordinator.activePlaylistID == nil && coordinator.browsingPlaylistID == nil
            chooseInitialPlaylist()
        }
        .onChange(of: coordinator.playlists.map(\.id)) { _, _ in
            chooseInitialPlaylist()
        }
        .onChange(of: browsedPlaylist?.id) { _, _ in
            lastRemoval = nil
            selectedEntryID = browsedPlaylist?.currentEntryID
        }
        .onChange(of: coordinator.nowPlayingList.entries.first?.id) { _, firstID in
            if coordinator.activePlaylistID == nil, firstID != nil {
                showsTemporaryList = true
                selectedEntryID = nil
            }
        }
        .onChange(of: visibleEntryIDs) { _, entryIDs in
            if let removal = lastRemoval, removal.remainingIDs != entryIDs {
                lastRemoval = nil
            }
            if let selectedEntryID, !entryIDs.contains(selectedEntryID) {
                self.selectedEntryID = nil
            }
        }
        .alert(
            localization.text("ui.deletePlaylistTitle"),
            isPresented: Binding(
                get: { playlistAwaitingDeletion != nil },
                set: { if !$0 { playlistAwaitingDeletion = nil } }
            )
        ) {
            Button("取消", role: .cancel) {
                playlistAwaitingDeletion = nil
            }
            Button("删除", role: .destructive) {
                guard let id = playlistAwaitingDeletion else { return }
                playlistAwaitingDeletion = nil
                Task { try? await coordinator.deletePlaylist(id, confirmed: true) }
            }
        } message: {
            Text("当前媒体会继续播放，但结束后停止；该 Playlist 不会在重启后恢复。源文件不会被删除或修改。")
        }
        .alert(
            missingMediaAlertPresentation?.title ?? "",
            isPresented: Binding(
                get: { missingMediaAlertPresentation != nil },
                set: { isPresented in
                    if !isPresented {
                        coordinator.cancelMissingMediaRecovery()
                        cancelMediaReplacement()
                    }
                }
            )
        ) {
            switch coordinator.missingMediaNotice {
            case let .recoveryRequired(entryID, referenceID):
                Button("取消", role: .cancel) {}
                Button("重新定位…") { relocateMissingMedia(referenceID) }
                Button("从 Playlist 移除", role: .destructive) {
                    guard let playlistID = playlistID(containing: entryID) else { return }
                    Task { try? await coordinator.removeEntry(entryID, from: playlistID) }
                }
            case let .replacementConfirmationRequired(impact):
                Button("取消", role: .cancel) {}
                Button("替换并重置", role: .destructive) {
                    confirmMediaReplacement(impact.referenceID)
                }
            case .none, .noPlayableEntries:
                EmptyView()
            }
        } message: {
            Text(missingMediaAlertPresentation?.message ?? "")
        }
    }

    private var sourceName: String {
        coordinator.playlists.first { $0.id == coordinator.activePlaylistID }?.name
            ?? localization.text(coordinator.nowPlayingList.entries.isEmpty ? "ui.nowPlaying" : "ui.temporary")
    }

    private var browsingOtherList: Bool {
        browsedPlaylist?.id != coordinator.activePlaylistID
    }

    private func browse(_ id: PlaylistID?) {
        showsTemporaryList = id == nil
        if let id { coordinator.browsePlaylist(id) }
    }

    private var playlistPicker: some View {
        let title = localization.text("ui.choosePlaylist")
        let selection = Binding<PlaylistID?>(get: { browsedPlaylist?.id }, set: browse)
        return Picker(title, selection: selection) {
            if coordinator.activePlaylistID == nil {
                Text(sourceName).tag(nil as PlaylistID?)
            }
            ForEach(coordinator.playlists) { playlist in
                Text(playlist.name).lineLimit(1).truncationMode(.middle).tag(Optional(playlist.id))
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(title)
        .accessibilityValue(localization.list([
            browsedPlaylist?.name ?? sourceName,
            localization.text(browsingOtherList ? "playlist.browsing" : "playlist.selected")
        ]))
    }

    private var sourceSummary: some View {
        HStack(spacing: 6) {
            if browsingOtherList, !coordinator.nowPlayingList.entries.isEmpty {
                Text(localization.text("ui.activeSource"))
                Text(sourceName).lineLimit(1).truncationMode(.middle)
            } else if let playlist = browsedPlaylist {
                let order = playlist.playbackOrder == .random ? "随机" : "顺序"
                let repeatText = switch playlist.repeatMode {
                case .none: "不重复"
                case .playlist: "列表循环"
                case .entry: "单条循环"
                }
                Image(systemName: playlist.playbackOrder == .random ? "shuffle" : "arrow.down")
                    .accessibilityHidden(true)
                Text(localization.text(order) + " · " + localization.text(repeatText))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if browsingOtherList, !coordinator.nowPlayingList.entries.isEmpty {
                Button { browse(coordinator.activePlaylistID) } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 24, height: 26)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(localization.text("ui.jumpToPlaying"))
                .accessibilityValue(sourceName)
                .help(localization.text("ui.jumpToPlaying") + " · " + sourceName)
            }
            if let playlist = browsedPlaylist {
                Menu {
                    Button(localization.text("添加…")) { addMediaToPlaylist(playlist.id) }
                    Button(localization.text("导入文件夹…")) { importFolderToPlaylist(playlist.id) }
                    Divider()
                    Picker(localization.text("播放顺序"), selection: Binding(
                        get: { playlist.playbackOrder },
                        set: { order in Task { try? await coordinator.setPlaybackOrder(order, for: playlist.id) } }
                    )) {
                        Text(localization.text("顺序")).tag(PlaybackOrder.sequential)
                        Text(localization.text("随机")).tag(PlaybackOrder.random)
                    }
                    Picker(localization.text("重复方式"), selection: Binding(
                        get: { playlist.repeatMode },
                        set: { mode in Task { try? await coordinator.setRepeatMode(mode, for: playlist.id) } }
                    )) {
                        Text(localization.text("不重复")).tag(PlaylistRepeatMode.none)
                        Text(localization.text("列表循环")).tag(PlaylistRepeatMode.playlist)
                        Text(localization.text("单条循环")).tag(PlaylistRepeatMode.entry)
                    }
                    Divider()
                    Button(localization.text("重命名")) { beginNameAction(.rename) }
                    Button(localization.text("删除 Playlist"), role: .destructive) {
                        playlistAwaitingDeletion = playlist.id
                    }
                } label: {
                    PlayerMenuLabel(title: localization.text("ui.listOptions"), symbol: "ellipsis")
                }
                .playerMenu(localization.text("ui.listOptions"))
            }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(minHeight: 32)
        .padding(.leading, 16).padding(.trailing, 10)
        .padding(.vertical, 3)
    }

    private func playlistEditor(_ playlist: Playlist) -> some View {
        VStack(spacing: 0) {
            if playlist.entries.isEmpty {
                emptyList
            } else {
                List(Array(playlist.entries.enumerated()), id: \.element.id, selection: $selectedEntryID) { index, entry in
                    let url = URL(fileURLWithPath: entry.media.lastKnownPath)
                    let options = localization.format("ui.entryOptions", url.lastPathComponent)
                    HStack(spacing: 2) {
                        mediaRow(url: url, index: index, presentation: entryPresentation(for: entry, in: playlist))
                        Menu { entryActions(entry, playlist: playlist, index: index) } label: {
                            PlayerMenuLabel(title: options, symbol: "ellipsis")
                        }
                        .playerMenu(options)
                    }
                        .tag(entry.id)
                        .onTapGesture(count: 2) { playEntry(entry.id, playlist: playlist.id) }
                        .contextMenu { entryActions(entry, playlist: playlist, index: index) }
                        .accessibilityAction(named: Text(localization.text("播放"))) {
                            playEntry(entry.id, playlist: playlist.id)
                        }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 80)
                .onKeyPress(.return) {
                    guard let id = selectedEntryID else { return .ignored }
                    playEntry(id, playlist: playlist.id)
                    return .handled
                }
            }
            if coordinator.detachedNowPlayingEntry != nil {
                Label(localization.text("当前媒体是脱离列表的播放项"), systemImage: "link")
                    .font(.caption).foregroundStyle(.secondary).padding(12)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var temporaryEntries: some View {
        Group {
            if coordinator.nowPlayingList.entries.isEmpty {
                emptyList
            } else {
                List(Array(coordinator.nowPlayingList.entries.enumerated()), id: \.element.id, selection: $selectedEntryID) { index, entry in
                    let options = localization.format("ui.entryOptions", entry.media.url.lastPathComponent)
                    HStack(spacing: 2) {
                        mediaRow(url: entry.media.url, index: index,
                                 presentation: rowPresentation(
                                    id: entry.id, current: coordinator.nowPlayingList.currentIndex == index,
                                    missing: entry.isMediaMissing, resumePosition: entry.resumePosition
                                 ))
                        Menu {
                            temporaryActions(entry)
                        } label: {
                            PlayerMenuLabel(title: options, symbol: "ellipsis")
                        }
                        .playerMenu(options)
                    }
                        .tag(entry.id)
                        .onTapGesture(count: 2) {
                            Task { await coordinator.playNowPlayingEntry(entry.id) }
                        }
                        .contextMenu {
                            temporaryActions(entry)
                        }
                        .accessibilityAction(named: Text(localization.text("播放"))) {
                            Task { await coordinator.playNowPlayingEntry(entry.id) }
                        }
                }
                .listStyle(.sidebar).scrollContentBackground(.hidden)
                .onKeyPress(.return) {
                    guard let id = selectedEntryID else { return .ignored }
                    Task { await coordinator.playNowPlayingEntry(id) }
                    return .handled
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyList: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note.list").font(.system(size: 26, weight: .light))
            Text(localization.text(browsedPlaylist == nil ? "ui.emptyQueue" : "ui.emptyList"))
                .font(.system(size: 13, weight: .medium))
            Text(localization.text(browsedPlaylist == nil ? "ui.emptyQueueDetail" : "ui.emptyListDetail"))
                .font(.caption).multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary).padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func mediaRow(url: URL, index: Int, presentation: PlaylistEntryPresentation) -> some View {
        let current = presentation.current
        let selected = presentation.selected
        let detail = [url.pathExtension.uppercased(), presentation.detail].filter { !$0.isEmpty }.joined(separator: " · ")
        return HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 7)
                    .fill(current ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05))
                let audio = UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true
                Image(systemName: audio && presentation.symbol == "play.rectangle" ? "music.note" : presentation.symbol)
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? Color.primary : presentation.color)
            }
            .frame(width: 33, height: 36).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(.system(size: 12, weight: current ? .semibold : .regular))
                    .lineLimit(1).truncationMode(.middle)
                if !detail.isEmpty {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 2)
            if current {
                Text(localization.text("当前")).font(.system(size: 10, weight: .medium))
                    .foregroundStyle(selected ? Color.primary : Color.accentColor)
            } else {
                Text(String(format: "%02d", index + 1))
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 5)
        .background(current && !selected ? Color.accentColor.opacity(0.08) : .clear,
                    in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .help(url.lastPathComponent)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(url.lastPathComponent)
        .accessibilityValue(presentation.accessibilityValue)
    }

    @ViewBuilder
    private func entryActions(_ entry: PlaylistEntry, playlist: Playlist, index: Int) -> some View {
        Button(localization.text("播放")) { playEntry(entry.id, playlist: playlist.id) }
        Divider()
        Button(localization.text("上移")) {
            Task { try? await coordinator.moveEntry(entry.id, in: playlist.id, to: index - 1) }
        }.disabled(index == 0)
        Button(localization.text("下移")) {
            Task { try? await coordinator.moveEntry(entry.id, in: playlist.id, to: index + 1) }
        }.disabled(index == playlist.entries.count - 1)
        Button(localization.text("刻意重复添加")) {
            Task { _ = try? await coordinator.duplicateEntry(entry.id, in: playlist.id) }
        }
        Divider()
        removeButton(entry.id, in: playlist.id)
    }

    @ViewBuilder
    private func temporaryActions(_ entry: NowPlayingEntry) -> some View {
        Button(localization.text("播放")) { Task { await coordinator.playNowPlayingEntry(entry.id) } }
        Divider()
        removeButton(entry.id, in: nil)
    }

    private func removeButton(_ id: PlaylistEntryID, in playlistID: PlaylistID?) -> some View {
        Button(localization.text("从列表移除"), role: .destructive) {
            Task {
                if let removal = try? await coordinator.removeFromSidebar(id, in: playlistID),
                   removal.playlistID == browsedPlaylist?.id {
                    lastRemoval = removal
                }
            }
        }
        .help(localization.text("只移除应用内条目，不删除源文件"))
    }

    private func playEntry(_ id: PlaylistEntryID, playlist: PlaylistID) {
        selectedEntryID = id
        Task { try? await coordinator.playEntry(id, in: playlist) }
    }

    private func beginNameAction(_ action: NameAction) {
        playlistName = action == .rename ? browsedPlaylist?.name ?? "" : ""
        nameAction = action
    }

    private func nameSheet(_ action: NameAction) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(localization.text(action == .rename ? "重命名" : action == .save ? "ui.saveNowPlaying" : "ui.newPlaylist"))
                .font(.title3.weight(.semibold))
            TextField(localization.text("Playlist 名称"), text: $playlistName)
                .textFieldStyle(.roundedBorder).focused($nameFieldFocused)
                .onSubmit { submitName(action) }
            persistenceNotice.font(.caption)
            HStack {
                Spacer()
                Button(localization.text("取消")) { nameAction = nil }.keyboardShortcut(.cancelAction)
                Button(localization.text(action == .rename ? "重命名" : action == .save ? "存储当前" : "创建")) {
                    submitName(action)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(width: 320)
        .onAppear { nameFieldFocused = true }
    }

    private func submitName(_ action: NameAction) {
        guard !playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task {
            do {
                switch action {
                case .create:
                    let playlist = try await coordinator.createPlaylist(named: playlistName)
                    coordinator.browsePlaylist(playlist.id)
                case .save:
                    _ = try await coordinator.saveNowPlayingList(as: playlistName)
                case .rename:
                    guard let id = browsedPlaylist?.id else { return }
                    try await coordinator.renamePlaylist(id: id, to: playlistName)
                }
                showsTemporaryList = false
                nameAction = nil
            } catch {
                // 协调层通过 persistenceNotice 呈现错误，保留名称供用户修正。
            }
        }
    }

    private struct PlaylistEntryPresentation {
        let current: Bool
        let selected: Bool
        let symbol: String
        let color: Color
        let detail: String
        let accessibilityValue: String
    }

    private func entryPresentation(for entry: PlaylistEntry, in playlist: Playlist) -> PlaylistEntryPresentation {
        let queue = coordinator.nowPlayingList
        let current = coordinator.activePlaylistID == playlist.id && queue.currentIndex.map {
            queue.entries.indices.contains($0) && queue.entries[$0].id == entry.id
        } == true
        return rowPresentation(
            id: entry.id, current: current, missing: entry.media.availability == .missing,
            resumePosition: entry.resumePosition, bookmarked: playlist.currentEntryID == entry.id,
            unavailable: playlist.randomRound?.unavailableEntryIDs.contains(entry.id) == true
        )
    }

    private func rowPresentation(
        id: PlaylistEntryID, current: Bool, missing: Bool, resumePosition: TimeInterval?,
        bookmarked: Bool = false, unavailable: Bool = false
    ) -> PlaylistEntryPresentation {
        let selected = selectedEntryID == id
        var statuses: [String] = []
        if selected { statuses.append(localization.text("playlist.selected")) }
        if bookmarked { statuses.append(localization.text("playlist.currentItem")) }
        if current { statuses.append(localization.text("playlist.currentPlayback")) }
        let appearance: (String, Color, String)
        if missing {
            appearance = ("exclamationmark.triangle.fill", .orange, localization.text("playlist.fileMissing"))
        } else if current, case .failed = coordinator.state {
            appearance = ("xmark.octagon.fill", .red, localization.text("playlist.unavailable"))
        } else if unavailable && !current {
            appearance = ("xmark.octagon.fill", .red, localization.text("playlist.unavailable"))
        } else if current {
            let status = PlaybackStatusText.status(for: coordinator.state, localization: localization)
            appearance = (coordinator.state == .playing ? "waveform" : "play.fill", .accentColor, status)
        } else {
            let saved = resumePosition.flatMap { $0 > 0 ? localization.format("ui.savedPosition", localization.mediaDuration($0)) : nil }
            appearance = (bookmarked ? "bookmark.fill" : "play.rectangle", .secondary, saved ?? "")
        }
        if !appearance.2.isEmpty { statuses.append(appearance.2) }
        return PlaylistEntryPresentation(
            current: current, selected: selected, symbol: appearance.0, color: appearance.1,
            detail: appearance.2, accessibilityValue: localization.list(statuses)
        )
    }

    private func chooseInitialPlaylist() {
        if let browsingID = coordinator.browsingPlaylistID,
           coordinator.playlists.contains(where: { $0.id == browsingID }) {
            selectedEntryID = browsedPlaylist?.currentEntryID
            return
        }
        if let id = coordinator.activePlaylistID ?? coordinator.playlists.first?.id {
            coordinator.browsePlaylist(id)
        }
    }

    private struct MissingMediaAlertPresentation {
        let title: String
        let message: String
    }

    private var missingMediaAlertPresentation: MissingMediaAlertPresentation? {
        switch coordinator.missingMediaNotice {
        case let .recoveryRequired(entryID, _):
            let name = coordinator.playlists.lazy.flatMap(\.entries)
                .first(where: { $0.id == entryID })
                .map { URL(fileURLWithPath: $0.media.lastKnownPath).lastPathComponent }
                ?? localization.text("media.selectedFile")
            return MissingMediaAlertPresentation(
                title: localization.text("missingMedia.title"),
                message: localization.format("missingMedia.message", name)
            )
        case let .replacementConfirmationRequired(impact):
            return MissingMediaAlertPresentation(
                title: localization.text("replacement.title"),
                message: localization.format(
                    "replacement.message",
                    localization.integer(impact.affectedPlaylistCount),
                    localization.integer(impact.affectedEntryCount)
                )
            )
        case .none, .noPlayableEntries:
            return nil
        }
    }

    private func playlistID(containing entryID: PlaylistEntryID) -> PlaylistID? {
        coordinator.playlists.first(where: { playlist in
            playlist.entries.contains(where: { $0.id == entryID })
        })?.id
    }

    @ViewBuilder
    private var persistenceNotice: some View {
        switch coordinator.persistenceNotice {
        case .none, .saved:
            EmptyView()
        case let .nameAlreadyExists(name):
            Label(localization.format("playlist.nameExists", name), systemImage: "exclamationmark.triangle.fill")
                .labelStyle(SemanticStatusLabelStyle(iconColor: .orange))
                .padding(.horizontal, 14).padding(.bottom, 10)
        case let .failed(message):
            Label(message, systemImage: "xmark.octagon.fill")
                .labelStyle(SemanticStatusLabelStyle(iconColor: .red))
                .padding(.horizontal, 14).padding(.bottom, 10)
        }
    }

    @ViewBuilder
    private var missingMediaStatus: some View {
        if case let .noPlayableEntries(missingCount) = coordinator.missingMediaNotice {
            Label(
                localization.format(
                    "accessibility.noPlayableEntries",
                    localization.integer(missingCount)
                ),
                systemImage: "exclamationmark.triangle.fill"
            )
            .labelStyle(SemanticStatusLabelStyle(iconColor: .orange))
        }
    }
}

private struct SemanticStatusLabelStyle: LabelStyle {
    let iconColor: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon
                .foregroundStyle(iconColor)
            configuration.title
                .foregroundStyle(.primary)
        }
    }
}

struct PlaybackHostingRoot<Content: View>: View {
    let content: Content
    @ObservedObject var preferences: DisplayAccessibilityPreferences
    let localization: AppLocalization

    var body: some View {
        content
            .environment(\.locale, localization.presentationLocale)
            .transaction { transaction in
                guard preferences.isReduceMotionEnabled else { return }
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
    }
}
