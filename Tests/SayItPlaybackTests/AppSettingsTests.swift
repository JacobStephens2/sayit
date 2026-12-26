import Foundation
import SayItCore
import SayItProtocol
import Testing
@testable import SayIt

@Suite("App settings")
struct AppSettingsTests {
    @Test("A Boolean quota disables size-based eviction")
    @MainActor
    func restoresBooleanHistoryQuotaSafely() throws {
        let suiteName = "SayItTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "historyQuota")

        let settings = AppSettings(defaults: defaults)
        #expect(settings.backendSnapshot().historyQuotaBytes == Int64.max)
        defaults.set(1, forKey: "historyQuota")
        #expect(AppSettings(defaults: defaults).historyQuotaBytes == 1)
    }

    @Test("Invalid local preferences are repaired on load and refused on change")
    @MainActor
    func protectsPlaybackAndHistoryPreferences() throws {
        let suiteName = "SayItTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(Double.infinity, forKey: "rewindInterval")
        defaults.set(-10.0, forKey: "forwardInterval")
        defaults.set(-1, forKey: "historyQuota")
        defaults.set(Double.nan, forKey: "modelUnloadDelaySeconds")

        let settings = AppSettings(defaults: defaults)
        #expect(settings.rewindInterval == 15)
        #expect(settings.forwardInterval == 30)
        #expect(settings.historyQuotaBytes == Int64.max)
        #expect(settings.modelUnloadDelaySeconds == 600)

        settings.rewindInterval = 7
        settings.forwardInterval = 42
        settings.historyQuotaBytes = 123
        settings.modelUnloadDelaySeconds = 0
        var changes = 0
        settings.onBackendChange = { changes += 1 }
        settings.rewindInterval = .nan
        settings.forwardInterval = 61
        settings.historyQuotaBytes = 0
        settings.modelUnloadDelaySeconds = .infinity
        #expect(changes == 0)
        #expect(settings.rewindInterval == 7)
        #expect(settings.forwardInterval == 42)
        #expect(settings.historyQuotaBytes == 123)
        #expect(settings.modelUnloadDelaySeconds == 0)
        #expect(AppSettings(defaults: defaults).backendSnapshot() == settings.backendSnapshot())
    }

    @Test("Clipboard and selection shortcuts have distinct defaults")
    @MainActor
    func shortcutDefaultsAreDistinct() throws {
        let suiteName = "SayItTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let settings = AppSettings(defaults: defaults)

        #expect(settings.globalShortcut != settings.selectionShortcut)
        #expect(settings.globalShortcut.displayName == "⌃⌥V")
        #expect(settings.selectionShortcut.displayName == "⌃⌥S")
    }

    @Test("Selection shortcut persists independently")
    @MainActor
    func selectionShortcutPersists() throws {
        let suiteName = "SayItTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: defaults)

        settings.selectionShortcutKeyCode = 17
        settings.selectionShortcutModifiers = 3_840
        settings.selectionShortcutKeyLabel = "T"

        let restored = AppSettings(defaults: defaults)
        #expect(restored.selectionShortcut.keyCode == 17)
        #expect(restored.selectionShortcut.carbonModifiers == 3_840)
        #expect(restored.selectionShortcut.keyLabel == "T")
        #expect(restored.globalShortcut == GlobalShortcut.defaultShortcut)
    }

    @Test("Speaking pace persists as a typed setting")
    @MainActor
    func speakingPacePersists() throws {
        let suiteName = "SayItTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let settings = AppSettings(defaults: defaults)
        #expect(settings.speakingPace == .natural)

        settings.speakingPace = .fast

        let restoredSettings = AppSettings(defaults: defaults)
        #expect(restoredSettings.speakingPace == .fast)
    }

    @Test("Silent playback volume persists")
    @MainActor
    func silentPlaybackVolumePersists() throws {
        let suiteName = "SayItTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let settings = AppSettings(defaults: defaults)
        #expect(settings.volume == 1)

        settings.volume = 0

        let restoredSettings = AppSettings(defaults: defaults)
        #expect(restoredSettings.volume == 0)
    }

    @Test("Voice selections persist independently for each model")
    @MainActor
    func voiceSelectionsPersistPerModel() throws {
        let suiteName = "SayItTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let profileID = UUID()
        let settings = AppSettings(defaults: defaults)

        settings.voiceSelections["qwen3-06b-base-8bit"] = .automaticStable
        settings.voiceSelections["omnivoice"] = .profile(profileID)

        let restored = AppSettings(defaults: defaults)
        #expect(
            restored.voiceSelection(for: ModelID("qwen3-06b-base-8bit"))
                == .automaticStable
        )
        #expect(
            restored.voiceSelection(for: ModelID("omnivoice"))
                == .profile(profileID)
        )
    }

    @Test("Model selection uses the dedicated backend command")
    @MainActor
    func modelSelectionDoesNotScheduleSettingsPush() throws {
        let suiteName = "SayItTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: defaults)
        var backendChangeCount = 0
        settings.onBackendChange = {
            backendChangeCount += 1
        }

        settings.activeModelID = ModelID("qwen3-06b-base-8bit")

        #expect(backendChangeCount == 0)
        #expect(
            defaults.string(forKey: "activeModelID")
                == "qwen3-06b-base-8bit"
        )

        settings.speakingPace = .fast
        #expect(backendChangeCount == 1)
    }

    @Test("Advanced settings can be reset to defaults")
    @MainActor
    func advancedSettingsResetToDefaults() throws {
        let suiteName = "SayItTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: defaults)
        let expected = BackendSettingsSnapshot()

        settings.chunkCharacterTarget = 1
        settings.chunkDelaySeconds = 1
        settings.paragraphPauseSeconds = 1
        settings.modelUnloadDelaySeconds = 60
        settings.showLyricsBlockSeparators = true
        settings.resetAdvancedSettings()

        #expect(
            settings.chunkCharacterTarget == expected.chunkCharacterTarget
        )
        #expect(settings.chunkDelaySeconds == expected.chunkDelaySeconds)
        #expect(
            settings.paragraphPauseSeconds == expected.paragraphPauseSeconds
        )
        #expect(
            settings.modelUnloadDelaySeconds
                == expected.modelUnloadDelaySeconds
        )
        #expect(settings.showLyricsBlockSeparators == false)
    }

    @Test("Lyrics block separators are off by default and persist")
    @MainActor
    func lyricsBlockSeparatorPreferencePersists() throws {
        let suiteName = "SayItTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: defaults)

        #expect(settings.showLyricsBlockSeparators == false)

        settings.showLyricsBlockSeparators = true

        let restored = AppSettings(defaults: defaults)
        #expect(restored.showLyricsBlockSeparators == true)
    }
}
