import AppKit
import SwiftUI

struct MessageTypography: Equatable {
    var points: CGFloat = 13.5
    var color: Color = .primary
}

private struct MessageTypographyKey: EnvironmentKey {
    static let defaultValue = MessageTypography()
}

extension EnvironmentValues {
    var messageTypography: MessageTypography {
        get { self[MessageTypographyKey.self] }
        set { self[MessageTypographyKey.self] = newValue }
    }
}

/// In a long SwiftUI Text, complex scripts and emoji can lose shaping even
/// though the string is intact. Keep an affected block as one selectable text
/// view, so that copying or using VoiceOver never requires joining fragments.
struct MessageGlyphs: View {
    let value: AttributedString
    private let inspect: Bool
    let stable: Bool

    private static let shapingLimit = 10_240

    init(value: AttributedString, sourceBytes: Int, stable: Bool = false) {
        self.value = value
        self.stable = stable
        // A growing tail does not change the completed paragraph.
        inspect = sourceBytes > Self.shapingLimit
    }

    @Environment(\.messageTypography) private var typography
    @Environment(\.lineSpacing) private var lineSpacing

    private static let complexCharacters: CharacterSet = {
        var set = CharacterSet.nonBaseCharacters
        set.insert(charactersIn: "\u{0590}"..."\u{109F}") // Hebrew, Arabic, Indic and Thai
        set.insert(charactersIn: "\u{1780}"..."\u{18AF}")
        set.insert(charactersIn: "\u{200C}\u{200D}") // joining controls
        set.insert(charactersIn: "\u{1F1E6}"..."\u{1F1FF}") // flag pairs
        set.insert(charactersIn: "\u{1F3FB}"..."\u{1F3FF}") // skin tones
        set.insert(charactersIn: "\u{E0020}"..."\u{E007F}")
        return set
    }()

    // The boundary is measured in UTF-16 code units, not bytes or glyphs.
    static func requiresShaping(_ source: String) -> Bool {
        source.utf8.count > shapingLimit && source.utf16.count > shapingLimit &&
            source.rangeOfCharacter(from: complexCharacters) != nil
    }

    var body: some View {
        if inspect && Self.requiresShaping(String(value.characters)) {
            LongMessageText(value: value, typography: typography, lineSpacing: lineSpacing)
        } else if stable {
            Text(value).compositingGroup()
        } else {
            Text(value)
        }
    }
}

/// A read-only text view without its own scroller. Scrolling, per-window
/// position and automatic following remain owned by the conversation.
struct LongMessageText: NSViewRepresentable {
    let value: AttributedString
    let typography: MessageTypography
    let lineSpacing: CGFloat

    final class Coordinator {
        var last: LongMessageText?
        var heights: [CGFloat: CGFloat] = [:]
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.allowsUndo = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        // The proposal can have a fractional width, while AppKit rounds the
        // frame to the backing scale. Only sizeThatFits should set the wrap
        // width. Tracking the frame too makes TextKit reflow the entire reply.
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: 240, height: CGFloat.greatestFiniteMagnitude)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        let state = context.coordinator
        if let last = state.last, last.typography == typography, last.lineSpacing == lineSpacing,
           last.value == value, view.string.utf8.elementsEqual(String(value.characters).utf8) { return }
        state.last = self
        state.heights.removeAll(keepingCapacity: true)
        let source = NSAttributedString(value)
        let display = NSMutableAttributedString(attributedString: source)
        let full = NSRange(location: 0, length: source.length)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let font = NSFont.systemFont(ofSize: typography.points)
        display.addAttributes([.font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor(typography.color)],
                              range: full)
        // The Foundation bridge retains links and intent metadata. TextKit
        // also needs concrete fonts and decoration for inline Markdown.
        // Iterate in UTF-16 directly, without translating every Markdown
        // range from the start of a large AttributedString.
        var faces: [UInt: NSFont] = [:]
        source.enumerateAttribute(.inlinePresentationIntent, in: full) { raw, range, _ in
            guard let key = (raw as? NSNumber)?.uintValue else { return }
            let intent = InlinePresentationIntent(rawValue: key)
            if faces[key] == nil {
                let weight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .bold : .regular
                var face = intent.contains(.code)
                    ? NSFont.monospacedSystemFont(ofSize: typography.points, weight: weight)
                    : NSFont.systemFont(ofSize: typography.points, weight: weight)
                if intent.contains(.emphasized) {
                    face = NSFontManager.shared.convert(face, toHaveTrait: .italicFontMask)
                }
                faces[key] = face
            }
            if let face = faces[key] { display.addAttribute(.font, value: face, range: range) }
            if intent.contains(.strikethrough) {
                display.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
        }
        view.textStorage?.setAttributedString(display)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let container = view.textContainer, let layout = view.layoutManager else { return nil }
        if container.size.width != width {
            container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        if let height = context.coordinator.heights[width] { return CGSize(width: width, height: height) }
        layout.ensureLayout(for: container)
        let height = ceil(max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY))
        if context.coordinator.heights.count >= 4 { context.coordinator.heights.removeAll(keepingCapacity: true) }
        context.coordinator.heights[width] = height
        return CGSize(width: width, height: height)
    }
}
