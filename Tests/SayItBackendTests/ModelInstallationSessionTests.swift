import Foundation
import SayItCore
import SayItProtocol
import Testing
@testable import SayItBackend

@Suite("Model installation session", .serialized)
@MainActor
struct ModelInstallationSessionTests {
    @Test("The verifying tail withholds the installed id and rejects overlap")
    func tailWithholdsInstalledIDAndRejectsOverlap() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        await fixture.activate()
        let folder = try fixture.makeImportFolder("import-a")
        let otherFolder = try fixture.makeImportFolder("import-b")

        let importing = Task { @MainActor in
            try await fixture.session.importDirectory(folder)
        }
        try await waitForEntries(fixture.gate, count: 1)

        let modelID = try #require(fixture.session.publication.download?.modelID)
        let duringTail = fixture.session.publication
        #expect(duringTail.download?.state == .verifying)
        #expect(duringTail.installError == nil)
        #expect(duringTail.installedModelIDs.contains(modelID) == false)
        #expect(await fixture.modelManager.installedModelIDs().contains(modelID))

        let beforeOverlap = fixture.session.publication
        #expect(
            await failureCode {
                try await fixture.session.install(fixture.model.id)
            } == "model.download_in_progress"
        )
        #expect(
            await failureCode {
                try await fixture.session.importDirectory(otherFolder)
            } == "model.download_in_progress"
        )
        #expect(fixture.session.publication == beforeOverlap)

        await fixture.gate.release()
        try await importing.value
        #expect(fixture.session.publication.download == nil)
        #expect(fixture.session.publication.installError == nil)
        #expect(fixture.session.publication.installedModelIDs.contains(modelID))
        #expect(fixture.session.publication.statusText == "Ready to speak")
        #expect(fixture.loader.preparedModelIDs == [modelID])
    }

    @Test("A stale progress update does not overwrite a newer acquisition")
    func staleProgressDoesNotOverwriteNewerAcquisition() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        await fixture.activate()

        try await fixture.session.install(fixture.model.id)
        try await waitForEntries(fixture.gate, count: 1)
        let stale = try #require(fixture.session.fileProgressHandler)
        await fixture.gate.release()
        try await waitForPublication(fixture.session) { publication in
            publication.download == nil
                && publication.installedModelIDs.contains(fixture.model.id)
        }

        try await fixture.session.install(fixture.model.id)
        try await waitForEntries(fixture.gate, count: 2)
        let duringNewAcquisition = fixture.session.publication
        #expect(duringNewAcquisition.download?.state == .verifying)
        #expect(
            duringNewAcquisition.installedModelIDs.contains(fixture.model.id)
                == false
        )
        stale(
            ModelDownloadProgress(
                modelID: fixture.model.id,
                state: .downloading,
                completedBytes: 999,
                totalBytes: 1_000,
                bytesPerSecond: 9
            )
        )
        #expect(fixture.session.publication == duringNewAcquisition)

        await fixture.gate.release()
        try await waitForPublication(fixture.session) { publication in
            publication.download == nil
                && publication.installedModelIDs.contains(fixture.model.id)
        }
    }

    @Test("Cancel dismisses a paused row and a failed row")
    func dismissClearsPausedOrFailedRow() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        await fixture.activate()
        #expect(fixture.session.publication.installedModelIDs.contains(fixture.model.id))

        try await fixture.session.install(fixture.model.id)
        try await waitForEntries(fixture.gate, count: 1)
        fixture.session.fileProgressHandler?(
            ModelDownloadProgress(
                modelID: fixture.model.id,
                state: .downloading,
                completedBytes: 42,
                totalBytes: 80,
                bytesPerSecond: 3
            )
        )
        #expect(fixture.session.publication.download?.completedBytes == 42)
        fixture.session.cancel()
        #expect(fixture.session.publication.download?.state == .canceling)
        #expect(fixture.session.publication.download?.completedBytes == 42)
        await fixture.gate.release()
        try await waitForPublication(fixture.session) { publication in
            publication.download?.state == .paused
        }
        #expect(fixture.session.publication.download?.completedBytes == 42)
        #expect(fixture.session.publication.download?.totalBytes == 80)
        #expect(fixture.session.publication.installError == nil)
        #expect(
            fixture.session.publication.installedModelIDs.contains(fixture.model.id)
                == false
        )
        #expect(await fixture.modelManager.installedModelIDs().contains(fixture.model.id))

        fixture.session.cancel()
        #expect(fixture.session.publication.download == nil)
        #expect(fixture.session.publication.installError == nil)

        fixture.script.push(
            NSError(
                domain: NSPOSIXErrorDomain,
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "Permission denied"]
            )
        )
        try await fixture.session.install(fixture.model.id)
        try await waitForEntries(fixture.gate, count: 2)
        await fixture.gate.release()
        try await waitForPublication(fixture.session) { publication in
            publication.download?.state == .failed
        }
        #expect(fixture.session.publication.installError?.modelID == fixture.model.id.rawValue)
        #expect(fixture.session.publication.installError?.message == "Permission denied")
        #expect(
            fixture.session.publication.installedModelIDs.contains(fixture.model.id)
                == false
        )
        let posix = try #require(await installFailure(fixture.diagnostics))
        #expect(posix.errorDomain == NSPOSIXErrorDomain)
        #expect(posix.errorCode == 13)

        fixture.session.cancel()
        #expect(fixture.session.publication.download == nil)
        #expect(fixture.session.publication.installError == nil)

        fixture.script.push(
            NSError(
                domain: "example.secret",
                code: 42,
                userInfo: [NSLocalizedDescriptionKey: "secret detail"]
            )
        )
        try await fixture.session.install(fixture.model.id)
        try await waitForEntries(fixture.gate, count: 3)
        await fixture.gate.release()
        try await waitForPublication(fixture.session) { publication in
            publication.download?.state == .failed
                && publication.installError?.message == "secret detail"
        }
        let custom = try #require(await installFailure(fixture.diagnostics, index: 1))
        #expect(custom.code == "model.install_failed")
        #expect(custom.errorDomain == nil)
        #expect(custom.errorCode == nil)
        let encoded = try JSONEncoder.sayIt.encode(custom)
        let encodedText = String(decoding: encoded, as: UTF8.self)
        #expect(encodedText.contains("example.secret") == false)
        #expect(encodedText.contains("secret detail") == false)

        fixture.session.cancel()
        #expect(fixture.session.publication.download == nil)
        #expect(fixture.session.publication.installError == nil)
    }

    @Test("An unknown model does not publish a download row")
    func unknownModelDoesNotPublishDownloadRow() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        await fixture.activate()
        let before = fixture.session.publication
        #expect(
            await failureCode {
                try await fixture.session.install(ModelID("missing"))
            } == "model.not_found"
        )
        #expect(fixture.session.publication == before)
        #expect(fixture.session.publication.download == nil)
    }

    @Test("Cancel during the stamp hop pauses and does not publish the model")
    func cancelDuringStampDoesNotPublishInstalled() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let sessionBox = SessionBox()
        let session = ModelInstallationSession(
            modelManager: fixture.modelManager,
            prepareTextProcessor: { _ in
                Task { @MainActor in
                    sessionBox.session?.cancel()
                }
            },
            diagnostics: fixture.diagnostics
        )
        sessionBox.session = session
        await session.loadInstalledModels()
        try await session.install(fixture.model.id)
        try await waitForPublication(session) { publication in
            publication.statusText == "Ready to speak"
                || publication.statusText == "Download paused"
        }
        #expect(session.publication.download?.state == .paused)
        #expect(
            session.publication.installedModelIDs.contains(fixture.model.id)
                == false
        )
    }

    @Test("Cancel during the failure diagnostic does not stick on canceling")
    func cancelDuringFailureDiagnosticReachesTerminalRow() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let sessionBox = SessionBox()
        let session = ModelInstallationSession(
            modelManager: fixture.modelManager,
            prepareTextProcessor: { _ in
                Task { @MainActor in
                    sessionBox.session?.cancel()
                }
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: 13,
                    userInfo: [NSLocalizedDescriptionKey: "Permission denied"]
                )
            },
            diagnostics: fixture.diagnostics
        )
        sessionBox.session = session
        await session.loadInstalledModels()
        try await session.install(fixture.model.id)
        try await waitForPublication(session) { publication in
            publication.statusText == "Model download failed"
                || publication.statusText == "Download paused"
        }
        #expect(
            session.publication.download?.state == .paused
                || session.publication.download?.state == .failed
        )
        session.cancel()
        #expect(session.publication.download == nil)
        #expect(session.publication.installError == nil)
    }
}

@MainActor
private final class SessionBox {
    var session: ModelInstallationSession?
}

@MainActor
private final class InstallationFixture {
    let root: URL
    let modelManager: ModelManager
    let diagnostics: DiagnosticRecorder
    let loader: ScriptedSpeechModelLoader
    let session: ModelInstallationSession
    let gate: PreparationGate
    let script: PrepareScript
    let model: ModelDescriptor

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "SayItInstallationSession-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let directories = try AppDirectories.testing(root: root)
        model = Self.catalogModel()
        let catalog = ModelCatalog(
            schemaVersion: 1,
            generatedAt: "test",
            models: [model]
        )
        modelManager = ModelManager(
            catalog: catalog,
            directories: directories,
            activeModelID: ModelID("active")
        )
        diagnostics = DiagnosticRecorder(
            fileURL: directories.diagnostics.appending(path: "events.jsonl")
        )
        let loader = ScriptedSpeechModelLoader(session: nil)
        let gate = PreparationGate()
        let script = PrepareScript()
        self.loader = loader
        self.gate = gate
        self.script = script
        session = ModelInstallationSession(
            modelManager: modelManager,
            prepareTextProcessor: { model in
                await gate.wait()
                if let error = script.pop() {
                    throw error
                }
                try await loader.prepareDependencies(for: model)
            },
            diagnostics: diagnostics
        )
        try seedInstalledSnapshot(directories: directories)
    }

    func activate() async {
        await session.loadInstalledModels()
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func makeImportFolder(_ name: String) throws -> URL {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )
        try Data(#"{"model_type":"qwen3_tts"}"#.utf8).write(
            to: folder.appending(path: "config.json")
        )
        try Data([1, 2, 3, 4]).write(
            to: folder.appending(path: "model.safetensors")
        )
        return folder
    }

    private func seedInstalledSnapshot(directories: AppDirectories) throws {
        let relativePath = "\(model.id.rawValue)/\(model.revision)"
        let directory = directories.models.appending(
            path: relativePath,
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let installation = ModelInstallation(
            modelID: model.id,
            revision: model.revision,
            installedBytes: model.estimatedDiskBytes,
            verifiedAt: .now,
            dependenciesVerifiedAt: .now,
            relativePath: relativePath
        )
        try JSONEncoder.sayIt.encode(installation).write(
            to: directory.appending(path: "installation.json")
        )
    }

    private static func catalogModel() -> ModelDescriptor {
        ModelDescriptor(
            id: ModelID("catalog-model"),
            displayName: "Catalog Model",
            family: "Tests",
            repository: "tests/catalog-model",
            revision: "rev",
            modelType: "qwen3_tts",
            parameterCount: "1",
            quantization: "none",
            languages: ["en"],
            voices: ["test-voice"],
            defaultVoice: "test-voice",
            defaultLanguage: "en",
            capabilities: ModelCapabilities(
                presetVoices: true,
                voiceDescription: false,
                voiceCloning: false,
                streaming: false,
                longForm: true,
                languageSelection: true,
                requiresReferenceAudio: false
            ),
            playbackMode: .buffered,
            files: [],
            estimatedDiskBytes: 128,
            estimatedPeakMemoryBytes: 1,
            hardwareTier: .base,
            license: ModelLicense(
                identifier: "test",
                url: URL(string: "https://example.invalid")!,
                commercialUseAllowed: true,
                requiresAcceptance: false
            ),
            stability: .stable,
            testedMLXAudioVersion: "test",
            testedDate: "test"
        )
    }
}

private actor PreparationGate {
    private var entries = 0
    private var permits = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func entryCount() -> Int {
        entries
    }

    func wait() async {
        entries += 1
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            permits += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}

private final class PrepareScript: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [NSError] = []

    func push(_ error: NSError) {
        lock.lock()
        errors.append(error)
        lock.unlock()
    }

    func pop() -> NSError? {
        lock.lock()
        defer { lock.unlock() }
        guard !errors.isEmpty else { return nil }
        return errors.removeFirst()
    }
}

@MainActor
private func waitForEntries(_ gate: PreparationGate, count: Int) async throws {
    for _ in 0..<400 {
        if await gate.entryCount() >= count { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw InstallationTestError.timedOut
}

@MainActor
private func waitForPublication(
    _ session: ModelInstallationSession,
    until matches: (ModelInstallationSession.Publication) -> Bool
) async throws {
    for _ in 0..<400 {
        if matches(session.publication) { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw InstallationTestError.timedOut
}

private enum InstallationTestError: Error {
    case timedOut
}

@MainActor
private func failureCode(
    _ body: () async throws -> Void
) async -> String {
    do {
        try await body()
        return "no-error"
    } catch let failure as ServiceFailure {
        return failure.code
    } catch {
        return "unexpected"
    }
}

private func installFailure(
    _ diagnostics: DiagnosticRecorder,
    index: Int = 0
) async -> DiagnosticEvent? {
    let events = await diagnostics.events().filter {
        $0.code == "model.install_failed"
    }
    guard events.indices.contains(index) else { return nil }
    return events[index]
}
