import Foundation
import SayItCore
import SayItProtocol
import SwiftData
import Testing
@testable import SayItBackend

@Suite("Backend history storage", .serialized)
@MainActor
struct HistoryStoreTests {
    private func beginJob(
        in store: HistoryStore,
        journal: JobJournalStore
    ) throws -> (SpeechQueue, SpeechJob) {
        let queue = SpeechQueue(journalStore: journal) { [weak store] outcome in
            store?.reconcile(outcome)
        }
        let text = "Blue teapot"
        let job = try queue.submit(SpeechSubmission(text: text, source: .frontend), title: text)
        #expect(queue.claimNext()?.id == job.id)
        try store.begin(makeRequest(id: job.id, text: text, title: text))
        return (queue, job)
    }

    @MainActor
    private final class StorageFailure {
        var failSave = false
        var failFetch = false

        func save(_ context: ModelContext) throws {
            if failSave { throw CocoaError(.fileWriteOutOfSpace) }
            try context.save()
        }

        func fetch(
            _ context: ModelContext,
            _ descriptor: FetchDescriptor<SpeechItem>
        ) throws -> [SpeechItem] {
            if failFetch { throw CocoaError(.fileReadUnknown) }
            return try context.fetch(descriptor)
        }
    }

    @Test("A failed history save rolls back without blocking the next job")
    func failedHistoryWrite() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let failure = StorageFailure()
        let store = try HistoryStore(directories: fixture.directories, saveContext: failure.save)
        let journal = JobJournalStore(directory: fixture.directories.applicationSupport)
        let (queue, job) = try beginJob(in: store, journal: journal)
        let revision = store.revision
        failure.failSave = true
        #expect(throws: CocoaError.self) {
            try store.complete(id: job.id, duration: 1, audioRelativePath: "test.m4a", audioByteCount: 1)
        }
        let code = "history.audio_archive_failed"
        #expect(store.settlePending(id: job.id, state: .failed, code: code) == .writeFailed)
        #expect(queue.finishActive(job.id, as: .canceled))
        #expect(journal.load()?.jobs.first?.state == .canceled)
        #expect(store.revision == revision)
        #expect(store.items.first?.state == .generating)

        failure.failSave = false
        let next = try queue.submit(SpeechSubmission(text: "Next", source: .frontend), title: "Next")
        #expect(queue.claimNext()?.id == next.id)
        try store.begin(makeRequest(id: next.id, text: "Next", title: "Next"))
        #expect(queue.finishActive(next.id, as: .canceled))
        #expect(store.items.first { $0.id == next.id }?.state == .canceled)
        #expect(store.items.first { $0.id == job.id }?.state == .generating)
    }

    @Test("A failed refresh after saving keeps the recording and advances the revision once")
    func committedRecordingSurvivesRefreshFailure() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let failure = StorageFailure()
        let store = try HistoryStore(directories: fixture.directories, fetchVisible: failure.fetch)
        let journal = JobJournalStore(directory: fixture.directories.applicationSupport)
        let (queue, job) = try beginJob(in: store, journal: journal)
        let revision = store.revision
        let path = AudioArchive.recordingName(for: job.id)
        let url = fixture.directories.historyAudio.appending(path: path)
        try Data([1]).write(to: url)
        failure.failFetch = true
        try store.complete(id: job.id, duration: 1, audioRelativePath: path, audioByteCount: 1)
        #expect(queue.finishActive(job.id, as: .canceled))
        #expect(store.revision == revision + 1)
        let reopened = try HistoryStore(directories: fixture.directories)
        #expect(reopened.items.first?.state == .completed)
        #expect(try Data(contentsOf: url) == Data([1]))
        failure.failFetch = false
        try store.togglePinned(id: job.id)
        #expect(store.items.first?.state == .completed)
    }

    @Test("A rolled-back deletion keeps the job eligible for cancellation")
    func cancellationAfterFailedRemoval() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let failure = StorageFailure()
        let store = try HistoryStore(directories: fixture.directories, saveContext: failure.save)
        let journal = JobJournalStore(directory: fixture.directories.applicationSupport)
        let (queue, job) = try beginJob(in: store, journal: journal)
        store.onRemoval = queue.removeHistoryText
        failure.failSave = true
        #expect(throws: CocoaError.self) { try store.remove(id: job.id) }
        #expect(queue.keepsHistory(for: job.id))
        #expect(store.items.first?.state == .generating)
        failure.failSave = false
        #expect(queue.finishActive(job.id, as: .canceled))
        #expect(store.items.first?.state == .canceled)
        let journalText = try jobJournalText(in: fixture.directories.applicationSupport)
        #expect(!journalText.contains(job.title))
    }

    @Test("Only pending history follows the accepted terminal outcome", arguments: [
        SpeechQueue.TerminalOutcome.canceled,
        .failed(code: "playback.failed", message: "Playback stopped")
    ])
    func terminalHistory(_ outcome: SpeechQueue.TerminalOutcome) throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = try HistoryStore(directories: fixture.directories)
        let journal = JobJournalStore(directory: fixture.directories.applicationSupport)
        let (queue, job) = try beginJob(in: store, journal: journal)
        let revision = store.revision
        #expect(queue.finishActive(job.id, as: outcome))
        let expected: SpeechItemState = if case .canceled = outcome { .canceled } else { .failed }
        #expect(store.items.first?.state == expected)
        #expect(store.revision == revision + 1)

        let path = AudioArchive.recordingName(for: job.id)
        let url = fixture.directories.historyAudio.appending(path: path)
        try Data([1]).write(to: url)
        try store.complete(id: job.id, duration: 1, audioRelativePath: path, audioByteCount: 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(store.revision == revision + 1)
        let reopened = try HistoryStore(directories: fixture.directories)
        let stored = try ModelContext(reopened.container).fetch(FetchDescriptor<SpeechItem>())
        let item = try #require(stored.first)
        #expect(item.stateRawValue == expected.rawValue)
        #expect(item.failureCode == (expected == .failed ? "playback.failed" : nil))
        #expect(item.audioRelativePath == nil)
    }

    @Test("An archived recording survives a later playback outcome", arguments: [
        SpeechQueue.TerminalOutcome.canceled,
        .failed(code: "playback.failed", message: "Playback stopped")
    ])
    func recordingBeforePlaybackExit(_ outcome: SpeechQueue.TerminalOutcome) throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = try HistoryStore(directories: fixture.directories)
        let journal = JobJournalStore(directory: fixture.directories.applicationSupport)
        let (queue, job) = try beginJob(in: store, journal: journal)
        let path = AudioArchive.recordingName(for: job.id)
        let url = fixture.directories.historyAudio.appending(path: path)
        try Data([1]).write(to: url)
        let timing = [PlaybackTextChunk(textStart: 0, textEnd: 4, audioStart: 0, audioEnd: 1)]
        try store.complete(
            id: job.id, duration: 1, audioRelativePath: path, audioByteCount: 1, spokenChunks: timing
        )
        let revision = store.revision
        if case .canceled = outcome {
            #expect(queue.detachActiveForCancellation() == job.id)
            #expect(queue.finishCancellation(job.id))
        } else {
            #expect(queue.finishActive(job.id, as: outcome))
        }
        #expect(store.revision == revision)
        #expect(store.items.first?.state == .completed)
        #expect(try store.playbackTiming(id: job.id) == timing)
        #expect(try Data(contentsOf: url) == Data([1]))
    }

    @Test("A playback error and a late recording preserve the original archive failure")
    func archiveFailureBeforePlaybackExit() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = try HistoryStore(directories: fixture.directories)
        let journal = JobJournalStore(directory: fixture.directories.applicationSupport)
        let (queue, job) = try beginJob(in: store, journal: journal)
        let code = "history.audio_archive_failed"
        #expect(store.settlePending(id: job.id, state: .failed, code: code) == .saved)
        let revision = store.revision
        #expect(queue.finishActive(job.id, as: .failed(code: "playback.failed", message: "Stopped")))
        let path = AudioArchive.recordingName(for: job.id)
        let url = fixture.directories.historyAudio.appending(path: path)
        try Data([1]).write(to: url)
        try store.complete(id: job.id, duration: 1, audioRelativePath: path, audioByteCount: 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(store.revision == revision)
        let stored = try ModelContext(store.container).fetch(FetchDescriptor<SpeechItem>())
        #expect(stored.first?.failureCode == code)
        #expect(stored.first?.stateRawValue == SpeechItemState.failed.rawValue)
    }

    @Test("Deletion rewrites the journal even when the job was unavailable during recovery")
    func unavailableJournalAtRecovery() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let directory = fixture.directories.applicationSupport
        let journal = JobJournalStore(directory: directory)
        let store = try HistoryStore(directories: fixture.directories)
        let request = try makeRequest(text: "Red plate", title: "Red plate")
        try store.begin(request)
        let job = SpeechJob(id: request.id, source: .frontend, title: "Red plate", state: .completed)
        try journal.save(JobJournal(
            jobs: [job], queuedJobIDs: [], activeJobID: nil
        ))
        let file = directory.appending(path: "Speech Jobs.json")
        let staged = directory.appending(path: "staged.json")
        try FileManager.default.moveItem(at: file, to: staged)
        let queue = SpeechQueue(journalStore: journal) { _ in }
        store.onRemoval = queue.removeHistoryText
        try FileManager.default.moveItem(at: staged, to: file)

        try store.removeAll()

        let persisted = try jobJournalText(in: directory)
        #expect(!persisted.contains("Red plate"))
        let restarted = SpeechQueue(journalStore: journal) { _ in }
        #expect(!restarted.jobs.contains { $0.title.contains("Red plate") })
    }

    @Test("Clearing while parsing keeps the job running without recording its input")
    func clearDuringParsing() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let directory = fixture.directories.applicationSupport
        let queue = SpeechQueue(journalStore: JobJournalStore(directory: directory)) { _ in }
        let store = try HistoryStore(directories: fixture.directories)
        store.onRemoval = queue.removeHistoryText
        let text = "Orange mug"
        let job = try queue.submit(SpeechSubmission(text: text, source: .frontend), title: text)
        #expect(queue.claimNext()?.id == job.id)
        #expect(queue.updateActive(job.id, state: .parsing, progress: 0.02))
        try store.removeAll(including: queue.activeJobID)

        let request = try makeRequest(id: job.id, text: text, title: text)
        #expect(queue.recordCleanedText(request.cleanedText, for: job.id) == .ready)
        #expect(!queue.keepsHistory(for: job.id))
        #expect(!queue.jobs.contains { $0.title.contains(text) })
        let journal = try jobJournalText(in: directory)
        #expect(!journal.contains(text))
        #expect(queue.finishActive(job.id, as: .completed))
    }

    @Test("A failed journal write preserves the history row and recording for retry")
    func retryHistoryRemoval() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let directory = fixture.root.appending(path: "missing", directoryHint: .isDirectory)
        let queue = SpeechQueue(journalStore: JobJournalStore(directory: directory)) { _ in }
        let store = try HistoryStore(directories: fixture.directories)
        store.onRemoval = queue.removeHistoryText
        let text = "White plate"
        let job = try queue.submit(SpeechSubmission(text: text, source: .frontend), title: text)
        #expect(queue.claimNext()?.id == job.id)
        try store.begin(makeRequest(id: job.id, text: text, title: text))
        let path = "\(job.id.uuidString).m4a"
        let url = fixture.directories.historyAudio.appending(path: path)
        try Data([1]).write(to: url)
        try store.complete(id: job.id, duration: 1, audioRelativePath: path, audioByteCount: 1)
        #expect(queue.finishActive(job.id, as: .completed))

        #expect(throws: (any Error).self) { try store.remove(id: job.id) }
        #expect(store.items.first?.id == job.id)
        #expect(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try store.remove(id: job.id)
        #expect(store.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let persisted = try jobJournalText(in: directory)
        #expect(!persisted.contains(text))
    }

    @Test("Retention clears active job text immediately and preserves waiting work")
    func retentionDuringGeneration() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let directory = fixture.directories.applicationSupport
        let journal = JobJournalStore(directory: directory)
        let queue = SpeechQueue(journalStore: journal) { _ in }
        let store = try HistoryStore(directories: fixture.directories)
        store.onRemoval = queue.removeHistoryText
        let sample = "Yellow saucer"
        let job = try queue.submit(SpeechSubmission(text: sample, source: .frontend), title: sample)
        #expect(queue.claimNext()?.id == job.id)
        let request = try makeRequest(
            id: job.id, text: sample, title: sample,
            createdAt: .now.addingTimeInterval(-100 * 24 * 60 * 60)
        )
        #expect(queue.recordCleanedText(request.cleanedText, for: job.id) == .ready)
        try store.begin(request)
        let waiting = try queue.submit(
            SpeechSubmission(text: "Waiting", source: .frontend), title: "Waiting"
        )

        try store.enforceRetention(period: .thirtyDays, quotaBytes: .max)

        let active = try jobJournalText(in: directory)
        #expect(!active.contains(sample))
        #expect(!queue.jobs.contains { $0.title.contains(sample) })
        #expect(queue.finishActive(job.id, as: .failed(code: "sample.failed", message: sample)))
        #expect(queue.jobs.first(where: { $0.id == job.id })?.errorMessage == nil)
        #expect(queue.claimNext()?.id == waiting.id)
        let finished = try jobJournalText(in: directory)
        #expect(!finished.contains(sample))
        #expect(!finished.contains("Waiting"))
        #expect(queue.jobs.first(where: { $0.id == waiting.id })?.title == "Waiting")
    }

    @Test("Startup removes unreferenced recordings and staging files while keeping saved audio")
    func startupAudioCleanup() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = try HistoryStore(directories: fixture.directories)
        let request = try makeRequest(text: "Saved sample", title: "Saved sample")
        try store.begin(request)
        let directory = fixture.directories.historyAudio
        let saved = directory.appending(path: "\(request.id.uuidString).m4a")
        let orphan = directory.appending(path: "\(UUID().uuidString).m4a")
        let staging = directory.appending(path: "\(UUID().uuidString).partial.mp4")
        let other = directory.appending(path: "notes.txt")
        for url in [saved, orphan, staging, other] {
            try Data([1]).write(to: url)
        }
        try store.complete(
            id: request.id, duration: 1, audioRelativePath: saved.lastPathComponent, audioByteCount: 1
        )

        _ = try HistoryStore(directories: fixture.directories)

        #expect(FileManager.default.fileExists(atPath: saved.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    @Test("Clearing generating history discards audio delivered after the clear")
    func clearDuringGeneration() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = try HistoryStore(directories: fixture.directories)
        let request = try makeRequest(text: "Blue teapot", title: "Blue teapot")
        try store.begin(request)
        try store.removeAll()

        let path = "\(request.id.uuidString).m4a"
        let url = fixture.directories.historyAudio.appending(path: path)
        try Data([1]).write(to: url)
        try store.complete(id: request.id, duration: 1, audioRelativePath: path, audioByteCount: 1)

        #expect(store.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Corrupt and out-of-bounds history timing safely falls back to unaligned replay")
    func corruptTiming() throws {
        let fixture = try TemporaryBackendFixture(prefix: "SayItTimingTests")
        defer { fixture.remove() }
        let store = try HistoryStore(directories: fixture.directories)
        let request = try makeRequest(text: "Short text", title: "Timing")
        try store.begin(request)
        try store.complete(id: request.id, duration: 2, audioRelativePath: "test.m4a", audioByteCount: 0)
        let context = ModelContext(store.container)
        let item = try #require(context.fetch(FetchDescriptor<SpeechItem>()).first)
        for data in [
            Data([0xff]),
            try JSONEncoder().encode([
                PlaybackTextChunk(textStart: 0, textEnd: 1000, audioStart: 0, audioEnd: 2)
            ]),
            try JSONEncoder().encode([
                PlaybackTextChunk(textStart: 0, textEnd: 5, audioStart: 1, audioEnd: 0.5)
            ])
        ] {
            item.playbackTimingData = data
            try context.save()
            let reloaded = try HistoryStore(directories: fixture.directories)
            #expect(try reloaded.playbackTiming(id: request.id).isEmpty)
        }
    }

    @Test("History persists uneven timing through reload and clears it on failure")
    func durableTiming() throws {
        let fixture = try TemporaryBackendFixture(prefix: "SayItTimingTests")
        defer { fixture.remove() }
        let store = try HistoryStore(directories: fixture.directories)
        let request = try makeRequest(text: "First passage. Second passage.", title: "Timing")
        try store.begin(request)
        #expect(try store.playbackTiming(id: request.id).isEmpty)
        let anchors = [
            PlaybackTextChunk(textStart: 0, textEnd: 14, audioStart: 0, audioEnd: 120),
            PlaybackTextChunk(textStart: 15, textEnd: 30, audioStart: 121, audioEnd: 180)
        ]
        try store.complete(
            id: request.id, duration: 180, audioRelativePath: "timing.m4a",
            audioByteCount: 0, spokenChunks: anchors
        )
        let reloaded = try HistoryStore(directories: fixture.directories)
        #expect(try reloaded.playbackTiming(id: request.id) == anchors)
        try reloaded.markIncomplete(id: request.id, state: .failed)
        #expect(try reloaded.playbackTiming(id: request.id).isEmpty)
        #expect(try reloaded.playbackTiming(id: UUID()).isEmpty)
    }

    @Test("History follows generating, completed, failed, and pinned states")
    func historyLifecycle() throws {
        let fixture = try TemporaryBackendFixture(prefix: "SayItHistoryTests")
        defer { fixture.remove() }
        let store = try HistoryStore(directories: fixture.directories)
        let request = try makeRequest(
            text: "A durable history entry.",
            title: "Durable history",
            createdAt: Date(timeIntervalSince1970: 1_000)
        )

        try store.begin(request)
        var item = try #require(store.items.first)
        #expect(item.id == request.id)
        #expect(item.state == .generating)
        #expect(item.voiceMode == .standard)
        #expect(store.search("durable").map(\.id) == [request.id])
        #expect(store.search("ENTRY").map(\.id) == [request.id])
        #expect(store.search("").map(\.id) == [request.id])
        #expect(store.audioURL(for: item) == nil)

        let relativePath = "\(request.id.uuidString).m4a"
        let audioURL = fixture.directories.historyAudio.appending(
            path: relativePath
        )
        try Data([1, 2, 3, 4]).write(to: audioURL)
        try store.complete(
            id: request.id,
            duration: 2.5,
            audioRelativePath: relativePath,
            audioByteCount: 4
        )
        item = try #require(store.items.first)
        #expect(item.state == .completed)
        #expect(item.duration == 2.5)
        #expect(store.audioURL(for: item) == audioURL)

        try store.togglePinned(id: request.id)
        #expect(store.items.first?.isPinned == true)
        try store.markIncomplete(
            id: request.id,
            state: .failed,
            code: "synthesis.failed"
        )
        item = try #require(store.items.first)
        #expect(item.state == .failed)
        #expect(item.duration == 0)
        #expect(item.audioRelativePath == nil)
        #expect(!FileManager.default.fileExists(atPath: audioURL.path))

        let reloaded = try HistoryStore(directories: fixture.directories)
        #expect(reloaded.items.first?.id == request.id)
        #expect(reloaded.items.first?.isPinned == true)
        #expect(reloaded.items.first?.state == .failed)
    }

    @Test("Removal deletes associated audio and unknown IDs are no-ops")
    func removalAndUnknownIDs() throws {
        let fixture = try TemporaryBackendFixture(prefix: "SayItHistoryTests")
        defer { fixture.remove() }
        let store = try HistoryStore(directories: fixture.directories)
        let first = try makeRequest(text: "First", title: "First")
        let second = try makeRequest(text: "Second", title: "Second")
        try store.begin(first)
        try store.begin(second)

        let firstPath = "\(first.id.uuidString).m4a"
        let firstURL = fixture.directories.historyAudio.appending(path: firstPath)
        try Data([1]).write(to: firstURL)
        try store.complete(
            id: first.id,
            duration: 1,
            audioRelativePath: firstPath,
            audioByteCount: 1
        )

        let unknown = UUID()
        try store.complete(
            id: unknown,
            duration: 9,
            audioRelativePath: "unknown.m4a",
            audioByteCount: 9
        )
        try store.markIncomplete(id: unknown, state: .canceled)
        try store.togglePinned(id: unknown)
        try store.remove(id: unknown)
        #expect(store.items.count == 2)

        try store.remove(id: first.id)
        #expect(store.items.map(\.id) == [second.id])
        #expect(!FileManager.default.fileExists(atPath: firstURL.path))
        try store.removeAll()
        #expect(store.items.isEmpty)
    }

    @Test("Retention removes old unpinned history while preserving pinned items")
    func retentionIntegration() throws {
        let fixture = try TemporaryBackendFixture(prefix: "SayItHistoryTests")
        defer { fixture.remove() }
        let store = try HistoryStore(directories: fixture.directories)
        let old = try makeRequest(
            text: "Old item",
            title: "Old",
            createdAt: .now.addingTimeInterval(-100 * 24 * 60 * 60)
        )
        let pinned = try makeRequest(
            text: "Pinned item",
            title: "Pinned",
            createdAt: .now.addingTimeInterval(-100 * 24 * 60 * 60)
        )
        try store.begin(old)
        try store.begin(pinned)
        try store.togglePinned(id: pinned.id)

        try store.enforceRetention(period: .thirtyDays, quotaBytes: .max)

        #expect(store.items.map(\.id) == [pinned.id])
    }

    private func makeRequest(
        id: UUID = UUID(),
        text: String,
        title: String,
        createdAt: Date = .now
    ) throws -> SpeechRequest {
        let model = try #require(
            ModelCatalogLoader().bundledCatalog().models.first
        )
        return SpeechRequest(
            id: id,
            cleanedText: CleanedText(
                text: text,
                title: title,
                detectedLanguage: "en",
                cleanupSummary: CleanupSummary(sourceFormat: "plainText"),
                requiresLongTextConfirmation: false
            ),
            model: model,
            voice: model.defaultVoice,
            language: "en",
            source: .frontend,
            createdAt: createdAt
        )
    }
}
