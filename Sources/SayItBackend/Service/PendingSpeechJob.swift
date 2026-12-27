import Foundation
import SayItCore
import SayItProtocol

struct PendingSpeechJob: Sendable {
    let submission: SpeechSubmission
    var cleanedText: CleanedText?
}
