import SwiftUI
import GlassCrewCore
import AppKit

// MARK: - Official Bundled AI Brand Icon Loader

enum ModelBrand: String, Equatable {
    case gemini
    case openai
    case deepseek
    case claude
    case minimax
    case qwen
    case kimi
    case generic

    static func detect(for agent: AgentConfig?) -> ModelBrand {
        guard let agent else { return .generic }
        let combined = "\(agent.id) \(agent.handle) \(agent.name) \(agent.modelId)".lowercased()
        if combined.contains("claude") || combined.contains("anthropic") || combined.contains("opus") || combined.contains("sonnet") {
            return .claude
        }
        if combined.contains("gemini") || combined.contains("neon") || combined.contains("antigravity") || agent.driver == .agyCLI {
            return .gemini
        }
        if combined.contains("gpt") || combined.contains("codex") || combined.contains("openai") || combined.contains("o3") || combined.contains("o4") || agent.driver == .codexCLI {
            return .openai
        }
        if combined.contains("deepseek") {
            return .deepseek
        }
        if combined.contains("minimax") || combined.contains("abab") || combined.contains("m4") {
            return .minimax
        }
        if combined.contains("qwen") || combined.contains("tongyi") {
            return .qwen
        }
        if combined.contains("kimi") || combined.contains("moonshot") {
            return .kimi
        }
        return .generic
    }
}

@MainActor
private final class BrandIconCache {
    static let shared = BrandIconCache()
    private var cache: [ModelBrand: NSImage] = [:]

    func image(for brand: ModelBrand) -> NSImage? {
        guard brand != .generic else { return nil }
        if let hit = cache[brand] { return hit }

        // Load bundled official PNG from CrackCrew.app/Contents/Resources/ModelIcons/<brand>.png
        if let url = Bundle.main.url(forResource: brand.rawValue, withExtension: "png", subdirectory: "ModelIcons"),
           let img = NSImage(contentsOf: url) {
            cache[brand] = img
            return img
        }
        return nil
    }
}

// MARK: - Official Model Brand Avatar (Falls Back to Crisp Initial Letter When Unavailable)

struct ModelBrandAvatarView: View, Equatable {
    let agent: AgentConfig?
    let fallbackName: String
    var size: CGFloat = 24
    var isBusy: Bool = false

    @Environment(\.colorScheme) private var scheme

    nonisolated static func == (lhs: ModelBrandAvatarView, rhs: ModelBrandAvatarView) -> Bool {
        lhs.agent == rhs.agent
            && lhs.fallbackName == rhs.fallbackName
            && lhs.size == rhs.size
            && lhs.isBusy == rhs.isBusy
    }

    private var brand: ModelBrand {
        ModelBrand.detect(for: agent)
    }

    private var officialImage: NSImage? {
        BrandIconCache.shared.image(for: brand)
    }

    var body: some View {
        ZStack {
            if let img = officialImage {
                // Crisp pure-white circular badge so every official brand logo renders in authentic colors
                // with high legibility across both macOS Light & Dark Mode!
                Circle()
                    .fill(Color.white)
                    .frame(width: size, height: size)

                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: size * 0.68, height: size * 0.68)

                Circle()
                    .strokeBorder(
                        scheme == .dark ? Color(white: 1.0, opacity: 0.22) : Color(white: 0.0, opacity: 0.09),
                        lineWidth: 0.55
                    )
                    .frame(width: size, height: size)
            } else {
                // Clean Apple gradient + SF Rounded initial letter fallback for custom/unknown AI models
                let accent = agent?.accent.color ?? GlassTheme.appleBlue
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [accent.opacity(0.95), accent.opacity(0.70)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: size, height: size)

                Text(String((agent?.name ?? fallbackName).prefix(1)).uppercased())
                    .font(.system(size: size * 0.44, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)

                Circle()
                    .strokeBorder(Color(white: 1.0, opacity: 0.24), lineWidth: 0.5)
                    .frame(width: size, height: size)
            }
        }
        .overlay(
            Circle()
                .strokeBorder(isBusy ? GlassTheme.appleBlue.opacity(0.90) : Color.clear, lineWidth: 1.2)
        )
    }
}
