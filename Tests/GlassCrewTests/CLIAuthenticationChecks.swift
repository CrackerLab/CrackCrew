import Testing
@testable import GlassCrewCore

@Test(arguments: [DriverType.agyCLI, .codexCLI, .opencodeCLI])
func nativeDriverAuthenticationHint(driver: DriverType) {
    let raw = "Please log in. The access token has expired."
    let kind = CLIRunner.classifyError(raw)
    #expect(kind == .authExpired)
    let message = CLIRunner.humanReadableError(kind: kind, raw: raw, exitCode: 1, driver: driver)
    let command: String
    switch driver {
    case .agyCLI: command = "`agy`"
    case .codexCLI: command = "`codex login`"
    case .opencodeCLI: command = "`opencode auth login`"
    default: return
    }
    #expect(message.contains(command))
    #expect(message.contains(raw))
}

@Test func unrelatedCommandFailureDoesNotSuggestSigningIn() {
    let raw = "Cannot load tests for login workflow"
    let kind = CLIRunner.classifyError(raw)
    #expect(kind == .generic)
    #expect(!CLIRunner.humanReadableError(kind: kind, raw: raw, exitCode: 1, driver: .codexCLI).contains("`codex login`"))
}
