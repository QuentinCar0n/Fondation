import Foundation
import Testing
@testable import FondationKit

/// Daemon error codes read as human titles, the cause in one line, the raw text kept for Details.
struct HumanErrorTests {
    @Test func knownCodesHaveHumanTitles() {
        #expect(HumanErrors.title(code: "thread_dir_missing") == "This chat's folder is missing")
        #expect(HumanErrors.title(code: "auth", agent: "Claude") == "Sign in to Claude")
        #expect(HumanErrors.title(code: "provider_auth", agent: "Codex") == "Sign in to Codex")
        #expect(HumanErrors.title(code: "auth") == "Sign in needed")
        #expect(HumanErrors.title(code: "rate_limit", agent: "Claude") == "Claude is rate limited")
        #expect(HumanErrors.title(code: "usage_limit", agent: "Codex") == "Codex usage limit reached")
        #expect(HumanErrors.title(code: "overloaded", agent: "Claude") == "Claude is busy")
        #expect(HumanErrors.title(code: "network", agent: "Claude") == "Claude can't reach its servers")
        #expect(HumanErrors.title(code: "model_not_found") == "Model not available")
        #expect(HumanErrors.title(code: "cli_option", agent: "Claude") == "Claude needs an update")
        #expect(HumanErrors.title(code: "provider_exited", agent: "Codex") == "Codex stopped before finishing")
        #expect(HumanErrors.title(code: RestartResume.code) == "Interrupted by restart")
        #expect(HumanErrors.title(code: "context_window_exceeded") == "This chat is too long for the model")
    }

    @Test func unknownCodesFallBackToCouldntRespond() {
        #expect(HumanErrors.title(code: "provider_error", agent: "Claude") == "Claude couldn't respond")
        #expect(HumanErrors.title(code: nil) == "The agent couldn't respond")
        #expect(HumanErrors.title(code: "AUTH", agent: "Claude") == "Sign in to Claude")
    }

    @Test func providerLabelLosesItsParenthesis() {
        #expect(HumanErrors.shortName("Replay (Deterministic)") == "Replay")
        #expect(HumanErrors.shortName("Claude Work") == "Claude Work")
        #expect(HumanErrors.shortName(nil) == "The agent")
        #expect(HumanErrors.shortName("  ") == "The agent")
    }

    /// The screenshot case: a JSON body used to lead the row.
    @Test func jsonBodyGivesItsMessageAndStaysInDetails() {
        let raw = #"{"type":"error","error":{"type":"overloaded_error","message":"The provider is overloaded. Try again in a moment.","details":{"hint":"This is the full error body"}}}"#
        let e = HumanErrors.describe(code: "replay_failure", message: raw, agent: "Replay (Deterministic)")
        #expect(e.title == "Replay couldn't respond")
        #expect(e.cause == "The provider is overloaded. Try again in a moment.")
        #expect(e.details == raw)
    }

    @Test func jsonWithoutMessageGivesTheHttpStatus() {
        #expect(HumanErrors.cause(from: #"{"status":500,"body":"x"}"#) == "The provider returned an error (500).")
        #expect(HumanErrors.cause(from: #"API Error: 502 {"type":"error"}"#) == "The provider returned an error (502).")
        #expect(HumanErrors.cause(from: #"Codex: {"foo":1}"#) == "The provider returned an error.")
        #expect(HumanErrors.cause(from: #"{"foo":1}"#) == "The provider returned an error.")
        #expect(HumanErrors.cause(from: #"{"error":"Thread not found"}"#) == "Thread not found")
    }

    @Test func plainTextKeepsItsFirstLineCut() {
        #expect(HumanErrors.cause(from: "  \nFirst line\nsecond") == "First line")
        #expect(HumanErrors.cause(from: "") == nil)
        let long = String(repeating: "a", count: 400)
        let cut = HumanErrors.cause(from: long) ?? ""
        #expect(cut.count == HumanErrors.causeMaxLength)
        #expect(cut.hasSuffix("…"))
    }

    @Test func daemonMessageIsTheCauseAndDetailStaysForDetails() {
        let e = HumanErrors.describe(code: "thread_dir_missing",
                                     message: "The thread's folder /tmp/x no longer exists. Restore it or move the thread to another project, then send the message again.",
                                     detail: nil)
        #expect(e.title == "This chat's folder is missing")
        #expect(e.cause.hasPrefix("The thread's folder /tmp/x no longer exists."))
        #expect(e.details == nil)
        #expect(!e.retryable)

        let auth = HumanErrors.describe(code: "auth", message: "Not signed in.", detail: "Exit code: 1", agent: "Claude")
        #expect(auth.cause == "Not signed in.")
        #expect(auth.details == "Exit code: 1")
    }

    @Test func emptyMessageUsesTheCodesOwnCause() {
        #expect(HumanErrors.describe(code: "network", message: "", agent: "Claude").cause == "Check the Mac's network connection.")
        #expect(HumanErrors.describe(code: "rate_limit", message: nil).cause == "Too many requests. Try again in a minute.")
        #expect(HumanErrors.describe(code: "auth", message: nil, agent: "Codex").cause == "Codex isn't signed in on this Mac.")
        #expect(HumanErrors.describe(code: nil, message: nil).cause == "It stopped without giving a reason.")
        #expect(HumanErrors.describe(code: "network", message: nil).retryable)
    }
}
