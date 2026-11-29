import Foundation
import Testing
import WebUICore
@testable import ArcWebUI

// ===========================================================================
// MARK: - every interactive control must reach its handler
//
// The engine resolves a click in two steps (webui-engine.js:499-539):
//
//   1. walk up from the event target to the first element carrying
//      `data-component-id`; if none, warn "click on unwired control" and send
//      NOTHING;
//   2. send `{component: <that id>, data: {targetId: <nearest ancestor id>}}`.
//
// The config-share "Done" button failed BOTH ways in sequence, which is why this
// suite checks the whole path and not just the markup:
//
//   * it first shipped with `id:` and no `component:`. `ArcButton` emits
//     `data-component-id` only from `component:`/`routing:`
//     (ArcButton.swift:53), so nothing resolved and no frame was ever sent.
//   * it was then given `component: "mc-share-done"`, which resolves — but the
//     handler is registered under `modelcfg-list`, so the router dropped the
//     frame and the panel still did not dismiss.
//
// A golden render cannot see either failure: the bytes are well formed both
// times. So each test below drives the control the way the engine would and
// asserts the *consequence* the button promises.
// ===========================================================================

extension ArcWebUITestRoot {

    @Suite("control dispatchability", .serialized)
    struct ControlDispatchabilityTests {

        // MARK: the frame the engine would send

        /// Resolve the component id the engine would send for a click on `id`,
        /// by walking the rendered markup the way `resolveClickTarget` does:
        /// the control's own tag first, then the innermost enclosing element that
        /// both opens before it and closes after it.
        static func resolvedComponent(for id: String, in html: String) -> String? {
            guard let idRange = html.range(of: "id=\"\(id)\"") else { return nil }

            // the control's own tag
            let before = html[html.startIndex..<idRange.lowerBound]
            guard let tagStart = before.range(of: "<", options: .backwards)?.lowerBound,
                  let tagEnd = html.range(of: ">", range: idRange.lowerBound..<html.endIndex)?.lowerBound
            else { return nil }
            let ownTag = html[tagStart...tagEnd]
            if let v = Self.attribute("data-component-id", in: ownTag) { return v }

            // enclosing elements, innermost first
            var searchEnd = tagStart
            while let attr = html.range(of: "data-component-id",
                                        options: .backwards,
                                        range: html.startIndex..<searchEnd) {
                searchEnd = attr.lowerBound
                guard let open = html.range(of: "<", options: .backwards,
                                            range: html.startIndex..<attr.lowerBound)?.lowerBound,
                      let close = html.range(of: ">", range: attr.lowerBound..<html.endIndex)?.lowerBound,
                      close < tagStart,
                      let value = Self.attribute("data-component-id", in: html[attr.lowerBound...close])
                else { continue }

                let tag = html[open...close]
                guard let nameMatch = tag.range(of: #"<([a-zA-Z][a-zA-Z0-9]*)"#,
                                                options: .regularExpression) else { continue }
                let name = tag[nameMatch].dropFirst().lowercased()
                if ["input", "img", "br", "hr", "meta", "link", "source"].contains(name) { continue }
                if tag.dropLast().hasSuffix("/") { continue }

                // does this element's close tag land after the control?
                if Self.encloses(controlAt: idRange.lowerBound, elementNamed: name,
                                 openedAt: open, in: html) {
                    return value
                }
            }
            return nil
        }

        private static func attribute(_ name: String, in tag: Substring) -> String? {
            guard let r = tag.range(of: "\(name)=\"") else { return nil }
            let rest = tag[r.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            return String(rest[rest.startIndex..<end])
        }

        /// True when the element named `name` that opens at `openedAt` closes
        /// after `controlAt` — i.e. the control sits inside it.
        private static func encloses(controlAt: String.Index,
                                     elementNamed name: String,
                                     openedAt: String.Index,
                                     in html: String) -> Bool {
            var depth = 0
            var cursor = openedAt
            while let lt = html.range(of: "<", range: cursor..<html.endIndex) {
                let rest = html[lt.lowerBound...]
                if rest.hasPrefix("</" + name) {
                    depth -= 1
                    if depth == 0 { return lt.lowerBound > controlAt }
                    cursor = html.index(after: lt.lowerBound)
                } else if rest.hasPrefix("<" + name) {
                    depth += 1
                    cursor = html.index(after: lt.lowerBound)
                } else {
                    cursor = html.index(after: lt.lowerBound)
                }
            }
            return false
        }

        // MARK: the behavioural question

        /// A router with the real handlers, and the app they act on.
        private static func wired() async -> (EventRouter, AppState) {
            var f = AppState.RenderFixture()
            f.settings.modelConfigs = [
                ModelConfigPreset(name: "probe", model: "m", provider: "custom",
                                  baseURL: "https://api.example.com/v1",
                                  apiKey: "sk-test", source: "ui"),
            ]
            let app = AppState(renderFixture: f)
            let router = EventRouter()
            let controller = Controller(app: app, push: { _ in })
            await controller.wireAll(router)
            return (router, app)
        }

        /// Dispatch exactly the frame the engine would send for a click on a
        /// control inside the model-configurations card.
        private static func click(_ targetId: String, on router: EventRouter) async {
            await router.dispatch(EventData(
                component: ComponentID("modelcfg-list"),
                event: HTMLEvent(rawValue: "click"),
                data: ["targetId": .string(targetId)]
            ))
        }

        // MARK: tests

        /// The reveal panel's Done is the control that shipped inert.
        @Test("clicking Done clears the share — the panel actually dismisses")
        func doneDismisses() async {
            let (router, app) = await Self.wired()
            #expect(await app.shareModelConfig("probe") != nil)
            #expect(await app.configShare != nil)

            // resolve from the real render, then click what the engine would.
            let html = await app.settingsMain().markup.html
            #expect(html.contains("mc-share-done"), "the reveal panel must render")
            let component = Self.resolvedComponent(for: "mc-share-done", in: html)
            #expect(component == "modelcfg-list", """
                Done must resolve to the modelcfg-list wire (the registered handler); \
                got \(component ?? "no component — the engine would send nothing")
                """)

            await Self.click("mc-share-done", on: router)
            #expect(await app.configShare == nil, "Done must clear the share")
            let after = await app.settingsMain().markup.html
            #expect(!after.contains("mc-share-done"), "the panel must be gone from the render")
        }

        @Test("clicking Import encoded opens the import panel")
        func importOpens() async {
            let (router, app) = await Self.wired()
            let html = await app.settingsMain().markup.html
            #expect(Self.resolvedComponent(for: "mc-share-import", in: html) == "modelcfg-list")
            #expect(await app.pendingConfigShare == nil)

            await Self.click("mc-share-import", on: router)
            #expect(await app.pendingConfigShare != nil, "Import encoded must open the panel")
        }

        @Test("clicking Cancel closes the import panel")
        func cancelCloses() async {
            let (router, app) = await Self.wired()
            await app.beginConfigShareImport()
            let html = await app.settingsMain().markup.html
            #expect(html.contains("mci-cancel"), "the import panel must render")
            #expect(Self.resolvedComponent(for: "mci-cancel", in: html) == "modelcfg-list")

            await Self.click("mci-cancel", on: router)
            #expect(await app.pendingConfigShare == nil, "Cancel must close the panel")
        }

        /// A full round trip through the *dispatched* path: share, unlock, then
        /// commit by clicking the button the preview renders.
        @Test("clicking Add configuration commits the unlocked share")
        func commitAdds() async {
            let (router, app) = await Self.wired()
            guard let share = await app.shareModelConfig("probe") else {
                Issue.record("share failed"); return
            }

            await app.beginConfigShareImport()
            await app.updatePendingConfigShare(blob: share.blob, passphrase: share.passphrase)
            await app.unlockConfigShare()
            #expect(await app.pendingConfigShare?.opened != nil, "the blob must unlock")

            let html = await app.settingsMain().markup.html
            #expect(html.contains("mci-commit"), "the preview must render")
            #expect(Self.resolvedComponent(for: "mci-commit", in: html) == "modelcfg-list")

            let before = await app.settings.modelConfigs.count
            await Self.click("mci-commit", on: router)
            let after = await app.settings.modelConfigs.count
            #expect(after == before + 1, "commit must add the imported configuration")
            #expect(await app.pendingConfigShare == nil, "the panel closes after commit")
        }

        /// Row controls inherit the `modelcfg-list` wire through their ancestor,
        /// so they were never broken — this pins that path.
        @Test("row controls still resolve through the list wire")
        func rowControlsResolve() async {
            let (_, app) = await Self.wired()
            let html = await app.settingsMain().markup.html
            let encoded = Data("probe".utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            for id in ["mc-edit-\(encoded)", "mc-share-\(encoded)", "mc-del-\(encoded)"] {
                #expect(Self.resolvedComponent(for: id, in: html) == "modelcfg-list",
                        "#\(id) must resolve to the list wire")
            }
        }
    }
}
