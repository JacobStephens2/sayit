import Foundation
import SayItCore
import SayItProtocol
import Testing
@testable import SayItBackend

@MainActor
@Suite("Backend settings storage")
struct BackendSettingsStoreTests {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: UUID().uuidString,
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }

    @Test("Unreadable saved numbers preserve unrelated settings and disable quota eviction")
    func recoversUnreadableNumbers() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data("""
        {
          "rewindInterval": "NaN",
          "forwardInterval": 42,
          "historyQuotaBytes": 9223372036854775808,
          "modelUnloadDelaySeconds": "Infinity",
          "retentionPeriod": "forever"
        }
        """.utf8)
        try data.write(to: directory.appending(path: "Backend Settings.json"))

        let restored = BackendSettingsStore(directory: directory).value
        #expect(restored.rewindInterval == 15)
        #expect(restored.forwardInterval == 42)
        #expect(restored.modelUnloadDelaySeconds == 600)
        #expect(restored.historyQuotaBytes == Int64.max)
        #expect(restored.retentionPeriod == "forever")
        #expect(throws: (any Error).self) {
            try JSONDecoder.sayIt.decode(BackendSettingsSnapshot.self, from: data)
        }
    }

    @Test("Loading invalid settings restores safe values and preserves other preferences")
    func restoresStoredRanges() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stored = BackendSettingsSnapshot(
            volume: 0.25,
            rewindInterval: -1,
            forwardInterval: .greatestFiniteMagnitude,
            historyQuotaBytes: -1,
            modelUnloadDelaySeconds: .greatestFiniteMagnitude
        )
        try JSONEncoder.sayIt.encode(stored).write(
            to: directory.appending(path: "Backend Settings.json")
        )

        let restored = BackendSettingsStore(directory: directory).value
        #expect(restored.rewindInterval == 15)
        #expect(restored.forwardInterval == 30)
        #expect(restored.modelUnloadDelaySeconds == 600)
        #expect(restored.historyQuotaBytes == Int64.max)
        #expect(restored.volume == 0.25)
    }

    @Test("Invalid settings leave memory and the saved file unchanged")
    func invalidUpdatePreservesSettings() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = BackendSettingsStore(directory: directory)
        let original = BackendSettingsSnapshot(
            rewindInterval: 7,
            forwardInterval: 42,
            historyQuotaBytes: 1,
            modelUnloadDelaySeconds: 0
        )
        try store.update(original)
        let file = directory.appending(path: "Backend Settings.json")
        let saved = try Data(contentsOf: file)

        func expectRejected(_ settings: BackendSettingsSnapshot) throws {
            #expect(throws: ServiceFailure.self) {
                try store.update(settings)
            }
            #expect(store.value == original)
            #expect(try Data(contentsOf: file) == saved)
        }

        for interval in [-1.0, 0, 61, .nan, .infinity, -.infinity] {
            var settings = original
            settings.rewindInterval = interval
            try expectRejected(settings)
            settings = original
            settings.forwardInterval = interval
            try expectRejected(settings)
        }
        for delay in [-1.0, 29, 3_601, .nan, .infinity, -.infinity] {
            var settings = original
            settings.modelUnloadDelaySeconds = delay
            try expectRejected(settings)
        }
        for quota in [Int64.min, -1, 0] {
            var settings = original
            settings.historyQuotaBytes = quota
            try expectRejected(settings)
        }
    }

    @Test("Valid interval, unload and quota limits survive restart")
    func validBoundariesRoundTrip() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BackendSettingsStore(directory: directory)
        for delay in [0.0, 30, 3_600] {
            let settings = BackendSettingsSnapshot(
                rewindInterval: 1,
                forwardInterval: 60,
                historyQuotaBytes: .max,
                modelUnloadDelaySeconds: delay
            )
            try store.update(settings)
            let restored = BackendSettingsStore(directory: directory).value
            #expect(restored.rewindInterval == 1)
            #expect(restored.forwardInterval == 60)
            #expect(restored.historyQuotaBytes == Int64.max)
            #expect(restored.modelUnloadDelaySeconds == delay)
        }
    }

    @Test("A failed atomic write does not change in-memory settings")
    func failedWritePreservesCurrentValue() {
        let missingDirectory = FileManager.default.temporaryDirectory
            .appending(
                path: UUID().uuidString,
                directoryHint: .isDirectory
            )
        let store = BackendSettingsStore(directory: missingDirectory)
        let original = store.value
        var updated = original
        updated.speakingPace = SpeakingPace.fast.rawValue

        #expect(throws: (any Error).self) {
            try store.update(updated)
        }
        #expect(store.value == original)
    }
}
