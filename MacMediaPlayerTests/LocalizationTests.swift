import Foundation
import Testing
@testable import MacMediaPlayer

@MainActor
@Suite("应用本地化与区域格式")
struct LocalizationTests {
    @Test("播放列表分别标注当前媒体、键盘选中项和续播位置")
    func playlistRowStatus() {
        let chinese = AppLocalization(languageIdentifier: "zh-Hans")
        let paused = PlaylistEntryPresentation(
            state: .paused, selected: false, missing: false, resumePosition: 75,
            isCompleted: false, bookmarked: true, localization: chinese
        )
        #expect(paused.symbol == "pause.fill")
        #expect(paused.detail(fileExtension: "m4a", index: 0) == "当前 · 已暂停 · M4A")
        #expect(paused.accessibilityValue == chinese.list(["当前媒体", "已暂停"]))

        let selected = PlaylistEntryPresentation(
            state: nil, selected: true, missing: false, resumePosition: 75,
            isCompleted: false, localization: chinese
        )
        #expect(selected.detail(fileExtension: "mov", index: 1) == "02 · MOV · 上次停在 1:15")
        #expect(selected.accessibilityValue == chinese.list(["已选中", "上次停在 1:15"]))

        let missing = PlaylistEntryPresentation(
            state: .stopped, selected: false, missing: true, resumePosition: 75,
            isCompleted: false, localization: AppLocalization(languageIdentifier: "en")
        )
        #expect(missing.symbol == "exclamationmark.triangle.fill")
        #expect(missing.detail(fileExtension: "", index: 4) == "Current · File missing")
    }

    @Test("侧栏文字和旁白只提示有效的续播位置", arguments: ["zh-Hans", "en"])
    func playlistRowOnlyOffersValidResume(language: String) {
        let localization = AppLocalization(languageIdentifier: language)
        func row(_ seconds: TimeInterval, completed: Bool = false) -> PlaylistEntryPresentation {
            PlaylistEntryPresentation(
                state: nil, selected: false, missing: false, resumePosition: seconds,
                isCompleted: completed, localization: localization
            )
        }
        #expect(row(10).detail(fileExtension: "wav", index: 1) == "02 · WAV")
        #expect(row(10).accessibilityValue.isEmpty)
        #expect(row(42, completed: true).detail(fileExtension: "wav", index: 1) == "02 · WAV")
        #expect(row(42, completed: true).accessibilityValue.isEmpty)
        #expect(row(10.001).detail(fileExtension: "wav", index: 1).contains("0:10"))
        #expect(row(10.001).accessibilityValue.contains("0:10"))
    }

    @Test("简体中文、英文和不支持语言从同一资源解析且回退英文")
    func resolvesSupportedLanguagesAndFallsBackToEnglish() {
        let chinese = AppLocalization(
            languageIdentifier: "zh-Hans",
            locale: Locale(identifier: "zh_CN")
        )
        let english = AppLocalization(
            languageIdentifier: "en",
            locale: Locale(identifier: "en_US")
        )
        let unsupported = AppLocalization(
            languageIdentifier: "fr",
            locale: Locale(identifier: "fr_FR")
        )

        #expect(chinese.text("menu.file") == "文件")
        #expect(english.text("menu.file") == "File")
        #expect(unsupported.text("menu.file") == "File")
        #expect(
            english.format("accessibility.currentEntry", "夜航.mp4", 2, 12)
                == "Current Playlist entry: 夜航.mp4, entry 2 of 12"
        )
        #expect(english.format("playlist.savedAs", "夜航 Playlist") == "Saved as 夜航 Playlist")
    }

    @Test("按 App 语言偏好优先于 Bundle 的系统首选语言")
    func prefersPerApplicationLanguage() {
        let english = AppLocalization(
            locale: Locale(identifier: "zh_CN"),
            applicationLanguages: ["en-CN", "zh-Hans-CN"]
        )

        #expect(english.languageIdentifier == "en")
        #expect(english.text("menu.file") == "File")
    }

    @Test("英文替换警告分别列出受影响的列表与条目数量", arguments: [1, 3])
    func englishReplacementImpact(entryCount: Int) {
        let english = AppLocalization(languageIdentifier: "en", locale: Locale(identifier: "en_US"))
        let message = english.format(
            "replacement.message",
            english.integer(1),
            english.integer(entryCount)
        )

        #expect(message.contains("Affected Playlists (1)"))
        #expect(message.contains("Related entries (\(entryCount))"))
    }

    @Test("数量与日期时间遵循区域而媒体时长保持无歧义")
    func appliesRegionalFormatsWithoutAmbiguousMediaDuration() throws {
        let date = try #require(
            ISO8601DateFormatter().date(from: "2026-01-02T15:04:00Z")
        )
        let unitedStates = AppLocalization(
            languageIdentifier: "en",
            locale: Locale(identifier: "en_US")
        )
        let germany = AppLocalization(
            languageIdentifier: "en",
            locale: Locale(identifier: "de_DE")
        )
        let englishInChina = AppLocalization(
            languageIdentifier: "en",
            locale: Locale(identifier: "zh_CN")
        )
        let unitedStatesWithTwentyFourHourClock = AppLocalization(
            languageIdentifier: "en",
            locale: Locale(identifier: "en_US@hours=h23")
        )

        #expect(unitedStates.integer(1_234) == "1,234")
        #expect(germany.integer(1_234) == "1.234")
        #expect(germany.playbackRate(1.25) == "1,25×")
        #expect(germany.list(["Title", "Artist", "Album"]) == "Title, Artist, and Album")
        #expect(unitedStates.dateTime(date, timeZone: .gmt) == "1/2/26, 3:04 PM")
        #expect(germany.dateTime(date, timeZone: .gmt) == "02.01.26, 15:04")
        #expect(englishInChina.dateTime(date, timeZone: .gmt) == "2026/1/2, 15:04")
        #expect(
            unitedStatesWithTwentyFourHourClock.dateTime(date, timeZone: .gmt)
                == "1/2/26, 15:04"
        )
        #expect(unitedStates.mediaDuration(3_723) == "1:02:03")
        #expect(germany.mediaDuration(3_723) == "1:02:03")
    }

    @Test("定位后画面与旁白按毫秒精度判定整秒，差一毫秒时仍显示上一秒")
    func timeAtTheSeekBoundary() {
        let english = AppLocalization(languageIdentifier: "en")
        #expect(english.mediaDuration(69.99999999999997) == "1:10")
        #expect(english.spokenDuration(69.99999999999997) == "1 min 10 sec")
        // 实机 48 kHz 音频定位到 58 秒后，解码器返回的位置相差三个采样点。
        #expect(english.mediaDuration(57.9999375) == "0:58")
        #expect(english.spokenDuration(57.9999375) == "58 sec")
        #expect(english.mediaDuration(59.9999375) == "1:00")
        #expect(english.mediaDuration(59.9994) == "0:59")
        #expect(english.spokenDuration(59.999) == "59 sec")
        #expect(english.spokenDuration(0) == "0 sec")
        #expect(english.mediaDuration(69.999) == "1:09")
        #expect(english.mediaDuration(3_600.0.nextDown) == "1:00:00")
    }

    @Test("本地音频用干净的曲名和实际文件信息展示无封面内容，保留真实标签")
    func presentsLocalAudioMetadata() {
        let local = AppLocalization(languageIdentifier: "zh-Hans")
        let file = URL(fileURLWithPath: "/tmp/清晨.演奏版.wav")
        let plain = local.audioSummary(
            PlaybackMediaPresentation(kind: .audio, title: ""),
            url: file, duration: 180
        )
        #expect(plain.title == "清晨.演奏版")
        #expect(plain.credits.isEmpty)
        #expect(plain.fileInfo == "WAV · 3:00")
        let sameName = local.audioSummary(
            PlaybackMediaPresentation(kind: .audio, title: file.lastPathComponent),
            url: file, duration: 180
        )
        #expect(sameName.title == "清晨.演奏版.wav")
        #expect(AppLocalization.mediaTitle("  清晨.wav  ", url: file) == "  清晨.wav  ")
        #expect(AppLocalization.mediaTitle("  \n", url: file) == "清晨.演奏版")

        let tagged = local.audioSummary(
            PlaybackMediaPresentation(kind: .audio, title: "夜空.wav", artist: " 云舟 ", album: "海岛"),
            url: file, duration: 0
        )
        #expect(tagged.title == "夜空.wav")
        #expect(tagged.credits == "云舟 · 海岛")
        #expect(tagged.fileInfo == "WAV")
    }

    @Test("英文播放选项菜单提供完整的速度和跳转步长")
    func englishPlaybackOptions() {
        let english = AppLocalization(
            languageIdentifier: "en",
            locale: Locale(identifier: "en_US")
        )

        #expect(PlaybackControlsLayout.seekSteps.map {
            PlaybackControlsLayout.seekStepLabel($0, localization: english)
        } == ["5 sec", "10 sec", "30 sec"])
        #expect(PlaybackControlsLayout.playbackRates.map(english.playbackRate) ==
                ["0.5×", "1×", "1.25×", "1.5×", "2×"])
    }

    @Test("中英文资源键完全对应并覆盖核心路径、错误与辅助功能文案")
    func localizationResourcesRemainAuditableAndInSync() throws {
        let english = try resourceEntries(languageIdentifier: "en")
        let chinese = try resourceEntries(languageIdentifier: "zh-Hans")

        #expect(Set(english.keys) == Set(chinese.keys))
        #expect(english.count >= 185)
        #expect(english["播放"] == "Play")
        #expect(english["missingMedia.title"] == "File Missing")
        #expect(english["accessibility.playbackCanvas"] == "Current media playback area")
        #expect(chinese["播放"] == "播放")
        #expect(chinese["missingMedia.title"] == "文件缺失")
        #expect(chinese["accessibility.playbackCanvas"] == "当前媒体播放区域")
    }

    private func resourceEntries(languageIdentifier: String) throws -> [String: String] {
        let bundle = Bundle(for: LocalizationBundleToken.self)
        let path = try #require(bundle.path(
            forResource: languageIdentifier,
            ofType: "lproj"
        ))
        let data = try Data(contentsOf: URL(fileURLWithPath: path).appending(
            path: "Localizable.strings"
        ))
        return try #require(
            PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: String]
        )
    }
}
