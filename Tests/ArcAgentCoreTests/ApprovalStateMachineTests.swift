import Foundation
import Testing
@testable import ArcAgentCore

/// Records the approval requests a presenter was asked to answer, and what it
/// answered. The presenter seam is `@Sendable`, so the tally lives on an actor.
private actor ApprovalPresenterSpy {
    private(set) var commands: [String] = []
    private let decision: ApprovalDecision

    init(_ decision: ApprovalDecision) { self.decision = decision }

    var count: Int { commands.count }

    func handle(_ request: ApprovalRequest) -> ApprovalDecision {
        commands.append(request.command)
        return decision
    }
}

/// Counts classifier calls, so "smart mode consults the classifier only for
/// flagged commands" is a measurement, not a reading of the code.
private actor ClassifierSpy {
    private(set) var commands: [String] = []
    private let verdict: DangerLevel?

    init(_ verdict: DangerLevel?) { self.verdict = verdict }

    var count: Int { commands.count }

    func classify(_ command: String) -> DangerLevel? {
        commands.append(command)
        return verdict
    }
}

extension ArcCoreTestRoot {
    /// §2.5 — the ratified approval state machine.
    ///
    /// `requestApproval`'s precedence is, in order: hardline denial;
    /// the persisted allowlist; the session pre-approval ("Allow session");
    /// the cron policy; then the mode. `.smart` never calls a presenter:
    /// unflagged commands are approved, flagged ones are arbitrated by the
    /// `approval` classifier, and a suspicious-or-worse verdict — or no
    /// verdict at all — fails closed with a surfaced diagnostic.
    @Suite("Approval state machine", .serialized)
    struct ApprovalStateMachineTests {

        /// Regex-flagged at the soft layer (recursive delete) but not hardline.
        private let flagged = "rm -rf /tmp/arc-slice-build"
        /// Regex-clean: no layer flags it.
        private let clean = "ls -la /tmp"

        // MARK: - 2. Session pre-approval (F14c)

        @Test("session pre-approval resolves a dangerous request to approved, without a presenter")
        func sessionPreApprovalSkipsThePresenter() async {
            let manager = ApprovalManager(mode: .manual)
            await manager.preApproveSession("chat-1")
            let spy = ApprovalPresenterSpy(.approve)
            await manager.setPresenter { await spy.handle($0) }

            let result = await manager.requestApproval(
                command: flagged, description: "Run it", sessionKey: "chat-1")
            #expect(result == .approved, "a pre-approved session must not prompt (F14c)")
            #expect(await spy.count == 0, "the presenter was consulted in a pre-approved session")
        }

        @Test("session pre-approval does not leak into another session")
        func sessionPreApprovalIsScoped() async {
            let manager = ApprovalManager(mode: .manual)
            await manager.preApproveSession("chat-1")
            let spy = ApprovalPresenterSpy(.deny)
            await manager.setPresenter { await spy.handle($0) }

            let other = await manager.requestApproval(
                command: flagged, description: "Run it", sessionKey: "chat-2")
            #expect(other == .denied, "chat-2 had no pre-approval, so the presenter decides")
            #expect(await spy.count == 1)
        }

        @Test("the presenter's Allow session covers later requests in that session")
        func allowSessionDecisionSuppressesLaterRequests() async {
            let manager = ApprovalManager(mode: .manual)
            let first = ApprovalPresenterSpy(.allowSession)
            await manager.setPresenter { await first.handle($0) }
            let firstResult = await manager.requestApproval(
                command: flagged, description: "Run it", sessionKey: "chat-1")
            #expect(firstResult == .approved)

            // A later, different dangerous command in the same session resolves
            // without reaching the presenter (F14b's decision must be yielded,
            // not collapsed to a Bool).
            let later = await manager.requestApproval(
                command: "sudo chown 777 /tmp/arc-slice", description: "Run it", sessionKey: "chat-1")
            #expect(later == .approved)
            #expect(await first.count == 1, "the second request must not re-prompt")
        }

        // MARK: - 1. Hardline, above every bypass

        @Test("hardline denies above the allowlist, session pre-approval, YOLO and a presenter")
        func hardlineIsUnconditional() async {
            let command = "rm -rf /"
            let manager = ApprovalManager(mode: .off, alwaysAllowedCommands: [command])
            await manager.preApproveSession("chat-1")
            let spy = ApprovalPresenterSpy(.approve)
            await manager.setPresenter { await spy.handle($0) }

            let result = await manager.requestApproval(
                command: command, description: "Run it", sessionKey: "chat-1")
            #expect(result == .denied, "hardline must deny in every mode and past every bypass")
            #expect(await spy.count == 0, "hardline must never reach a presenter")
            #expect(await manager.hardlineDenial(command: command) != nil)
        }

        // MARK: - 5. Smart mode never prompts (F15)

        @Test("smart mode approves a flagged command on a safe verdict, with zero prompts")
        func smartSafeApprovesWithoutAPrompt() async {
            let classifier = ClassifierSpy(.safe)
            let manager = ApprovalManager(mode: .smart)
            await manager.setClassifier { await classifier.classify($0) }
            let spy = ApprovalPresenterSpy(.approve)
            await manager.setPresenter { await spy.handle($0) }

            let result = await manager.requestApproval(
                command: flagged, description: "Run it", sessionKey: "chat-1")
            #expect(result == .approved)
            #expect(await spy.count == 0, "smart mode must never post a card (F15a)")
            #expect(await classifier.count == 1, "the classifier is the arbiter for a flagged command")
        }

        @Test("smart mode denies suspicious, dangerous and critical verdicts, with zero prompts")
        func smartRiskyVerdictsFailClosed() async {
            for verdict in [DangerLevel.suspicious, .dangerous, .critical] {
                let manager = ApprovalManager(mode: .smart)
                await manager.setClassifier { _ in verdict }
                let spy = ApprovalPresenterSpy(.approve)
                await manager.setPresenter { await spy.handle($0) }

                let result = await manager.requestApproval(
                    command: flagged, description: "Run it", sessionKey: "chat-1")
                #expect(result == .denied, "\(verdict) must deny in smart mode")
                #expect(await spy.count == 0, "\(verdict) must not post a card")
                #expect(await manager.denialReason(sessionKey: "chat-1")?.isEmpty == false,
                        "the fail-closed denial must carry a surfaced reason for \(verdict)")
            }
        }

        @Test("smart mode fails closed when the classifier is absent (offline aux)")
        func smartWithoutClassifierDenies() async {
            let manager = ApprovalManager(mode: .smart)
            let spy = ApprovalPresenterSpy(.approve)
            await manager.setPresenter { await spy.handle($0) }

            let result = await manager.requestApproval(
                command: flagged, description: "Run it", sessionKey: "chat-1")
            #expect(result == .denied, "no classifier means no verdict: fail closed (F15c)")
            #expect(await spy.count == 0)
            let reason = await manager.denialReason(sessionKey: "chat-1") ?? ""
            #expect(reason.lowercased().contains("classifier"), "diagnostic must name the classifier: \(reason)")
        }

        @Test("smart mode fails closed when the classifier call returns nil")
        func smartWithFailedClassifierDenies() async {
            let classifier = ClassifierSpy(nil)
            let manager = ApprovalManager(mode: .smart)
            await manager.setClassifier { await classifier.classify($0) }
            let spy = ApprovalPresenterSpy(.approve)
            await manager.setPresenter { await spy.handle($0) }

            let result = await manager.requestApproval(
                command: flagged, description: "Run it", sessionKey: "chat-1")
            #expect(result == .denied, "an unreachable classifier fails closed (F15c)")
            #expect(await spy.count == 0)
            #expect(await manager.denialReason(sessionKey: "chat-1") != nil)
        }

        @Test("smart mode approves an unflagged command without consulting the classifier")
        func smartCleanCommandSkipsTheClassifier() async {
            let classifier = ClassifierSpy(.dangerous)
            let manager = ApprovalManager(mode: .smart)
            await manager.setClassifier { await classifier.classify($0) }
            let spy = ApprovalPresenterSpy(.deny)
            await manager.setPresenter { await spy.handle($0) }

            let result = await manager.requestApproval(
                command: clean, description: "List", sessionKey: "chat-1")
            #expect(result == .approved, "an unflagged command is never promptable nor denied")
            #expect(await classifier.count == 0, "the ratified machine consults the classifier only when flagged")
            #expect(await spy.count == 0)
            #expect(await manager.denialReason(sessionKey: "chat-1") == nil,
                    "an approval must clear a previous diagnostic")
        }

        @Test("a smart denial's diagnostic does not survive the next approval")
        func smartDenialDiagnosticClears() async {
            let manager = ApprovalManager(mode: .smart)
            await manager.setClassifier { _ in .dangerous }
            _ = await manager.requestApproval(command: flagged, description: "", sessionKey: "chat-1")
            #expect(await manager.denialReason(sessionKey: "chat-1") != nil)

            await manager.setClassifier { _ in .safe }
            let approved = await manager.requestApproval(
                command: flagged, description: "", sessionKey: "chat-1")
            #expect(approved == .approved)
            #expect(await manager.denialReason(sessionKey: "chat-1") == nil)
        }

        // MARK: - The modes that must not change

        @Test("manual mode prompts only for flagged commands")
        func manualPromptsOnlyWhenFlagged() async {
            let manager = ApprovalManager(mode: .manual)
            let spy = ApprovalPresenterSpy(.approve)
            await manager.setPresenter { await spy.handle($0) }
            #expect(await manager.requestApproval(
                command: clean, description: "", sessionKey: "chat-1") == .approved)
            #expect(await spy.count == 0)
            #expect(await manager.requestApproval(
                command: flagged, description: "", sessionKey: "chat-1") == .approved)
            #expect(await spy.count == 1)
        }

        @Test("off mode approves a flagged command and still denies hardline")
        func offModeStaysYolo() async {
            let manager = ApprovalManager(mode: .off)
            #expect(await manager.requestApproval(
                command: flagged, description: "", sessionKey: "chat-1") == .approved)
            #expect(await manager.requestApproval(
                command: "rm -rf /", description: "", sessionKey: "chat-1") == .denied)
        }

        @Test("cron policy is unchanged: deny refuses, smart arbitrates, hardline denies")
        func cronPolicyIsUnchanged() async {
            let deny = ApprovalManager(mode: .smart, cronMode: .deny)
            await deny.setClassifier { _ in .safe }
            #expect(await deny.requestApproval(
                command: flagged, description: "", sessionKey: "cron", isCronSession: true) == .denied)

            let smart = ApprovalManager(mode: .manual, cronMode: .smart)
            await smart.setClassifier { _ in .safe }
            #expect(await smart.requestApproval(
                command: flagged, description: "", sessionKey: "cron", isCronSession: true) == .approved)
            #expect(await smart.requestApproval(
                command: "rm -rf /", description: "", sessionKey: "cron", isCronSession: true) == .denied)
        }
    }
}
