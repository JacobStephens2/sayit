import Foundation
import OSLog
import SayItCore
import SayItProtocol

@MainActor
final class SpeechQueue {
    struct ClaimedJob {
        let id: UUID
        let pending: PendingSpeechJob
    }

    enum CleaningDisposition {
        case ready
        case awaitingConfirmation
    }

    enum TerminalOutcome: Sendable {
        case completed
        case canceled
        case failed(code: String, message: String)
    }

    enum HistoryReconciliation: Equatable {
        case interrupted([UUID])
        case canceled(UUID)
        case failed(UUID, code: String)
    }

    struct Snapshot {
        let activeJob: SpeechJob?
        let runnableJobs: [SpeechJob]
        let confirmationJobs: [SpeechJob]
        let blocker: QueueBlockSnapshot?
    }

    private struct Record {
        var job: SpeechJob
        var pending: PendingSpeechJob?
        var historyRemoved = false
    }

    private static let waitingJobLimit = 32
    private static let terminalHistoryLimit = 500

    private let journalStore: JobJournalStore
    private let reconcileHistory: @MainActor (HistoryReconciliation) -> Void
    private let logger = Logger(subsystem: "sh.sayit.mac.agent", category: "backend")
    private var records: [UUID: Record] = [:]
    private var submissionOrder: [UUID] = []
    private var runnableIDs: [UUID] = []
    private var claimedID: UUID?
    private var cancelingIDs: Set<UUID> = []

    init(
        journalStore: JobJournalStore,
        reconcileHistory: @escaping @MainActor (HistoryReconciliation) -> Void
    ) {
        self.journalStore = journalStore
        self.reconcileHistory = reconcileHistory
        recover()
    }

    var activeJobID: UUID? { claimedID }

    var jobs: [SpeechJob] {
        submissionOrder.compactMap { records[$0]?.job }
    }

    func keepsHistory(for id: UUID) -> Bool {
        records[id]?.historyRemoved != true
    }

    // Redact the journal first. Only a committed deletion suppresses subsequent history writes.
    func removeHistoryText(for ids: Set<UUID>, deleting: () throws -> Void) throws {
        for id in ids {
            guard var record = records[id] else { continue }
            record.job.title = SpeechTitleGenerator.fallbackTitle
            record.job.errorMessage = nil
            records[id] = record
        }
        // A journal unavailable during recovery can still contain older job titles.
        try saveJournal()
        try deleting()
        for id in ids { records[id]?.historyRemoved = true }
    }

    private var waitingJobCount: Int {
        records.values.reduce(into: 0) { count, record in
            guard let pending = record.pending else { return }
            // A job being parsed can still move into the confirmation queue.
            let canPark = pending.cleanedText == nil && !pending.submission.permitsLongText
            if record.job.id != claimedID || canPark {
                count += 1
            }
        }
    }

    func submit(_ submission: SpeechSubmission, title: String) throws -> SpeechJob {
        if submission.queuePolicy == .replaceAll {
            if cancelWaitingRecords() { pruneTerminalHistory() }
        } else if waitingJobCount >= Self.waitingJobLimit {
            throw ServiceFailure(
                code: "queue.full",
                message: "The speech queue is full (limit \(Self.waitingJobLimit)). Finish or cancel a job and try again."
            )
        }

        let job = SpeechJob(source: submission.source, title: title)
        records[job.id] = Record(
            job: job,
            pending: PendingSpeechJob(submission: submission, cleanedText: nil)
        )
        submissionOrder.insert(job.id, at: 0)
        if submission.queuePolicy == .interruptCurrent {
            runnableIDs.insert(job.id, at: 0)
        } else {
            runnableIDs.append(job.id)
        }
        checkpoint()
        return job
    }

    func claimNext() -> ClaimedJob? {
        guard claimedID == nil,
              let id = runnableIDs.first,
              let pending = records[id]?.pending else { return nil }
        runnableIDs.removeFirst()
        claimedID = id
        checkpoint()
        return ClaimedJob(id: id, pending: pending)
    }

    func recordCleanedText(
        _ cleaned: CleanedText,
        for id: UUID
    ) -> CleaningDisposition? {
        guard claimedID == id,
              var record = records[id],
              var pending = record.pending else { return nil }

        if !record.historyRemoved {
            record.job.title = cleaned.title
        }
        pending.cleanedText = cleaned
        record.pending = pending
        let needsConfirmation = cleaned.requiresLongTextConfirmation
            && !pending.submission.permitsLongText
        if needsConfirmation {
            record.job.state = .awaitingConfirmation
            record.job.progress = 0.05
            record.job.startedAt = record.job.startedAt ?? .now
            claimedID = nil
        }
        records[id] = record
        checkpoint()
        return needsConfirmation ? .awaitingConfirmation : .ready
    }

    func confirm(_ id: UUID) throws {
        guard var record = records[id],
              record.job.state == .awaitingConfirmation,
              record.pending?.cleanedText != nil else {
            throw ServiceFailure(
                code: "job.not_awaiting_confirmation",
                message: "This job is not waiting for confirmation."
            )
        }
        record.job.state = .queued
        records[id] = record
        runnableIDs.append(id)
        checkpoint()
    }

    func updateActive(_ id: UUID, state: SpeechJobState, progress: Double) -> Bool {
        guard claimedID == id,
              state != .queued,
              state != .awaitingConfirmation,
              !state.isTerminal,
              var record = records[id] else { return false }

        let stateChanged = state != record.job.state
        let boundedProgress = min(max(progress, 0), 1)
        guard stateChanged || boundedProgress != record.job.progress else { return false }
        record.job.startedAt = record.job.startedAt ?? .now
        record.job.state = state
        record.job.progress = boundedProgress
        records[id] = record
        if stateChanged { checkpoint() }
        return true
    }

    func finishActive(_ id: UUID, as outcome: TerminalOutcome) -> Bool {
        guard claimedID == id, let record = records[id] else {
            return false
        }
        claimedID = nil
        finishClaimed(record, as: outcome)
        return true
    }

    func detachActiveForCancellation() -> UUID? {
        guard let id = claimedID else { return nil }
        claimedID = nil
        records[id]?.pending = nil
        cancelingIDs.insert(id)
        checkpoint()
        return id
    }

    func finishCancellation(_ id: UUID) -> Bool {
        guard cancelingIDs.remove(id) != nil, let record = records[id] else {
            return false
        }
        finishClaimed(record, as: .canceled)
        return true
    }

    private func finishClaimed(_ record: Record, as outcome: TerminalOutcome) {
        let reconciliation = finish(record, as: outcome)
        if let reconciliation, record.job.source != .preview, !record.historyRemoved {
            reconcileHistory(reconciliation)
        }
        pruneTerminalHistory()
        checkpoint()
    }

    func cancelWaitingJob(_ id: UUID) -> Bool {
        guard id != claimedID, let record = records[id], record.pending != nil else {
            return false
        }
        runnableIDs.removeAll { $0 == id }
        finish(record, as: .canceled)
        pruneTerminalHistory()
        checkpoint()
        return true
    }

    func cancelWaitingJobs() -> Bool {
        guard cancelWaitingRecords() else { return false }
        pruneTerminalHistory()
        checkpoint()
        return true
    }

    func snapshot(playbackState: PlaybackState, playbackProgress: Double) -> Snapshot {
        var active = claimedID.flatMap { records[$0]?.job }
        let blocker = active.flatMap { queueBlock(for: $0, playbackState: playbackState) }
        if playbackState == .playing {
            active?.state = .playing
            active?.progress = playbackProgress
        }
        return Snapshot(
            activeJob: active,
            runnableJobs: runnableIDs.compactMap { records[$0]?.job },
            confirmationJobs: submissionOrder.compactMap { id in
                guard let job = records[id]?.job, job.state == .awaitingConfirmation else {
                    return nil
                }
                return job
            },
            blocker: blocker
        )
    }

    private func queueBlock(for job: SpeechJob, playbackState: PlaybackState) -> QueueBlockSnapshot? {
        guard !runnableIDs.isEmpty else { return nil }
        if playbackState == .paused || job.state == .paused {
            return QueueBlockSnapshot(
                reason: .playbackPaused,
                jobID: job.id,
                message: "Playback is paused. Resume, clear, or interrupt it to continue the queue."
            )
        }
        switch job.state {
        case .awaitingConfirmation:
            return QueueBlockSnapshot(
                reason: .awaitingConfirmation,
                jobID: job.id,
                message: "A speech job is waiting for long-text confirmation."
            )
        case .parsing, .preparing, .synthesizing, .buffering:
            return QueueBlockSnapshot(
                reason: .synthesisInProgress,
                jobID: job.id,
                message: "Another speech job is still being prepared."
            )
        default:
            return nil
        }
    }

    @discardableResult
    private func finish(_ record: Record, as outcome: TerminalOutcome) -> HistoryReconciliation? {
        var job = record.job
        let reconciliation: HistoryReconciliation?
        switch outcome {
        case .completed:
            job.state = .completed
            job.progress = 1
            reconciliation = nil
        case .canceled:
            job.state = .canceled
            reconciliation = .canceled(job.id)
        case .failed(let code, let message):
            job.state = .failed
            job.errorCode = code
            job.errorMessage = record.historyRemoved ? nil : message
            reconciliation = .failed(job.id, code: code)
        }
        job.finishedAt = .now
        records[job.id] = Record(job: job, pending: nil)
        return reconciliation
    }

    private func cancelWaitingRecords() -> Bool {
        var changed = false
        for id in submissionOrder where id != claimedID {
            guard let record = records[id], record.pending != nil else { continue }
            finish(record, as: .canceled)
            changed = true
        }
        runnableIDs.removeAll()
        return changed
    }

    @discardableResult
    private func pruneTerminalHistory() -> Bool {
        let oldest = submissionOrder.lazy
            .filter { self.records[$0]?.job.state.isTerminal == true }
            .dropFirst(Self.terminalHistoryLimit)
        let evicted = Set(oldest)
        guard !evicted.isEmpty else { return false }
        for id in evicted { records[id] = nil }
        submissionOrder.removeAll { evicted.contains($0) }
        return true
    }

    private func recover() {
        guard let journal = journalStore.load() else { return }
        var interruptedIDs: [UUID] = []
        var changed = journal.activeJobID != nil || !journal.queuedJobIDs.isEmpty
        for var job in journal.jobs {
            guard records[job.id] == nil else {
                changed = true
                continue
            }
            if !job.state.isTerminal {
                if job.source != .preview { interruptedIDs.append(job.id) }
                job.state = .canceled
                job.finishedAt = .now
                changed = true
            }
            records[job.id] = Record(job: job, pending: nil)
            submissionOrder.append(job.id)
        }

        // Reconcile history before replacing the journal so another restart can
        // still find interrupted jobs if the process exits during cleanup.
        reconcileHistory(.interrupted(interruptedIDs))
        if pruneTerminalHistory() || changed { checkpoint() }
    }

    private func checkpoint() {
        do {
            try saveJournal()
        } catch {
            logger.error("Speech job journal could not be saved")
        }
    }

    private func saveJournal() throws {
        let journal = JobJournal(
            jobs: jobs.map { job in
                // For short submissions the generated title can be the entire speech.
                guard !job.state.isTerminal else { return job }
                var metadata = job
                metadata.title = SpeechTitleGenerator.fallbackTitle
                return metadata
            },
            queuedJobIDs: runnableIDs,
            activeJobID: claimedID
        )
        try journalStore.save(journal)
    }
}
