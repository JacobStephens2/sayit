import Foundation

import Observation
import OSLog
import SayItCore
import SayItProtocol
import SwiftData

@MainActor
@Observable
final class HistoryStore {
    let container: ModelContainer
    private let context: ModelContext
    private let fetchVisible: @MainActor (ModelContext, FetchDescriptor<SpeechItem>) throws -> [SpeechItem]
    private let saveContext: @MainActor (ModelContext) throws -> Void
    private let logger = Logger(subsystem: "sh.sayit.mac.agent", category: "history")
    private let directories: AppDirectories
    private let titleGenerator = SpeechTitleGenerator()
    @ObservationIgnored var onRemoval: (@MainActor (Set<UUID>, () throws -> Void) throws -> Void)?
    private(set) var items: [HistoryItemSnapshot] = []
    private(set) var revision: UInt64 = 0

    init(
        directories: AppDirectories,
        fetchVisible: @escaping @MainActor (ModelContext, FetchDescriptor<SpeechItem>) throws -> [SpeechItem] = {
            try $0.fetch($1)
        },
        saveContext: @escaping @MainActor (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        self.fetchVisible = fetchVisible
        self.saveContext = saveContext
        self.directories = directories
        let configuration = ModelConfiguration(
            "SayItHistory",
            schema: Schema([SpeechItem.self]),
            url: directories.applicationSupport.appending(path: "History.store")
        )
        container = try ModelContainer(
            for: SpeechItem.self,
            configurations: configuration
        )
        context = ModelContext(container)
        context.autosaveEnabled = false
        try reload()
        try removeUnreferencedAudio()
    }

    private func removeUnreferencedAudio() throws {
        // The visible history is limited to 500 items. Older recordings can still be pinned.
        var descriptor = FetchDescriptor<SpeechItem>()
        descriptor.propertiesToFetch = [\.audioRelativePath]
        let stored = try context.fetch(descriptor)
        let referenced = Set(stored.compactMap(\.audioRelativePath))
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let files = try FileManager.default.contentsOfDirectory(
            at: directories.historyAudio,
            includingPropertiesForKeys: Array(keys)
        )
        for file in files {
            let name = file.lastPathComponent
            guard AudioArchive.isArchiveFile(name),
                  !referenced.contains(name),
                  let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    func begin(_ request: SpeechRequest) throws {
        let item = SpeechItem(
            id: request.id,
            title: request.cleanedText.title,
            cleanedText: request.cleanedText.text,
            createdAt: request.createdAt,
            triggerSourceRawValue: request.source.rawValue,
            modelIDRawValue: request.model.id.rawValue,
            modelRevision: request.model.revision,
            voice: request.voice,
            voiceModeRawValue: request.voiceMode.rawValue,
            voiceProfileID: request.voiceProfileID,
            voiceProfileName: request.voiceProfileName,
            language: request.language,
            characterCount: request.cleanedText.characterCount
        )
        context.insert(item)
        try saveChanges()
    }

    func complete(
        id: UUID,
        duration: TimeInterval,
        audioRelativePath: String,
        audioByteCount: Int64,
        spokenChunks: [PlaybackTextChunk] = []
    ) throws {
        let row = try item(with: id)
        guard let item = row, item.stateRawValue == SpeechItemState.generating.rawValue else {
            // A terminal outcome or removal can win the race with the archive.
            if audioRelativePath == AudioArchive.recordingName(for: id),
               row?.audioRelativePath != audioRelativePath {
                try FileManager.default.removeItem(
                    at: directories.historyAudio.appending(path: audioRelativePath)
                )
            }
            return
        }
        item.playbackTimingData = try JSONEncoder().encode(spokenChunks)
        item.duration = duration
        item.audioRelativePath = audioRelativePath
        item.audioByteCount = audioByteCount
        item.stateRawValue = SpeechItemState.completed.rawValue
        item.updatedAt = .now
        try saveChanges()
    }

    func playbackTiming(id: UUID) throws -> [PlaybackTextChunk] {
        guard let item = try item(with: id), let data = item.playbackTimingData,
              let chunks = try? JSONDecoder().decode([PlaybackTextChunk].self, from: data)
        else { return [] }
        // Missing/corrupt timing must never prevent replaying a valid recording.
        var textEnd = 0
        var audioStart: TimeInterval = 0
        for chunk in chunks {
            guard chunk.textStart >= textEnd, chunk.textEnd > chunk.textStart,
                  chunk.textEnd <= item.characterCount,
                  chunk.audioStart.isFinite, chunk.audioStart >= audioStart,
                  chunk.audioStart <= item.duration,
                  let end = chunk.audioEnd, end.isFinite,
                  end >= chunk.audioStart, end <= item.duration else { return [] }
            textEnd = chunk.textEnd
            audioStart = chunk.audioStart
        }
        return chunks
    }

    func reconcile(_ outcome: SpeechQueue.HistoryReconciliation) {
        switch outcome {
        case .interrupted(let ids):
            for id in ids {
                do {
                    try markIncomplete(id: id, state: .canceled)
                } catch {
                    logger.error("Could not reconcile interrupted speech history")
                }
            }
        case .canceled(let id):
            settlePending(id: id, state: .canceled)
        case .failed(let id, let code):
            settlePending(id: id, state: .failed, code: code)
        }
    }

    enum Settlement: Equatable {
        case unchanged
        case saved
        case writeFailed
    }

    @discardableResult
    func settlePending(id: UUID, state: SpeechItemState, code: String? = nil) -> Settlement {
        do {
            guard let item = try item(with: id),
                  item.stateRawValue == SpeechItemState.generating.rawValue else { return .unchanged }
            try markIncomplete(item, state: state, code: code)
            return .saved
        } catch {
            logger.error("Could not settle pending speech history")
            return .writeFailed
        }
    }

    func markIncomplete(id: UUID, state: SpeechItemState, code: String? = nil) throws {
        guard let item = try item(with: id) else { return }
        try markIncomplete(item, state: state, code: code)
    }

    private func markIncomplete(_ item: SpeechItem, state: SpeechItemState, code: String?) throws {
        if let relativePath = item.audioRelativePath {
            try? FileManager.default.removeItem(
                at: directories.historyAudio.appending(path: relativePath)
            )
        }
        item.playbackTimingData = nil
        item.audioRelativePath = nil
        item.audioByteCount = 0
        item.duration = 0
        item.stateRawValue = state.rawValue
        item.failureCode = code
        item.updatedAt = .now
        try saveChanges()
    }

    func togglePinned(id: UUID) throws {
        guard let item = try item(with: id) else { return }
        item.isPinned.toggle()
        item.updatedAt = .now
        try saveChanges()
    }

    func remove(id: UUID) throws {
        guard let item = try item(with: id) else { return }
        try remove([item])
    }

    func removeAll(including activeJobID: UUID? = nil) throws {
        try remove(context.fetch(FetchDescriptor<SpeechItem>()), including: activeJobID)
    }

    private func remove(_ stored: [SpeechItem], including activeJobID: UUID? = nil) throws {
        var ids = Set(stored.map(\.id))
        // A claimed job can still be parsing its input before begin creates a row.
        if let activeJobID { ids.insert(activeJobID) }
        guard !ids.isEmpty else { return }
        if let onRemoval {
            try onRemoval(ids) { try delete(stored) }
        } else {
            try delete(stored)
        }
    }

    private func delete(_ stored: [SpeechItem]) throws {
        guard !stored.isEmpty else { return }
        for item in stored {
            if let relativePath = item.audioRelativePath {
                let url = directories.historyAudio.appending(path: relativePath)
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
        for item in stored {
            context.delete(item)
        }
        try saveChanges()
    }

    func enforceRetention(period: RetentionPeriod, quotaBytes: Int64) throws {
        let descriptor = FetchDescriptor<SpeechItem>()
        let stored = try context.fetch(descriptor)
        let candidates = stored.map {
            RetentionCandidate(
                id: $0.id,
                updatedAt: $0.updatedAt,
                audioByteCount: $0.audioByteCount,
                isPinned: $0.isPinned
            )
        }
        let identifiers = RetentionPlanner().identifiersToRemove(
            from: candidates,
            period: period,
            quotaBytes: quotaBytes
        )
        try remove(stored.filter { identifiers.contains($0.id) })
    }

    func audioURL(for snapshot: HistoryItemSnapshot) -> URL? {
        snapshot.audioRelativePath.map { directories.historyAudio.appending(path: $0) }
    }

    func search(_ text: String) -> [HistoryItemSnapshot] {
        guard !text.isEmpty else { return items }
        return items.filter {
            $0.title.localizedStandardContains(text)
                || $0.cleanedText.localizedStandardContains(text)
        }
    }

    private func item(with id: UUID) throws -> SpeechItem? {
        var descriptor = FetchDescriptor<SpeechItem>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    private func saveChanges() throws {
        do {
            try saveContext(context)
        } catch {
            context.rollback()
            logger.error("Speech history could not be saved")
            throw error
        }
        revision &+= 1
        // A refresh error after commit must not invalidate a saved recording.
        do {
            try reload()
        } catch {
            logger.error("Could not reload saved speech history")
        }
    }

    private func reload() throws {
        var descriptor = FetchDescriptor<SpeechItem>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = 500
        var repairedTitle = false
        items = try fetchVisible(context, descriptor).map {
            let storedTitle = titleGenerator.title(from: $0.title)
            let title = storedTitle == SpeechTitleGenerator.fallbackTitle
                ? titleGenerator.title(from: $0.cleanedText)
                : storedTitle
            if $0.title != title {
                $0.title = title
                repairedTitle = true
            }
            return HistoryItemSnapshot(
                id: $0.id,
                title: title,
                cleanedText: $0.cleanedText,
                createdAt: $0.createdAt,
                modelID: ModelID($0.modelIDRawValue),
                voice: $0.voice,
                voiceMode: VoiceSynthesisMode(
                    rawValue: $0.voiceModeRawValue ?? ""
                ) ?? .standard,
                voiceProfileID: $0.voiceProfileID,
                voiceProfileName: $0.voiceProfileName,
                language: $0.language,
                duration: $0.duration,
                audioRelativePath: $0.audioRelativePath,
                state: SpeechItemState(rawValue: $0.stateRawValue) ?? .failed,
                isPinned: $0.isPinned
            )
        }
        if repairedTitle {
            try context.save()
        }
    }
}
