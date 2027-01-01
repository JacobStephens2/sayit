import Foundation
import SayItCore
import SayItProtocol

/// One in-flight model acquisition: catalog install, managed-dependency
/// repair, or local import. The acquisition stays in flight through the
/// verifying tail, and this session is the only writer of download progress,
/// the install error, and the published installed set.
@MainActor
final class ModelInstallationSession {
    struct Publication: Equatable {
        var download: ModelDownloadProgress?
        var installError: ModelInstallErrorSnapshot?
        var installedModelIDs: Set<ModelID>
        var statusText: String?
    }

    struct Change {
        var statusText: String?
        var refreshModelCatalog = false
        var diagnosticsChanged = false
        var clearServiceError = false
    }

    typealias FileProgressHandler = @MainActor (ModelDownloadProgress) -> Void

    private let modelManager: ModelManager
    private let prepareTextProcessor: (ModelDescriptor) async throws -> Void
    private let diagnostics: DiagnosticRecorder
    private let communityModelResolver = CommunityModelResolver()

    private var generation: UInt64 = 0
    private var activeGeneration: UInt64?
    private var cancelingGeneration: UInt64?
    private var acquisition: Task<Void, Never>?
    private var inFlightModelID: ModelID?
    private var tailStamped = false
    private var isClosed = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    private(set) var publication = Publication(
        download: nil,
        installError: nil,
        installedModelIDs: [],
        statusText: nil
    )
    /// Handler for the acquisition that most recently published progress.
    /// A retained earlier handler can still deliver a report; that report
    /// must not overwrite a newer acquisition.
    private(set) var fileProgressHandler: FileProgressHandler?
    var onChange: ((Change) -> Void)?

    init(
        modelManager: ModelManager,
        prepareTextProcessor: @escaping (ModelDescriptor) async throws -> Void,
        diagnostics: DiagnosticRecorder
    ) {
        self.modelManager = modelManager
        self.prepareTextProcessor = prepareTextProcessor
        self.diagnostics = diagnostics
    }

    func loadInstalledModels() async {
        let ids = await modelManager.installedModelIDs()
        publication.installedModelIDs = publishedInstalledIDs(ids)
    }

    func install(_ id: ModelID) async throws {
        let generation = try reserve()
        let known = await modelManager.models()
        guard activeGeneration == generation else { return }
        guard !isClosed, cancelingGeneration != generation else {
            abandon(generation)
            throw CancellationError()
        }
        guard let model = known.first(where: { $0.id == id }) else {
            abandon(generation)
            throw ServiceFailure(
                code: "model.not_found",
                message: "The requested model was not found."
            )
        }

        beginQueued(model, generation: generation)
        let task = Task<Void, Never> { [weak self] in
            await self?.performCatalogInstall(model, generation: generation)
        }
        acquisition = task
        resumeIdleWaiters()
    }

    func importDirectory(_ source: URL) async throws {
        let generation = try reserve()
        let task = Task<Void, Error> { [weak self] in
            guard let self else { return }
            try await self.performImport(source, generation: generation)
        }
        // Canceling the joined task must cancel the work. Awaiting `task`
        // from a second unstructured task does not do that on its own.
        acquisition = Task {
            await withTaskCancellationHandler {
                _ = try? await task.value
            } onCancel: {
                task.cancel()
            }
        }
        resumeIdleWaiters()
        try await task.value
    }

    func cancel() {
        guard let generation = activeGeneration else {
            guard let download = publication.download,
                  download.state == .paused || download.state == .failed else {
                return
            }
            publication.download = nil
            publication.installError = nil
            publish(Change(statusText: "Ready to speak"))
            return
        }
        guard cancelingGeneration != generation else { return }
        cancelingGeneration = generation
        if let current = publication.download {
            publication.download = ModelDownloadProgress(
                modelID: current.modelID,
                state: .canceling,
                completedBytes: current.completedBytes,
                totalBytes: current.totalBytes,
                bytesPerSecond: 0
            )
            publish(Change(statusText: "Canceling model download"))
        }
        acquisition?.cancel()
        if let modelID = inFlightModelID ?? publication.download?.modelID {
            Task { [modelManager] in
                await modelManager.cancelInstall(modelID)
            }
        }
    }

    /// Cancels the in-flight acquisition and waits until it has finished.
    /// A reservation that has not become a task yet is waited out as well.
    func shutdown() async {
        isClosed = true
        if acquisition == nil, activeGeneration != nil {
            await withCheckedContinuation { continuation in
                idleWaiters.append(continuation)
            }
        }
        let task = acquisition
        task?.cancel()
        if let modelID = inFlightModelID ?? publication.download?.modelID {
            await modelManager.cancelInstall(modelID)
        }
        await task?.value
    }

    private func reserve() throws -> UInt64 {
        if isClosed {
            throw CancellationError()
        }
        guard activeGeneration == nil, acquisition == nil else {
            throw ServiceFailure(
                code: "model.download_in_progress",
                message: "Another model download is already in progress."
            )
        }
        generation &+= 1
        activeGeneration = generation
        tailStamped = false
        cancelingGeneration = nil
        return generation
    }

    private func abandon(_ generation: UInt64) {
        guard activeGeneration == generation else { return }
        activeGeneration = nil
        inFlightModelID = nil
        tailStamped = false
        acquisition = nil
        cancelingGeneration = nil
        resumeIdleWaiters()
    }

    private func beginQueued(_ model: ModelDescriptor, generation: UInt64) {
        inFlightModelID = model.id
        tailStamped = false
        publication.installedModelIDs.remove(model.id)
        publication.installError = nil
        publication.download = ModelDownloadProgress(
            modelID: model.id,
            state: .queued,
            completedBytes: 0,
            totalBytes: model.downloadByteCount,
            bytesPerSecond: 0
        )
        fileProgressHandler = { [weak self] progress in
            self?.applyFileProgress(progress, generation: generation)
        }
        publish(
            Change(
                statusText: "Preparing model download",
                clearServiceError: true
            )
        )
    }

    private func performCatalogInstall(
        _ model: ModelDescriptor,
        generation: UInt64
    ) async {
        if isClosed
            || activeGeneration != generation
            || cancelingGeneration == generation {
            await finishCanceled(model.id, generation: generation)
            return
        }
        do {
            let reportProgress = fileProgressHandler
            try await modelManager.install(model.id) { progress in
                await reportProgress?(progress)
            }
            try Task.checkCancellation()
            try await finishTail(
                model,
                generation: generation,
                refreshCatalog: true
            )
        } catch is CancellationError {
            await finishCanceled(model.id, generation: generation)
        } catch {
            await finishFailed(error, modelID: model.id, generation: generation)
        }
    }

    private func performImport(
        _ source: URL,
        generation: UInt64
    ) async throws {
        let model: ModelDescriptor
        do {
            model = try await communityModelResolver.resolveLocal(
                directory: source
            )
        } catch {
            abandon(generation)
            throw error
        }
        guard activeGeneration == generation,
              !isClosed,
              cancelingGeneration != generation else {
            abandon(generation)
            throw CancellationError()
        }
        inFlightModelID = model.id
        publication.installedModelIDs.remove(model.id)
        publish(Change())
        do {
            try await modelManager.importLocalModel(model, from: source)
            try Task.checkCancellation()
            try await finishTail(
                model,
                generation: generation,
                refreshCatalog: false
            )
        } catch is CancellationError {
            await finishCanceled(model.id, generation: generation)
            throw CancellationError()
        } catch {
            await finishFailed(error, modelID: model.id, generation: generation)
            throw error
        }
    }

    private func finishTail(
        _ model: ModelDescriptor,
        generation: UInt64,
        refreshCatalog: Bool
    ) async throws {
        guard activeGeneration == generation else { return }
        let current = publication.download
        let total = current?.totalBytes ?? model.estimatedDiskBytes
        let completed = current?.completedBytes ?? total
        publication.download = ModelDownloadProgress(
            modelID: model.id,
            state: .verifying,
            completedBytes: completed,
            totalBytes: total,
            bytesPerSecond: 0
        )
        publish(Change(statusText: "Finishing model setup"))

        try Task.checkCancellation()
        try await prepareTextProcessor(model)
        try ensureStillCurrent(generation)
        try await modelManager.markDependenciesVerified(model.id)
        // The stamp hop can overlap cancel. Do not publish if cancel won.
        try ensureStillCurrent(generation)
        tailStamped = true

        let ids = await modelManager.installedModelIDs()
        try ensureStillCurrent(generation)
        inFlightModelID = nil
        publication.installedModelIDs = ids
        publication.download = nil
        publication.installError = nil
        abandon(generation)
        publish(
            Change(
                statusText: "Ready to speak",
                refreshModelCatalog: refreshCatalog
            )
        )
    }

    private func ensureStillCurrent(_ generation: UInt64) throws {
        guard activeGeneration == generation,
              cancelingGeneration != generation,
              !Task.isCancelled else {
            throw CancellationError()
        }
    }

    private func finishCanceled(_ id: ModelID, generation: UInt64) async {
        guard activeGeneration == generation else { return }
        let current = publication.download
        publication.download = ModelDownloadProgress(
            modelID: id,
            state: .paused,
            completedBytes: current?.completedBytes ?? 0,
            totalBytes: current?.totalBytes ?? 0,
            bytesPerSecond: 0
        )
        abandon(generation)
        publish(Change(statusText: "Download paused"))
    }

    private func finishFailed(
        _ error: Error,
        modelID: ModelID,
        generation: UInt64
    ) async {
        guard activeGeneration == generation else { return }
        let current = publication.download
        let systemError = error as NSError
        // Never export descriptions, userInfo, URLs, or arbitrary domains.
        let diagnosticDomain: String? = switch systemError.domain {
        case NSCocoaErrorDomain, NSURLErrorDomain, NSPOSIXErrorDomain:
            systemError.domain
        default:
            nil
        }
        let diagnosticCode = diagnosticDomain == nil ? nil : systemError.code
        await diagnostics.record(
            DiagnosticEvent(
                severity: .error,
                category: .download,
                code: "model.install_failed",
                errorDomain: diagnosticDomain,
                errorCode: diagnosticCode
            )
        )
        // Cancel can overwrite the row while the diagnostic is recorded.
        // Put the failed row back after that hop so it cannot stick on canceling.
        guard activeGeneration == generation else { return }
        publication.download = ModelDownloadProgress(
            modelID: modelID,
            state: .failed,
            completedBytes: current?.completedBytes ?? 0,
            totalBytes: current?.totalBytes ?? 0,
            bytesPerSecond: 0
        )
        publication.installError = ModelInstallErrorSnapshot(
            modelID: modelID.rawValue,
            message: error.localizedDescription
        )
        abandon(generation)
        publish(
            Change(
                statusText: "Model download failed",
                diagnosticsChanged: true
            )
        )
    }

    private func applyFileProgress(
        _ progress: ModelDownloadProgress,
        generation: UInt64
    ) {
        guard generation == activeGeneration,
              cancelingGeneration != generation,
              acquisition != nil else {
            return
        }
        let visible = if progress.state == .installed {
            ModelDownloadProgress(
                modelID: progress.modelID,
                state: .verifying,
                completedBytes: progress.completedBytes,
                totalBytes: progress.totalBytes,
                bytesPerSecond: 0
            )
        } else {
            progress
        }
        publication.download = visible
        publish(
            Change(
                statusText: visible.state == .verifying
                    ? "Finishing model setup"
                    : "Downloading model"
            )
        )
    }

    private func publishedInstalledIDs(_ fileIDs: Set<ModelID>) -> Set<ModelID> {
        guard let inFlightModelID, !tailStamped else { return fileIDs }
        var ids = fileIDs
        ids.remove(inFlightModelID)
        return ids
    }

    private func publish(_ change: Change) {
        if let statusText = change.statusText {
            publication.statusText = statusText
        }
        onChange?(change)
    }

    private func resumeIdleWaiters() {
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}
