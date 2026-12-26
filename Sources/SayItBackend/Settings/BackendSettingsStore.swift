import Foundation
import SayItCore
import SayItProtocol

@MainActor
final class BackendSettingsStore {
    private let fileURL: URL
    private(set) var value: BackendSettingsSnapshot

    init(directory: URL) {
        fileURL = directory.appending(path: "Backend Settings.json")
        let decoder = JSONDecoder.sayIt
        decoder.userInfo[BackendSettingsSnapshot.loadingStoredSettings] = true
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? decoder.decode(
               BackendSettingsSnapshot.self,
               from: data
           ) {
            value = decoded.restoringInvalidRanges()
        } else {
            value = BackendSettingsSnapshot()
        }
    }

    func update(_ settings: BackendSettingsSnapshot) throws {
        try settings.validateRanges()
        guard (1_024...65_535).contains(settings.httpPort) else {
            throw ServiceFailure(
                code: "settings.invalid_http_port",
                message: "The HTTP port must be between 1024 and 65535."
            )
        }
        let data = try JSONEncoder.sayIt.encode(settings)
        try data.write(to: fileURL, options: .atomic)
        value = settings
    }
}
