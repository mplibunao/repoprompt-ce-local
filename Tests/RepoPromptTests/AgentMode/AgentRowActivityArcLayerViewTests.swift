import AppKit
@testable import RepoPromptApp
import XCTest

@MainActor
final class AgentRowActivityArcLayerViewTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
    }

    func testWheelTurnsOnlyWhileItCanBeSeenAndMotionIsAllowed() throws {
        let window = makeWindow()
        defer { window.close() }
        let pane = NSView()
        window.contentView?.addSubview(pane)
        let wheel = AgentRowActivityArcLayerView()

        let steps: [(name: String, turns: Bool, change: () -> Void)] = [
            ("no window", false, {}),
            ("attached", true, { pane.addSubview(wheel) }),
            ("not presented", false, { wheel.windowIsPresentationVisible = false }),
            ("presented again", true, { wheel.windowIsPresentationVisible = true }),
            ("Reduce Motion on", false, { wheel.reducesMotion = true }),
            ("not presented with Reduce Motion on", false, { wheel.windowIsPresentationVisible = false }),
            ("presented again with Reduce Motion on", false, { wheel.windowIsPresentationVisible = true }),
            ("Reduce Motion off", true, { wheel.reducesMotion = false }),
            ("parent hidden", false, { pane.isHidden = true }),
            ("parent shown", true, { pane.isHidden = false }),
            ("detached", false, { wheel.removeFromSuperview() }),
            ("attached again", true, { pane.addSubview(wheel) }),
            ("detached again", false, { wheel.removeFromSuperview() }),
            ("parent hidden while detached", false, { pane.isHidden = true }),
            ("attached to a hidden parent", false, { pane.addSubview(wheel) }),
            ("parent shown with the wheel in it", true, { pane.isHidden = false }),
            ("detached from the shown parent", false, { wheel.removeFromSuperview() }),
            ("not presented while detached", false, { wheel.windowIsPresentationVisible = false }),
            ("attached while not presented", false, { pane.addSubview(wheel) }),
            ("detached while not presented", false, { wheel.removeFromSuperview() }),
            ("presented with Reduce Motion on while detached", false, {
                wheel.windowIsPresentationVisible = true
                wheel.reducesMotion = true
            }),
            ("attached with Reduce Motion on", false, { pane.addSubview(wheel) })
        ]
        for step in steps {
            step.change()
            XCTAssertEqual(rotation(of: wheel) != nil, step.turns, step.name)
            XCTAssertEqual(wheel.arcLayer.strokeEnd == 1, wheel.reducesMotion, "closed ring: \(step.name)")
            let backingLayer = try XCTUnwrap(wheel.layer)
            XCTAssertTrue(wheel.arcLayer.superlayer === backingLayer, "drawn by the view: \(step.name)")
        }
    }

    func testSameInputKeepsTheRunningTurn() throws {
        let window = makeWindow()
        defer { window.close() }
        let wheel = AgentRowActivityArcLayerView()
        window.contentView?.addSubview(wheel)
        let running = try XCTUnwrap(rotation(of: wheel))

        wheel.tint = .controlAccentColor
        wheel.reducesMotion = false
        wheel.windowIsPresentationVisible = true

        XCTAssertTrue(rotation(of: wheel) === running, "the turn was restarted")
        XCTAssertEqual(wheel.arcLayer.animationKeys()?.count, 1)
    }

    private func rotation(of wheel: AgentRowActivityArcLayerView) -> CAAnimation? {
        wheel.arcLayer.animation(forKey: AgentRowActivityArcLayerView.rotationKey)
    }

    /// The window is never ordered in, so it stays off the screen and can't take the focus.
    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        return window
    }
}
