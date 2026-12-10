import SwiftUI
import GlassCrewCore

struct IMessageCutoutAvatarStack: View {
    let members: [AgentConfig]
    let busyIds: Set<String>

    private let avatarSize: CGFloat = 22
    private let step: CGFloat = 15.5
    private let cutoutGap: CGFloat = 3.2

    var body: some View {
        let shown = Array(members.prefix(4))
        let overflow = max(0, members.count - 4)
        let totalSlots = shown.count + (overflow > 0 ? 1 : 0)
        let totalWidth = totalSlots > 0 ? avatarSize + CGFloat(totalSlots - 1) * step : avatarSize

        ZStack(alignment: .leading) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { idx, member in
                let xOff = CGFloat(idx) * step
                // True destinationOut crescent cutout: cleanly slices previous avatar so Liquid Glass shines through!
                if idx > 0 {
                    Circle()
                        .fill(Color.black)
                        .frame(width: avatarSize + cutoutGap, height: avatarSize + cutoutGap)
                        .offset(x: xOff - cutoutGap * 0.5)
                        .blendMode(.destinationOut)
                }

                IMessageAvatarCircle(
                    agent: member,
                    isBusy: busyIds.contains(member.id),
                    isOrchestrator: false,
                    ringColor: .clear,
                    size: avatarSize
                )
                .offset(x: xOff)
            }

            if overflow > 0 {
                let xOff = CGFloat(shown.count) * step
                Circle()
                    .fill(Color.black)
                    .frame(width: avatarSize + cutoutGap, height: avatarSize + cutoutGap)
                    .offset(x: xOff - cutoutGap * 0.5)
                    .blendMode(.destinationOut)

                ZStack {
                    Circle()
                        .fill(Color.gray.opacity(0.42))
                        .frame(width: avatarSize, height: avatarSize)
                    Text("+\(overflow)")
                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        .foregroundColor(.white)
                }
                .offset(x: xOff)
            }
        }
        .frame(width: totalWidth, height: avatarSize, alignment: .leading)
        .compositingGroup()
    }
}

// MARK: - Authentic macOS iMessage Style Avatar Circle

struct IMessageAvatarCircle: View {
    let agent: AgentConfig
    let isBusy: Bool
    let isOrchestrator: Bool
    let ringColor: Color
    var size: CGFloat = 24

    var body: some View {
        ModelBrandAvatarView(
            agent: agent,
            fallbackName: agent.name,
            size: size,
            isBusy: isBusy
        )
    }
}

struct IMessageGroupHeaderCluster: View {
    let orchestrator: AgentConfig?
    let orchestratorName: String
    let orchestratorBusy: Bool
    let satellites: [AgentConfig]
    let busyIds: Set<String>
    let onTapOrchestrator: () -> Void
    let onTapMembers: () -> Void

    @Environment(\.colorScheme) private var scheme

    private let mainSize: CGFloat = 38

    var body: some View {
        let haloColor = GlassTheme.detailCanvasBackground(scheme)
        let satCount = satellites.count

        if satCount <= 2 {
            // <= 3 total members: Classic symmetrical layout with big orchestrator bubble ON TOP
            let satSize: CGFloat = 18
            let mainYOffset: CGFloat = satCount > 0 ? -2 : 0
            ZStack {
                if satCount == 1 {
                    satelliteAvatarButton(satellites[0], size: satSize, haloColor: haloColor)
                        .offset(x: 22, y: 9)
                } else if satCount == 2 {
                    satelliteAvatarButton(satellites[0], size: satSize, haloColor: haloColor)
                        .offset(x: -22, y: 9)
                    satelliteAvatarButton(satellites[1], size: satSize, haloColor: haloColor)
                        .offset(x: 22, y: 9)
                }

                heroOrchestratorButton(haloColor: haloColor)
                    .offset(x: 0, y: mainYOffset)
            }
            .frame(width: satCount > 0 ? 74 : 44, height: 44)
        } else {
            // >= 4 total members: 3-slot cradling arc ending at 6:30 (+5° / +55° / +105°), ALL 3 small bubbles ON TOP of big bubble
            let satSize: CGFloat = 17.5
            let orbitRadius: CGFloat = 22.5
            let angles: [Double] = [5, 55, 105]
            let maxDirect = satCount > 3 ? 2 : 3
            let visibleSats = Array(satellites.prefix(maxDirect))
            let overflowCount = max(0, satCount - maxDirect)

            let rawSatPoints: [CGPoint] = angles.map { deg in
                let rad = deg * .pi / 180.0
                return CGPoint(x: CGFloat(cos(rad)) * orbitRadius, y: CGFloat(sin(rad)) * orbitRadius)
            }
            let mainR = mainSize / 2 + 2
            let satR = satSize / 2 + 1.6
            let bounds = computeBounds(mainR: mainR, satR: satR, points: rawSatPoints)
            let shiftX = -(bounds.minX + bounds.maxX) / 2
            let shiftY = -(bounds.minY + bounds.maxY) / 2
            let frameW = max(44, ceil(bounds.maxX - bounds.minX) + 4)
            let frameH = max(44, ceil(bounds.maxY - bounds.minY) + 4)

            ZStack {
                // 1. Hero big bubble underneath
                heroOrchestratorButton(haloColor: haloColor)
                    .offset(x: shiftX, y: shiftY)

                // 2. All 3 small bubbles layered ON TOP of the big bubble
                ForEach(Array(visibleSats.enumerated()), id: \.element.id) { idx, member in
                    let pt = rawSatPoints[idx]
                    satelliteAvatarButton(member, size: satSize, haloColor: haloColor)
                        .offset(x: pt.x + shiftX, y: pt.y + shiftY)
                }

                if overflowCount > 0, let pt = rawSatPoints.last {
                    Button(action: onTapMembers) {
                        Text("+\(overflowCount)")
                            .font(.system(size: 8, weight: .bold).monospacedDigit())
                            .foregroundColor(GlassTheme.textSecondary)
                            .frame(width: satSize, height: satSize)
                            .background(Circle().fill(GlassTheme.incomingBubbleFill(scheme)))
                            .overlay {
                                Circle().strokeBorder(GlassTheme.hairline(scheme), lineWidth: 0.6)
                                    .allowsHitTesting(false)
                            }
                            .padding(1.5)
                            .background(Circle().fill(haloColor))
                            .contentShape(Circle())
                            .shadow(color: Color.black.opacity(scheme == .dark ? 0.34 : 0.12), radius: 3.5, x: 0, y: 1.5)
                    }
                    .buttonStyle(.plain)
                    .offset(x: pt.x + shiftX, y: pt.y + shiftY)
                    .help("还有 \(overflowCount) 位群成员（点击管理）")
                }
            }
            .frame(width: frameW, height: frameH)
        }
    }

    private func heroOrchestratorButton(haloColor: Color) -> some View {
        Button(action: onTapOrchestrator) {
            ModelBrandAvatarView(
                agent: orchestrator,
                fallbackName: orchestratorName,
                size: mainSize,
                isBusy: orchestratorBusy
            )
            .padding(2)
            .background(Circle().fill(haloColor))
            .overlay {
                Circle().strokeBorder(
                    orchestratorBusy ? GlassTheme.appleBlue.opacity(0.65) : GlassTheme.hairline(scheme),
                    lineWidth: orchestratorBusy ? 1.5 : 0.7
                )
                .allowsHitTesting(false)
            }
            .contentShape(Circle())
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.38 : 0.13), radius: 6, x: 0, y: 2)
        }
        .buttonStyle(.plain)
        .help("总控：\(orchestratorName)（点击切换总控）")
    }

    private func satelliteAvatarButton(_ member: AgentConfig, size: CGFloat, haloColor: Color) -> some View {
        Button(action: onTapMembers) {
            ModelBrandAvatarView(
                agent: member,
                fallbackName: member.name,
                size: size,
                isBusy: busyIds.contains(member.id)
            )
            .padding(1.5)
            .background(Circle().fill(haloColor))
            .contentShape(Circle())
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.36 : 0.12), radius: 3.5, x: 0, y: 1.5)
        }
        .buttonStyle(.plain)
        .help("\(member.name)（点击管理群成员）")
    }

    private func computeBounds(mainR: CGFloat, satR: CGFloat, points: [CGPoint]) -> CGRect {
        var minX = -mainR, maxX = mainR
        var minY = -mainR, maxY = mainR
        for pt in points {
            minX = min(minX, pt.x - satR)
            maxX = max(maxX, pt.x + satR)
            minY = min(minY, pt.y - satR)
            maxY = max(maxY, pt.y + satR)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
