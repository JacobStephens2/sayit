import Foundation
import SayItCore
import SayItProtocol
import Testing
@testable import SayItBackend

@MainActor
struct SpeechQueueTests {
    @Test
    func terminalHistoryKeepsOldActiveQueuedAndConfirmationWork() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let queue = SpeechQueue(
            journalStore: JobJournalStore(directory: fixture.directories.applicationSupport)
        ) { _ in }

        let confirmation = queue.submit(
            SpeechSubmission(text: "Original long text", source: .frontend),
            title: "Original title"
        )
        #expect(queue.claimNext()?.id == confirmation.id)
        let cleaned = CleanedText(
            text: "Cleaned long text",
            title: "Cleaned title",
            detectedLanguage: nil,
            cleanupSummary: CleanupSummary(sourceFormat: "plainText"),
            requiresLongTextConfirmation: true
        )
        #expect(queue.recordCleanedText(cleaned, for: confirmation.id) == .awaitingConfirmation)

        let active = queue.submit(
            SpeechSubmission(text: "Old active text", source: .frontend),
            title: "Old active"
        )
        #expect(queue.claimNext()?.id == active.id)
        let queued = queue.submit(
            SpeechSubmission(text: "Old queued text", source: .frontend),
            title: "Old queued"
        )

        var canceledIDs: [UUID] = []
        for number in 1...502 {
            let job = queue.submit(
                SpeechSubmission(text: "New speech \(number)", source: .http),
                title: "New speech \(number)"
            )
            #expect(queue.cancelWaitingJob(job.id))
            canceledIDs.append(job.id)
        }

        #expect(queue.jobs.map(\.id) == Array(canceledIDs.dropFirst(2).reversed())
            + [queued.id, active.id, confirmation.id])
        let projection = queue.snapshot(playbackState: .idle, playbackProgress: 0)
        #expect(projection.activeJob?.id == active.id)
        #expect(projection.runnableJobs.map(\.id) == [queued.id])
        #expect(projection.confirmationJobs.map(\.id) == [confirmation.id])

        try queue.confirm(confirmation.id)
        #expect(queue.finishActive(active.id, as: .completed))
        let oldWork = try #require(queue.claimNext())
        #expect(oldWork.id == queued.id)
        #expect(oldWork.pending.submission.text == "Old queued text")
        #expect(queue.finishActive(queued.id, as: .completed))

        let confirmedWork = try #require(queue.claimNext())
        #expect(confirmedWork.id == confirmation.id)
        #expect(confirmedWork.pending.cleanedText == cleaned)
        #expect(queue.finishActive(confirmation.id, as: .completed))
        #expect(queue.claimNext() == nil)
        #expect(queue.jobs.map(\.id) == Array(canceledIDs.dropFirst(2).reversed()))
    }

    @Test
    func interruptGoesFirstAndReplacementCancelsWaitingWork() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let queue = SpeechQueue(
            journalStore: JobJournalStore(directory: fixture.directories.applicationSupport)
        ) { _ in }

        let parked = submit("Awaiting confirmation", to: queue)
        #expect(queue.claimNext()?.id == parked.id)
        let cleaned = CleanedText(
            text: parked.title,
            title: parked.title,
            detectedLanguage: nil,
            cleanupSummary: CleanupSummary(sourceFormat: "plainText"),
            requiresLongTextConfirmation: true
        )
        #expect(queue.recordCleanedText(cleaned, for: parked.id) == .awaitingConfirmation)

        let first = submit("First", to: queue)
        let second = submit("Second", to: queue)
        let interrupt = submit("Interrupt", to: queue, policy: .interruptCurrent)
        let snapshot = queue.snapshot(playbackState: .idle, playbackProgress: 0)
        #expect(snapshot.runnableJobs.map(\.id) == [interrupt.id, first.id, second.id])
        #expect(snapshot.confirmationJobs.map(\.id) == [parked.id])
        #expect(queue.claimNext()?.id == interrupt.id)
        #expect(queue.finishActive(interrupt.id, as: .completed))

        let replacement = submit("Replace all", to: queue, policy: .replaceAll)
        #expect(queue.claimNext()?.id == replacement.id)
        #expect(queue.finishActive(replacement.id, as: .completed))
        #expect(queue.claimNext() == nil)
        #expect(queue.snapshot(playbackState: .idle, playbackProgress: 0).confirmationJobs.isEmpty)
        #expect(queue.jobs.map(\.state) == [.completed, .completed, .canceled, .canceled, .canceled])
    }

    @Test
    func detachedWorkOnlyAcceptsCancellationAndTerminalJobsKeepTheirOutcome() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let queue = SpeechQueue(
            journalStore: JobJournalStore(directory: fixture.directories.applicationSupport)
        ) { _ in }

        let active = submit("Fading out", to: queue)
        #expect(queue.claimNext()?.id == active.id)
        #expect(queue.updateActive(active.id, state: .playing, progress: 0.4))
        #expect(queue.detachActiveForCancellation() == active.id)
        #expect(queue.activeJobID == nil)
        #expect(queue.jobs.first?.state == .playing)

        let next = submit("Next speech", to: queue)
        #expect(queue.claimNext()?.id == next.id)
        #expect(!queue.updateActive(active.id, state: .paused, progress: 0.5))
        #expect(!queue.finishActive(active.id, as: .completed))
        #expect(!queue.cancelWaitingJob(active.id))
        #expect(!queue.finishCancellation(next.id))
        #expect(queue.finishCancellation(active.id))
        #expect(!queue.finishCancellation(active.id))
        #expect(queue.activeJobID == next.id)

        #expect(queue.finishActive(next.id, as: .failed(code: "synthesis.failed", message: "Failed")))
        let terminal = try #require(queue.jobs.first)
        #expect(!queue.cancelWaitingJob(next.id))
        #expect(!queue.cancelWaitingJob(UUID()))
        #expect(queue.jobs.map(\.state) == [.failed, .canceled])
        #expect(queue.jobs.first?.finishedAt == terminal.finishedAt)
        #expect(queue.jobs.first?.errorCode == "synthesis.failed")
        #expect(queue.jobs.first?.errorMessage == "Failed")
        #expect(queue.jobs.last?.progress == 0.4)
        #expect(queue.jobs.last?.finishedAt != nil)
    }

    @Test
    func progressOnlyChangesStayInMemoryUntilTheNextCheckpoint() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = JobJournalStore(directory: fixture.directories.applicationSupport)
        let queue = SpeechQueue(journalStore: store) { _ in }
        let job = submit("Progress", to: queue)
        #expect(queue.claimNext()?.id == job.id)
        #expect(store.load()?.activeJobID == job.id)
        #expect(store.load()?.queuedJobIDs == [])

        #expect(queue.updateActive(job.id, state: .synthesizing, progress: 0.12))
        #expect(queue.updateActive(job.id, state: .synthesizing, progress: 0.3))
        #expect(queue.jobs.first?.progress == 0.3)
        #expect(store.load()?.jobs.first?.progress == 0.12)

        #expect(queue.updateActive(job.id, state: .playing, progress: 0.4))
        #expect(store.load()?.jobs.first?.progress == 0.4)
    }

    @Test
    func legacyJournalRecoversSilentlyWithTheOriginalOrderAndOutcomes() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let directory = fixture.directories.applicationSupport
        try LegacySpeechJobJournalFixture.write(to: directory)
        let store = JobJournalStore(directory: directory)
        let ids = try LegacySpeechJobJournalFixture.orderedIDs()
        var interrupted: [UUID] = []
        let queue = SpeechQueue(journalStore: store) { interrupted = $0 }

        #expect(interrupted == [ids[1], ids[3]])
        #expect(queue.jobs.map(\.id) == ids)
        #expect(queue.jobs.map(\.state) == [.completed, .canceled, .canceled, .canceled, .failed])
        #expect(queue.jobs.allSatisfy { $0.finishedAt != nil })
        #expect(queue.jobs.first?.progress == 1)
        #expect(queue.jobs.last?.errorCode == "synthesis.failed")
        #expect(queue.jobs.last?.errorMessage == "Legacy failure")
        let restored = queue.snapshot(playbackState: .idle, playbackProgress: 0)
        #expect(restored.activeJob == nil)
        #expect(restored.runnableJobs.isEmpty)
        #expect(restored.confirmationJobs.isEmpty)
        #expect(queue.claimNext() == nil)

        let checkpoint = try #require(store.load())
        #expect(checkpoint.jobs.map(\.id) == ids)
        #expect(checkpoint.pendingJobs.isEmpty)
        #expect(checkpoint.queuedJobIDs.isEmpty)
        #expect(checkpoint.activeJobID == nil)
        let restarted = SpeechQueue(journalStore: store) { #expect($0.isEmpty) }
        #expect(restarted.jobs.map(\.state) == queue.jobs.map(\.state))
        #expect(restarted.claimNext() == nil)
    }

    @Test
    func recoveryReconcilesInterruptedHistoryBeforePruningItsRecord() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = JobJournalStore(directory: fixture.directories.applicationSupport)
        let interrupted = SpeechJob(source: .frontend, title: "Interrupted", state: .playing)
        let terminal = (1...500).map { number in
            SpeechJob(source: .frontend, title: "Played \(number)", state: .completed)
        }
        try store.save(JobJournal(
            jobs: terminal + [interrupted],
            pendingJobs: [:],
            queuedJobIDs: [],
            activeJobID: interrupted.id
        ))

        let queue = SpeechQueue(journalStore: store) { ids in
            #expect(ids == [interrupted.id])
            #expect(store.load()?.activeJobID == interrupted.id)
        }
        #expect(queue.jobs.map(\.id) == terminal.map(\.id))
        #expect(store.load()?.jobs.map(\.id) == terminal.map(\.id))
        #expect(queue.claimNext() == nil)
    }

    @Test
    func journalWriteFailureLeavesSubmittedWorkRunnable() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let missing = fixture.root.appending(path: "missing", directoryHint: .isDirectory)
        let store = JobJournalStore(directory: missing)
        let queue = SpeechQueue(journalStore: store) { _ in }

        let job = submit("Speak without a writable journal", to: queue)
        #expect(queue.claimNext()?.id == job.id)
        #expect(queue.finishActive(job.id, as: .completed))
        #expect(queue.jobs.first?.state == .completed)
        #expect(store.load() == nil)
    }

    private func submit(
        _ text: String,
        to queue: SpeechQueue,
        policy: QueuePolicy = .enqueue
    ) -> SpeechJob {
        queue.submit(SpeechSubmission(text: text, source: .frontend, queuePolicy: policy), title: text)
    }
}

enum LegacySpeechJobJournalFixture {
    static func orderedIDs() throws -> [UUID] {
        try (1...5).map { number in
            try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000000\(number)"))
        }
    }

    static func write(to directory: URL) throws {
        try Data(journal.utf8).write(to: directory.appending(path: "Speech Jobs.json"))
    }

    private static let journal = """
    {
      "jobs": [
        {"id":"00000000-0000-0000-0000-000000000001","source":"frontend","title":"Complete",
         "createdAt":"2026-01-01T00:04:00Z","finishedAt":"2026-01-01T00:04:30Z","state":"completed","progress":1},
        {"id":"00000000-0000-0000-0000-000000000002","source":"http","title":"Playing",
         "createdAt":"2026-01-01T00:03:00Z","startedAt":"2026-01-01T00:03:30Z","state":"playing","progress":0.6},
        {"id":"00000000-0000-0000-0000-000000000003","source":"preview","title":"Parked",
         "createdAt":"2026-01-01T00:02:00Z","state":"awaitingConfirmation","progress":0.05},
        {"id":"00000000-0000-0000-0000-000000000004","source":"commandLine","title":"Queued",
         "createdAt":"2026-01-01T00:01:00Z","state":"queued","progress":0},
        {"id":"00000000-0000-0000-0000-000000000005","source":"service","title":"Failed",
         "createdAt":"2026-01-01T00:00:00Z","finishedAt":"2026-01-01T00:00:30Z","state":"failed","progress":0.1,
         "errorCode":"synthesis.failed","errorMessage":"Legacy failure"}
      ],
      "pendingJobs": [
        "00000000-0000-0000-0000-000000000002",
        {"submission":{"text":"Active text","inputFormat":"plainText","source":"http",
                       "queuePolicy":"enqueue","permitsLongText":false}},
        "00000000-0000-0000-0000-000000000003",
        {"submission":{"text":"Parked text","inputFormat":"plainText","source":"preview",
                       "queuePolicy":"enqueue","permitsLongText":false},
         "cleanedText":{"text":"Parked text","title":"Parked","characterCount":11,
                        "cleanupSummary":{"sourceFormat":"plainText","removedCodeBlocks":0,
                                          "normalizedWhitespace":false},"requiresLongTextConfirmation":true}},
        "00000000-0000-0000-0000-000000000004",
        {"submission":{"text":"Queued text","inputFormat":"plainText","source":"commandLine",
                       "queuePolicy":"enqueue","permitsLongText":false}}
      ],
      "queuedJobIDs": ["00000000-0000-0000-0000-000000000004"],
      "activeJobID": "00000000-0000-0000-0000-000000000002"
    }
    """
}
