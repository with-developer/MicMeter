import AppIntents

/// The action MicMeter adds to the Shortcuts app, which can also run it from Spotlight, a
/// Stream Deck or a script.
struct MuteMicrophoneIntent: AppIntent {
    static let title: LocalizedStringResource = "Mute or Unmute Microphone"
    static let description = IntentDescription(
        "Mutes or unmutes the microphone chosen in MicMeter and returns whether it’s muted.")

    @Parameter(title: "Action", default: .toggle)
    var action: MuteAction

    static var parameterSummary: some ParameterSummary {
        Summary("Microphone: \(\.$action)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        // The action can be what opened the app.
        while !AppDelegate.shared.isStarted { try await Task.sleep(for: .milliseconds(50)) }
        let mute = AppDelegate.shared.mute
        let done =
            switch action {
            case .toggle: mute.toggle()
            case .mute: mute.setMuted(true)
            case .unmute: mute.setMuted(false)
            }
        guard done else { throw MuteFailed() }
        return .result(value: mute.isMuted)
    }
}

enum MuteAction: String, AppEnum {
    case toggle, mute, unmute

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Action"
    static let caseDisplayRepresentations: [MuteAction: DisplayRepresentation] = [
        .toggle: "Mute or Unmute",
        .mute: "Mute",
        .unmute: "Unmute",
    ]
}

private struct MuteFailed: Error, CustomLocalizedStringResourceConvertible {
    let localizedStringResource: LocalizedStringResource = "The microphone couldn’t be muted or unmuted."
}
