import Foundation
import Testing
@testable import ArcAgentCore

extension ArcCoreTestRoot {
    /// Smart-gate settings (arc parity): the approval mode is policy
    /// (`security.approvalMode`), and the "smart pick-a-path" toggle drives
    /// the timeout resolution of clarify requests.
    @Suite("Smart gate settings", .serialized)
    struct SmartGateTests {

        // MARK: Clarify choice matching

        @Test("verbatim response returns the exact choice")
        func verbatimMatch() {
            let choices = ["Continue", "Pause and ask me", "Stop"]
            #expect(SmartGate.matchClarifyChoice("Continue", choices: choices) == "Continue")
        }

        @Test("case-insensitive and whitespace variants match")
        func caseAndWhitespaceMatch() {
            let choices = ["continue anyway", "STOP"]
            #expect(SmartGate.matchClarifyChoice("CONTINUE ANYWAY", choices: choices) == "continue anyway")
            #expect(SmartGate.matchClarifyChoice(" stop ", choices: choices) == "STOP")
        }

        @Test("numbered, quoted, and punctuation-padded responses match")
        func numberedAndQuotedMatch() {
            let choices = ["Continue", "Ask the user first"]
            #expect(SmartGate.matchClarifyChoice("2. Ask the user first", choices: choices) == "Ask the user first")
            #expect(SmartGate.matchClarifyChoice("\u{201C}Continue\u{201D}", choices: choices) == "Continue")
            #expect(SmartGate.matchClarifyChoice("Continue.", choices: choices) == "Continue")
        }

        @Test("ambiguous or unrelated responses do not match")
        func noMatch() {
            let choices = ["Continue", "Stop"]
            #expect(SmartGate.matchClarifyChoice("Maybe", choices: choices) == nil)
            // "Continue or stop" contains both choices -> ambiguous.
            #expect(SmartGate.matchClarifyChoice("Continue or stop", choices: choices) == nil)
            #expect(SmartGate.matchClarifyChoice("", choices: choices) == nil)
            #expect(SmartGate.matchClarifyChoice("Continue", choices: []) == nil)
        }

        @Test("open-ended response passes through as free-form (no choices)")
        func openEnded() {
            // No choices at all: nothing to match, matcher declines.
            #expect(SmartGate.matchClarifyChoice("Use the green theme", choices: []) == nil)
        }

        // MARK: Smart approval gate with the classifier seam

        @Test("smart mode auto-approves when the classifier says safe")
        func smartClassifierApproves() async {
            let mgr = ApprovalManager(mode: .smart)
            await mgr.setClassifier { _ in .safe }
            #expect(await mgr.needsApproval(command: "rm -rf /tmp/x", sessionKey: "sg1") == false)
            #expect(await mgr.requestApproval(command: "rm -rf /tmp/x", description: "rm", sessionKey: "sg1") == .approved)
        }

        // D2 (§2.5): smart mode never prompts. A dangerous or suspicious
        // verdict, like a critical one, DENIES — there is nobody to ask.
        @Test("smart mode denies dangerous and critical verdicts without prompting")
        func smartClassifierEscalates() async {
            let mgr = ApprovalManager(mode: .smart)
            await mgr.setClassifier { _ in .dangerous }
            #expect(await mgr.needsApproval(command: "sudo rm -rf /tmp/x", sessionKey: "sg2") == true)
            #expect(await mgr.requestApproval(command: "sudo rm -rf /tmp/x", description: "rm", sessionKey: "sg2") == .denied)
            #expect(await mgr.denialReason(sessionKey: "sg2") != nil)

            await mgr.setClassifier { _ in .critical }
            #expect(await mgr.requestApproval(command: "rm -rf /", description: "rm -rf /", sessionKey: "sg2") == .denied)
        }

        @Test("smart mode denies an uncertain (suspicious) verdict instead of prompting")
        func smartClassifierSuspiciousEscalates() async {
            let mgr = ApprovalManager(mode: .smart)
            await mgr.setClassifier { _ in .suspicious }
            #expect(await mgr.needsApproval(command: "sudo rm -rf /tmp/x", sessionKey: "sg4") == true)
            #expect(await mgr.requestApproval(command: "sudo rm -rf /tmp/x", description: "rm", sessionKey: "sg4") == .denied)
            #expect(await mgr.denialReason(sessionKey: "sg4")?.contains("suspicious") == true)
        }

        @Test("critical regex overrides a permissive classifier (reference hardline parity)")
        func smartHardlineOverrides() async {
            let mgr = ApprovalManager(mode: .smart)
            await mgr.setClassifier { _ in .safe }
            let bomb = "echo ':(){ :|:& };:'"
            #expect(await mgr.needsApproval(command: bomb, sessionKey: "sg3") == true)
            #expect(await mgr.requestApproval(command: bomb, description: "fork bomb", sessionKey: "sg3") == .denied)
        }
    }
}
