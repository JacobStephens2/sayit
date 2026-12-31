import Foundation
import SayItCore
import SayItProtocol
import Testing
@testable import SayItBackend

@MainActor
struct SpeechQueueTests {
    @Test
    func pendingJournalOmitsSpeechDerivedTitles() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let directory = fixture.directories.applicationSupport
        let queue = SpeechQueue(journalStore: JobJournalStore(directory: directory)) { _ in }
        let job = try submit("Blue kettle", to: queue)
        let waiting = try jobJournalText(in: directory)
        #expect(!waiting.contains("Blue kettle"))
        #expect(queue.claimNext()?.id == job.id)
        parkForConfirmation(job, in: queue, text: "Green kettle")
        let parked = try jobJournalText(in: directory)
        #expect(!parked.contains("Green kettle"))
        #expect(queue.jobs.first?.title == "Green kettle")
    }

    @Test
    func pauseDuringParsingKeepsConfirmationSlot() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = JobJournalStore(directory: fixture.directories.applicationSupport)
        let queue = SpeechQueue(journalStore: store) { _ in }
        let text = String(repeating: "Blue kettle. ", count: 5_000)
        let job = try queue.submit(
            SpeechSubmission(text: text, source: .http), title: "Blue kettle."
        )
        #expect(queue.claimNext()?.id == job.id)
        #expect(queue.updateActive(job.id, state: .parsing, progress: 0.02))
        #expect(queue.updateActive(job.id, state: .paused, progress: 0))
        for number in 1...31 {
            _ = try submit("Waiting \(number)", to: queue)
        }
        #expect(throws: ServiceFailure.self) {
            try submit("Overflow", to: queue)
        }
        parkForConfirmation(job, in: queue, text: text)
        let snapshot = queue.snapshot(playbackState: .idle, playbackProgress: 0)
        #expect(snapshot.runnableJobs.count + snapshot.confirmationJobs.count == 32)
    }

    @Test
    func waitingSpeechStaysInMemoryAcrossCheckpoints() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let directory = fixture.directories.applicationSupport
        let store = JobJournalStore(directory: directory)
        let queue = SpeechQueue(journalStore: store) { _ in }
        let submission = SpeechSubmission(
            text: "Original body", representationData: Data("Example bytes".utf8), source: .http
        )
        let job = try queue.submit(submission, title: "Example")
        let waiting = try jobJournalText(in: directory)
        #expect(!waiting.contains("Original body"))
        #expect(!waiting.contains("representationData"))
        #expect(store.load()?.queuedJobIDs == [job.id])

        #expect(queue.claimNext()?.id == job.id)
        let cleaned = parkForConfirmation(job, in: queue, text: "Cleaned body")
        let parked = try jobJournalText(in: directory)
        #expect(!parked.contains("Cleaned body"))
        #expect(!parked.contains("Original body"))
        #expect(store.load()?.jobs.first?.state == .awaitingConfirmation)

        try queue.confirm(job.id)
        let work = try #require(queue.claimNext())
        #expect(work.pending.submission.text == submission.text)
        #expect(work.pending.cleanedText == cleaned)
    }

    @Test
    func fullQueueRefusesMoreWaitingSpeechWithoutChangingAcceptedJobs() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let directory = fixture.directories.applicationSupport
        let queue = SpeechQueue(journalStore: JobJournalStore(directory: directory)) { _ in }
        let parked = try submit("Confirm", to: queue)
        #expect(queue.claimNext()?.id == parked.id)
        parkForConfirmation(parked, in: queue, text: "Long example")
        let active = try submit("Active", to: queue)
        #expect(queue.claimNext()?.id == active.id)
        let ready = CleanedText(
            text: active.title,
            title: active.title,
            detectedLanguage: nil,
            cleanupSummary: CleanupSummary(sourceFormat: "plainText"),
            requiresLongTextConfirmation: false
        )
        #expect(queue.recordCleanedText(ready, for: active.id) == .ready)
        #expect(queue.updateActive(active.id, state: .paused, progress: 0.5))
        let waiting = try (1...31).map { try submit("Waiting \($0)", to: queue) }
        let before = try jobJournalText(in: directory)

        for policy in [QueuePolicy.enqueue, .interruptCurrent] {
            do {
                _ = try submit("Overflow", to: queue, policy: policy)
                Issue.record("Accepted a 33rd waiting job")
            } catch let failure as ServiceFailure {
                #expect(failure.code == "queue.full")
                #expect(failure.message.contains("32"))
            }
        }
        let after = try jobJournalText(in: directory)
        #expect(after == before)
        #expect(queue.activeJobID == active.id)
        try queue.confirm(parked.id)
        #expect(queue.finishActive(active.id, as: .completed))
        for job in waiting + [parked] {
            let work = try #require(queue.claimNext())
            #expect(work.id == job.id)
            #expect(work.pending.submission.text == job.title)
            #expect(queue.finishActive(job.id, as: .completed))
        }
        #expect(queue.claimNext() == nil)
    }

    @Test
    func parsingReservesConfirmationSpaceAndReplacementFreesIt() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = JobJournalStore(directory: fixture.directories.applicationSupport)
        let queue = SpeechQueue(journalStore: store) { _ in }
        let active = try submit("Parsing", to: queue)
        #expect(queue.claimNext()?.id == active.id)
        #expect(queue.updateActive(active.id, state: .parsing, progress: 0.02))
        for number in 1...31 {
            _ = try submit("Waiting \(number)", to: queue)
        }
        #expect(throws: ServiceFailure.self) {
            try submit("Overflow", to: queue)
        }
        let replacement = try submit("Replacement", to: queue, policy: .replaceAll)
        #expect(store.load()?.queuedJobIDs == [replacement.id])
        #expect(queue.jobs.filter { $0.state == .canceled }.count == 31)
    }

    @Test
    func preapprovedAndConfirmedSpeechReleaseTheWaitingSlotWhenClaimed() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = JobJournalStore(directory: fixture.directories.applicationSupport)
        let queue = SpeechQueue(journalStore: store) { _ in }
        let preapproved = SpeechSubmission(text: "Preapproved", source: .http, permitsLongText: true)
        let active = try queue.submit(preapproved, title: "Preapproved")
        #expect(queue.claimNext()?.id == active.id)
        #expect(queue.updateActive(active.id, state: .parsing, progress: 0.02))
        try expectRoomFor32WaitingJobs(in: queue)

        #expect(queue.cancelWaitingJobs())
        #expect(queue.finishActive(active.id, as: .completed))
        let confirmed = try submit("Confirm", to: queue)
        #expect(queue.claimNext()?.id == confirmed.id)
        parkForConfirmation(confirmed, in: queue, text: "Long example")
        try queue.confirm(confirmed.id)
        #expect(queue.claimNext()?.id == confirmed.id)
        try expectRoomFor32WaitingJobs(in: queue)
    }

    @Test
    func terminalHistoryKeepsOldActiveQueuedAndConfirmationWork() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let queue = SpeechQueue(
            journalStore: JobJournalStore(directory: fixture.directories.applicationSupport)
        ) { _ in }

        let confirmation = try queue.submit(
            SpeechSubmission(text: "Original long text", source: .frontend),
            title: "Original title"
        )
        #expect(queue.claimNext()?.id == confirmation.id)
        let cleaned = parkForConfirmation(confirmation, in: queue, text: "Cleaned long text")

        let active = try queue.submit(
            SpeechSubmission(text: "Old active text", source: .frontend),
            title: "Old active"
        )
        #expect(queue.claimNext()?.id == active.id)
        let queued = try queue.submit(
            SpeechSubmission(text: "Old queued text", source: .frontend),
            title: "Old queued"
        )

        var canceledIDs: [UUID] = []
        for number in 1...502 {
            let job = try queue.submit(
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

        let parked = try submit("Awaiting confirmation", to: queue)
        #expect(queue.claimNext()?.id == parked.id)
        parkForConfirmation(parked, in: queue, text: parked.title)

        let first = try submit("First", to: queue)
        let second = try submit("Second", to: queue)
        let interrupt = try submit("Interrupt", to: queue, policy: .interruptCurrent)
        let snapshot = queue.snapshot(playbackState: .idle, playbackProgress: 0)
        #expect(snapshot.runnableJobs.map(\.id) == [interrupt.id, first.id, second.id])
        #expect(snapshot.confirmationJobs.map(\.id) == [parked.id])
        #expect(queue.claimNext()?.id == interrupt.id)
        #expect(queue.finishActive(interrupt.id, as: .completed))

        let replacement = try submit("Replace all", to: queue, policy: .replaceAll)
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
        let store = JobJournalStore(directory: fixture.directories.applicationSupport)
        var outcomes: [SpeechQueue.HistoryReconciliation] = []
        let queue = SpeechQueue(journalStore: store) { reconciliation in
            outcomes.append(reconciliation)
            #expect(store.load()?.jobs.filter { $0.state.isTerminal }.count == outcomes.count - 1)
        }

        let active = try submit("Fading out", to: queue)
        #expect(queue.claimNext()?.id == active.id)
        #expect(queue.updateActive(active.id, state: .playing, progress: 0.4))
        #expect(queue.detachActiveForCancellation() == active.id)
        #expect(queue.activeJobID == nil)
        #expect(queue.jobs.first?.state == .playing)

        let next = try submit("Next speech", to: queue)
        #expect(queue.claimNext()?.id == next.id)
        #expect(!queue.updateActive(active.id, state: .paused, progress: 0.5))
        #expect(!queue.finishActive(active.id, as: .completed))
        #expect(!queue.cancelWaitingJob(active.id))
        #expect(!queue.finishCancellation(next.id))
        #expect(outcomes.isEmpty)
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
        #expect(outcomes == [.canceled(active.id), .failed(next.id, code: "synthesis.failed")])
    }

    @Test
    func waitingPreviewRemovedAndCompletedJobsSkipLiveReconciliation() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = JobJournalStore(directory: fixture.directories.applicationSupport)
        let queue = SpeechQueue(journalStore: store) { _ in
            Issue.record("Unexpected history reconciliation")
        }
        let waiting = try submit("Waiting", to: queue)
        #expect(queue.cancelWaitingJob(waiting.id))
        let preview = try queue.submit(
            SpeechSubmission(text: "Preview", source: .preview), title: "Preview"
        )
        #expect(queue.claimNext()?.id == preview.id)
        #expect(queue.finishActive(preview.id, as: .canceled))
        let removed = try submit("Removed", to: queue)
        #expect(queue.claimNext()?.id == removed.id)
        try queue.removeHistoryText(for: [removed.id]) {}
        #expect(queue.finishActive(removed.id, as: .failed(code: "synthesis.failed", message: "Removed")))
        let completed = try submit("Done", to: queue)
        #expect(queue.claimNext()?.id == completed.id)
        #expect(queue.finishActive(completed.id, as: .completed))
    }

    @Test
    func progressOnlyChangesStayInMemoryUntilTheNextCheckpoint() throws {
        let fixture = try TemporaryBackendFixture()
        defer { fixture.remove() }
        let store = JobJournalStore(directory: fixture.directories.applicationSupport)
        let queue = SpeechQueue(journalStore: store) { _ in }
        let job = try submit("Progress", to: queue)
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
        var recovery: SpeechQueue.HistoryReconciliation?
        let queue = SpeechQueue(journalStore: store) { recovery = $0 }

        #expect(recovery == .interrupted([ids[1], ids[3]]))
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
        let rewritten = try jobJournalText(in: directory)
        #expect(!rewritten.contains("pendingJobs"))
        #expect(checkpoint.queuedJobIDs.isEmpty)
        #expect(checkpoint.activeJobID == nil)
        let restarted = SpeechQueue(journalStore: store) { #expect($0 == .interrupted([])) }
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
            queuedJobIDs: [],
            activeJobID: interrupted.id
        ))

        let queue = SpeechQueue(journalStore: store) { reconciliation in
            #expect(reconciliation == .interrupted([interrupted.id]))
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

        let job = try submit("Speak without a writable journal", to: queue)
        #expect(queue.claimNext()?.id == job.id)
        #expect(queue.finishActive(job.id, as: .completed))
        #expect(queue.jobs.first?.state == .completed)
        #expect(store.load() == nil)
    }

    private func expectRoomFor32WaitingJobs(in queue: SpeechQueue) throws {
        for number in 1...32 {
            _ = try submit("Waiting \(number)", to: queue)
        }
        #expect(throws: ServiceFailure.self) {
            try submit("Overflow", to: queue)
        }
    }

    @discardableResult
    private func parkForConfirmation(
        _ job: SpeechJob,
        in queue: SpeechQueue,
        text: String
    ) -> CleanedText {
        let cleaned = CleanedText(
            text: text,
            title: String(text.prefix(40)),
            detectedLanguage: nil,
            cleanupSummary: CleanupSummary(sourceFormat: "plainText"),
            requiresLongTextConfirmation: true
        )
        #expect(queue.recordCleanedText(cleaned, for: job.id) == .awaitingConfirmation)
        return cleaned
    }

    private func submit(
        _ text: String,
        to queue: SpeechQueue,
        policy: QueuePolicy = .enqueue
    ) throws -> SpeechJob {
        try queue.submit(SpeechSubmission(text: text, source: .frontend, queuePolicy: policy), title: text)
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
