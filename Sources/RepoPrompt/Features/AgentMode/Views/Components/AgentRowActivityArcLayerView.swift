import AppKit
import SwiftUI

/// The turning ring that marks a running agent in the sidebar rows and in the navigation switcher.
///
/// Design goals:
/// - Fit the status slot, so titles stay aligned whether the row shows the wheel, a waiting dot, a
///   failed dot, or nothing at all.
/// - Share the circle shape of the waiting and failed dots.
/// - Stay calmer than the green waiting dot, because running is informational and waiting asks the
///   user to act.
struct AgentActivityWheel: View {
    var tint: Color

    var body: some View {
        AgentRowActivityArcRepresentable(tint: tint)
            .frame(width: AgentRowActivityArcLayerView.diameter, height: AgentRowActivityArcLayerView.diameter)
            // The wheel lies over the row's controls, which have to receive the click.
            .allowsHitTesting(false)
            // The AppKit view has no accessibility element of its own to carry the label.
            .accessibilityElement()
            .accessibilityLabel("Running")
    }
}

private struct AgentRowActivityArcRepresentable: NSViewRepresentable {
    var tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.windowIsPresentationVisible) private var windowIsPresentationVisible

    func makeNSView(context _: Context) -> AgentRowActivityArcLayerView {
        AgentRowActivityArcLayerView()
    }

    func updateNSView(_ nsView: AgentRowActivityArcLayerView, context _: Context) {
        // `NSColor(Color.accentColor)` is blue when the Mac's accent colour is graphite, which SwiftUI
        // draws grey. `controlAccentColor` is right for every accent colour.
        nsView.tint = tint == .accentColor ? .controlAccentColor : NSColor(tint)
        nsView.reducesMotion = reduceMotion
        nsView.windowIsPresentationVisible = windowIsPresentationVisible
    }
}

/// Draws the wheel and lets Core Animation turn it.
///
/// A repeating SwiftUI rotation renders the hosting window again on the main thread for every frame.
/// The render server turns a `CABasicAnimation` without that work, and the animation is removed while
/// the wheel is hidden or its window can't be seen.
final class AgentRowActivityArcLayerView: NSView {
    static let diameter: CGFloat = 15
    static let rotationKey = "agentActivityWheel.rotation"

    let arcLayer = CAShapeLayer()

    var tint: NSColor = .controlAccentColor {
        didSet {
            guard tint != oldValue else { return }
            updateStrokeColor()
        }
    }

    var reducesMotion = false {
        didSet {
            guard reducesMotion != oldValue else { return }
            updateArcLength()
            updateRotation()
        }
    }

    var windowIsPresentationVisible = true {
        didSet {
            guard windowIsPresentationVisible != oldValue else { return }
            updateRotation()
        }
    }

    init() {
        let bounds = NSRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter)
        super.init(frame: bounds)
        wantsLayer = true
        arcLayer.frame = bounds
        arcLayer.path = CGPath(ellipseIn: bounds, transform: nil)
        arcLayer.fillColor = nil
        arcLayer.lineWidth = 1.5
        arcLayer.lineCap = .round
        layer?.addSublayer(arcLayer)
        updateArcLength()
        updateStrokeColor()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(systemColorsDidChange),
            name: NSColor.systemColorsDidChangeNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Matches SwiftUI's downward y-axis, in which the path and a positive rotation run clockwise.
    override var isFlipped: Bool {
        true
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateContentsScale()
        updateRotation()
    }

    /// AppKit also calls this when a view above this one is hidden, such as the pane that holds the row.
    override func viewDidHide() {
        super.viewDidHide()
        updateRotation()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateRotation()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStrokeColor()
    }

    @objc private func systemColorsDidChange(_: Notification) {
        updateStrokeColor()
    }

    private func updateRotation() {
        guard window != nil, !isHiddenOrHasHiddenAncestor, windowIsPresentationVisible, !reducesMotion else {
            arcLayer.removeAnimation(forKey: Self.rotationKey)
            return
        }
        // Adding the animation again would restart the turn from its first angle.
        guard arcLayer.animation(forKey: Self.rotationKey) == nil else { return }
        let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
        rotation.fromValue = 0
        rotation.toValue = 2 * CGFloat.pi
        rotation.duration = 1
        rotation.repeatCount = .infinity
        rotation.isRemovedOnCompletion = false
        arcLayer.add(rotation, forKey: Self.rotationKey)
    }

    /// With Reduce Motion the ring is closed, because a still gap looks like a wheel that got stuck.
    private func updateArcLength() {
        withoutImplicitAnimation {
            arcLayer.strokeEnd = reducesMotion ? 1 : 0.7
        }
    }

    /// A `CGColor` is fixed, so the dynamic tint is resolved again whenever the appearance or the
    /// accent colour changes.
    private func updateStrokeColor() {
        withoutImplicitAnimation {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                arcLayer.strokeColor = tint.withAlphaComponent(tint.alphaComponent * 0.75).cgColor
            }
        }
    }

    private func updateContentsScale() {
        guard let window else { return }
        withoutImplicitAnimation {
            arcLayer.contentsScale = window.backingScaleFactor
        }
    }

    private func withoutImplicitAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
