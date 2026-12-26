import AppKit
import SwiftUI

/// The animation runs entirely on the compositor. No display link feeds the chat layout.
struct ActivityIndicator: NSViewRepresentable {
    enum Style { case typing, running }
    let style: Style
    let color: Color

    func makeNSView(context: Context) -> IndicatorView {
        IndicatorView(style: style)
    }

    func updateNSView(_ view: IndicatorView, context: Context) {
        let environment = context.environment
        view.configure(foreground: color.resolve(in: environment).cgColor,
                       scale: environment.displayScale,
                       playing: environment.scenePhase == .active && !environment.accessibilityReduceMotion)
    }

    static func dismantleNSView(_ view: IndicatorView, coordinator: ()) {
        view.stop()
    }

    final class IndicatorView: NSView {
        private let style: Style
        private let marks: [CAShapeLayer]
        private var playing = false

        init(style: Style) {
            self.style = style
            self.marks = (0..<(style == .typing ? 3 : 1)).map { _ in CAShapeLayer() }
            super.init(frame: .zero)
            wantsLayer = true
            for mark in marks {
                mark.actions = ["position": NSNull(), "bounds": NSNull(), "path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull()]
                layer?.addSublayer(mark)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(foreground: CGColor, scale: CGFloat, playing: Bool) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for mark in marks {
                mark.contentsScale = scale
                if style == .running {
                    mark.strokeColor = foreground
                    mark.lineWidth = 1.6
                    mark.fillColor = nil
                    mark.lineCap = .round
                    mark.strokeEnd = 0.34
                } else {
                    mark.fillColor = foreground
                    mark.opacity = 0.42
                }
            }
            CATransaction.commit()
            self.playing = playing
            updateMotion()
        }

        override func layout() {
            super.layout()
            for (index, mark) in marks.enumerated() {
                let size: CGFloat = style == .typing ? 7.5 : min(bounds.width, bounds.height)
                let local = CGRect(x: 0, y: 0, width: size, height: size)
                guard mark.bounds != local || mark.position != centre(index) else { continue }
                mark.bounds = local
                mark.position = centre(index)
                mark.path = CGPath(ellipseIn: local, transform: nil)
            }
        }

        private func centre(_ index: Int) -> CGPoint {
            CGPoint(x: bounds.midX + (style == .typing ? CGFloat(index - 1) * 11.5 : 0), y: bounds.midY)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateMotion()
        }

        override func viewDidHide() {
            super.viewDidHide()
            stop()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            updateMotion()
        }

        func stop() {
            for mark in marks { mark.removeAnimation(forKey: "activity") }
        }

        private func updateMotion() {
            guard playing, window != nil, !isHiddenOrHasHiddenAncestor else { stop(); return }
            let now = CACurrentMediaTime()
            for (index, mark) in marks.enumerated() where mark.animation(forKey: "activity") == nil {
                if style == .running {
                    let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                    spin.fromValue = 0
                    spin.toValue = -2 * Double.pi
                    spin.duration = 0.9
                    spin.repeatCount = .infinity
                    mark.add(spin, forKey: "activity")
                } else {
                    let wave = CAAnimationGroup()
                    let strength = (0...40).map { TypingBubble.pulse(time: Double($0) * 1.25 / 40, index: index) }
                    func frames(_ key: String, _ convert: (Double) -> Double) -> CAKeyframeAnimation {
                        let frame = CAKeyframeAnimation(keyPath: key)
                        frame.values = strength.map(convert)
                        frame.duration = 1.25
                        return frame
                    }
                    wave.animations = [
                        frames("opacity") { 0.29 + 0.35 * $0 },
                        frames("transform.translation.y") { 2.7 * $0 - 0.8 }
                    ]
                    wave.duration = 1.25
                    wave.beginTime = mark.convertTime(now, from: nil)
                    wave.repeatCount = .infinity
                    mark.add(wave, forKey: "activity")
                }
            }
        }
    }
}
