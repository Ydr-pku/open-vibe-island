import AppKit
import SwiftUI
import OpenIslandCore

/// Per-cell state for the closed-island agents grid. Drives tile rendering:
/// running = full color, idle = dim, waiting = opacity pulse.
enum AgentGridCellState: Equatable {
    case running
    case idle
    case waiting
}

/// One cell in the closed-island agents grid. `.session` carries the agent
/// tool's brand color and its current state. `.overflow` is a single trailing
/// cell shown when there are more sessions than the grid can display.
enum AgentGridCell: Equatable {
    case session(color: Color, state: AgentGridCellState)
    case overflow(Int)
}

/// Concrete payload for the closed island's right slot. The `AppModel`
/// computes one of these from live session state according to the user's
/// `islandRightSlot` preference; the view side is agnostic to which
/// setting produced it.
struct WeeklyQuotaPresentation: Equatable, Hashable, Identifiable {
    let id: String
    let title: String
    let remaining: Int?
    let timeRemaining: Int?

    init(id: String? = nil, title: String, remaining: Int?, timeRemaining: Int?) {
        self.id = id ?? title
        self.title = title
        self.remaining = remaining
        self.timeRemaining = timeRemaining
    }
}

enum IslandRightSlotContent: Equatable {
    case weekly([WeeklyQuotaPresentation])
    case count(Int)              // "×N" badge
    case agents([AgentGridCell]) // balanced grid, one tile per session
    case usage(
        quotaRemainingPercentage: Int?,
        resetTimeRemainingPercentage: Int?
    )
}

// MARK: - Right-slot renderers

struct V6RightSlotView: View {
    let content: IslandRightSlotContent

    var body: some View {
        switch content {
        case .weekly(let quotas):
            HStack(spacing: 9) {
                ForEach(quotas) { quota in
                    HStack(spacing: 3) {
                        Text(quota.title).foregroundStyle(.white.opacity(0.8))
                        VStack(spacing: 0) {
                            Text(quota.remaining.map(String.init) ?? "—").foregroundStyle(.green)
                            Text(quota.timeRemaining.map(String.init) ?? "—").foregroundStyle(.white.opacity(0.8))
                        }
                        Text("%").foregroundStyle(.white.opacity(0.8))
                    }
                    .accessibilityLabel("\(quota.title) weekly, quota \(quota.remaining.map(String.init) ?? "unknown") percent, time \(quota.timeRemaining.map(String.init) ?? "unknown") percent")
                }
            }
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .fixedSize()
        case .count(let n):
            Text("×\(n)")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(V6Palette.paper.opacity(0.72))
        case .agents(let cells):
            AgentsGridBody(cells: cells)
        case .usage(let quotaRemainingPercentage, let resetTimeRemainingPercentage):
            let quotaText = quotaRemainingPercentage.map { "\($0)%" } ?? "—%"
            let resetText = resetTimeRemainingPercentage.map { "\($0)%" } ?? "—%"
            HStack(spacing: 4) {
                Text("Q\(quotaText)")
                    .foregroundStyle(quotaRemainingPercentage.map(remainingQuotaColor) ?? .white.opacity(0.68))
                Text("T\(resetText)")
                    .foregroundStyle(.white.opacity(0.68))
            }
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    /// Intrinsic width used by the fluid-layout math. Values are slightly
    /// padded beyond the raw text measurement so the pill always reserves
    /// enough room for the `.fixedSize()` content to render on one line,
    /// without HStack compression forcing a wrap.
    static func intrinsicWidth(of content: IslandRightSlotContent) -> CGFloat {
        switch content {
        case .weekly(let quotas):
            return CGFloat(quotas.reduce(0) { $0 + $1.title.count + 5 }) * 5.6 + CGFloat(max(0, quotas.count - 1)) * 9
        case .count(let n):
            let digits = Double(max(1, String(n).count))
            // "×" + digits at 11pt mono ≈ 7.2pt/char.
            return CGFloat(14.4 + max(0.0, digits - 1.0) * 7.2)
        case .agents(let cells):
            let n = cells.count
            guard n > 0 else { return 0 }
            let rows = balancedRows(n)
            let maxRow = rows.max() ?? 0
            let geom = cellGeometry(rowCount: rows.count)
            return CGFloat(maxRow) * geom.cell + CGFloat(max(0, maxRow - 1)) * geom.gap
        case .usage(let quotaRemainingPercentage, let resetTimeRemainingPercentage):
            let quotaText = quotaRemainingPercentage.map(String.init) ?? "—"
            let timeText = resetTimeRemainingPercentage.map(String.init) ?? "—"
            let characterCount = "Q\(quotaText)% T\(timeText)%".count
            return CGFloat(Double(characterCount) * 6.2)
        }
    }

    private func remainingQuotaColor(_ percentage: Int) -> Color {
        switch percentage {
        case ...10:
            .red.opacity(0.95)
        case 11...30:
            .orange.opacity(0.95)
        default:
            .green.opacity(0.95)
        }
    }

    // MARK: Balanced layout algorithm
    //
    // For each n from 1 to 9, we hand-tune the per-row cell counts so the
    // matrix reads as a deliberate shape instead of a wrap-at-4-columns grid.
    // For n >= 10 the AppModel caps the list at 7 sessions + 1 overflow cell,
    // which lays out as [4,4] — so balancedRows(8) is what actually renders
    // for all high-count cases in production.
    static func balancedRows(_ n: Int) -> [Int] {
        switch n {
        case ..<1: return []
        case 1: return [1]
        case 2: return [2]
        case 3: return [3]
        case 4: return [2, 2]
        case 5: return [3, 2]
        case 6: return [3, 3]
        case 7: return [4, 3]
        case 8: return [4, 4]
        case 9: return [3, 3, 3]
        default: return [4, 4]
        }
    }

    /// Cell size shrinks when the matrix has 3 rows so total height still
    /// fits inside the pill's internal vertical budget (~20pt).
    static func cellGeometry(rowCount: Int) -> (cell: CGFloat, gap: CGFloat, radius: CGFloat) {
        if rowCount >= 3 { return (cell: 6, gap: 1.5, radius: 1.0) }
        return (cell: 8, gap: 2, radius: 1.5)
    }

    static func splitIntoRows(_ cells: [AgentGridCell], rowSizes: [Int]) -> [[AgentGridCell]] {
        var out: [[AgentGridCell]] = []
        var idx = 0
        for size in rowSizes {
            let end = min(idx + size, cells.count)
            out.append(Array(cells[idx..<end]))
            idx = end
            if idx >= cells.count { break }
        }
        return out
    }
}

// MARK: - Agents grid body

/// V1a Dense Grid renderer. 2D matrix of 8×8 rounded squares (6×6 when 3 rows),
/// each row horizontally centered around the widest row. Running = full color,
/// idle = 22% alpha, waiting = opacity 0.35 ↔ 1 breathing pulse.
private struct AgentsGridBody: View {
    let cells: [AgentGridCell]

    var body: some View {
        let rowSizes = V6RightSlotView.balancedRows(cells.count)
        let geom = V6RightSlotView.cellGeometry(rowCount: rowSizes.count)
        let rows = V6RightSlotView.splitIntoRows(cells, rowSizes: rowSizes)

        VStack(spacing: geom.gap) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: geom.gap) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        AgentsGridTileView(cell: cell, size: geom.cell, radius: geom.radius)
                    }
                }
            }
        }
        .fixedSize()
    }
}

private struct AgentsGridTileView: View {
    let cell: AgentGridCell
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        switch cell {
        case .session(let color, let state):
            switch state {
            case .running:
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(color)
                    .frame(width: size, height: size)
            case .idle:
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(color.opacity(0.22))
                    .frame(width: size, height: size)
            case .waiting:
                AgentsGridWaitingTile(color: color, size: size, radius: radius)
            }
        case .overflow(let n):
            ZStack {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(V6Palette.paper.opacity(0.14))
                Text("+\(n)")
                    .font(.system(size: max(5, size * 0.55), weight: .bold, design: .monospaced))
                    .foregroundStyle(V6Palette.paper)
            }
            .frame(width: size, height: size)
        }
    }
}

private struct AgentsGridWaitingTile: View {
    let color: Color
    let size: CGFloat
    let radius: CGFloat
    @State private var pulse = false

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(color)
            .frame(width: size, height: size)
            .opacity(pulse ? 1.0 : 0.35)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
    }
}

// MARK: - Center label renderer

struct V6CenterLabelView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(V6Palette.paper)
    }

    static func intrinsicWidth(of text: String) -> CGFloat {
        CGFloat(Double(text.count) * 7.3 + 10)
    }
}

// MARK: - Closed-pill layouts

enum ClosedMonitorLabel {
    static func text(cpuHosts: [CPUHostState], npuState: ConnectionState) -> String? {
        let cpu = cpuHosts.contains(where: \.isMonitoring)
        let npu = npuState.isMonitoring
        switch (cpu, npu) {
        case (true, true): return "CPU · NPU"
        case (true, false): return "CPU"
        case (false, true): return "NPU"
        case (false, false): return nil
        }
    }

    static func width(for text: String?) -> CGFloat {
        guard let text else { return 0 }
        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width) + 2
    }
}

/// The canonical v6 closed-island pill rendered inside a fixed-height frame.
/// Pure view — takes all parameters explicitly so it can be reused for the
/// live settings preview and the real island.
struct V6ClosedPill: View {
    var mode: UnifiedBars.Mode
    var label: String?          // suppressed automatically in MacBook layout
    var rightSlot: IslandRightSlotContent?
    var layout: V6ClosedLayout
    var height: CGFloat = 32

    /// MacBook mode only — width of the physical notch cutout to wrap.
    var physicalNotchWidth: CGFloat = 0

    /// External mode only — minimum pill width (locked). Defaults to the
    /// width that fits just the glyph.
    var minWidth: CGFloat = 70
    var monitorLabel: String? = nil
    var leftSlot: IslandRightSlotContent? = nil

    private var leftWidth: CGFloat {
        leftSlot.map(V6RightSlotView.intrinsicWidth) ?? ClosedMonitorLabel.width(for: monitorLabel)
    }

    static func contentWidth(layout: V6ClosedLayout, height: CGFloat, physicalNotchWidth: CGFloat,
                             label: String?, rightSlot: IslandRightSlotContent?,
                             monitorLabel: String? = nil,
                             leftSlot: IslandRightSlotContent? = nil,
                             minWidth: CGFloat = 70) -> CGFloat {
        let pad = height / 2
        let leftW = leftSlot.map(V6RightSlotView.intrinsicWidth) ?? ClosedMonitorLabel.width(for: monitorLabel)
        let rightW = rightSlot.map { V6RightSlotView.intrinsicWidth(of: $0) } ?? 0
        if layout == .macbook {
            return physicalNotchWidth + 2 * max(44, max(leftW, rightW) + pad)
        }
        let labelW = label.map { 6 + V6CenterLabelView.intrinsicWidth(of: $0) } ?? 0
        return max(minWidth, pad * 2 + leftW + labelW + innerGap + rightW)
    }

    @ViewBuilder
    private var leftContent: some View {
        if let leftSlot {
            V6RightSlotView(content: leftSlot)
        } else if let monitorLabel {
            Text(monitorLabel)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    var body: some View {
        switch layout {
        case .external: externalBody
        case .macbook:  macbookBody
        }
    }

    // Horizontal edge padding is identical left/right — canonical v6 pill
    // has r = h/2 semicircular bottoms, so edge inset = r keeps content
    // clear of the curve.
    private var pad: CGFloat { height / 2 }

    // Minimum breathing room between the center label (or glyph, when no
    // label) and the right-slot content so they never touch at small widths.
    private static let innerGap: CGFloat = 6

    // MARK: External (fluid)

    private var externalBody: some View {
        let width = Self.contentWidth(layout: .external, height: height, physicalNotchWidth: 0,
                                      label: label, rightSlot: rightSlot, monitorLabel: monitorLabel, leftSlot: leftSlot, minWidth: minWidth)

        return ZStack {
            V6ClosedPillShape()
                .fill(V6Palette.ink)

            HStack(spacing: 0) {
                leftContent
                    .frame(width: leftWidth, height: 24, alignment: .leading)

                if let label {
                    V6CenterLabelView(text: label)
                        .padding(.leading, 6)
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }

                Spacer(minLength: Self.innerGap)

                if let rightSlot {
                    V6RightSlotView(content: rightSlot)
                        .transition(.opacity.combined(with: .move(edge: .trailing)))
                }
            }
            .padding(.horizontal, pad)
        }
        .frame(width: width, height: height)
        .animation(
            .timingCurve(0.4, 0, 0.2, 1, duration: 0.45),
            value: AnyHashable([
                AnyHashable(label ?? ""),
                AnyHashable(leftSlot.map(RightSlotKey.init) ?? .none),
                AnyHashable(rightSlot.map(RightSlotKey.init) ?? .none),
                AnyHashable(mode),
            ])
        )
    }

    // MARK: MacBook (outer width locked)

    private var macbookBody: some View {
        let outer = Self.contentWidth(layout: .macbook, height: height, physicalNotchWidth: physicalNotchWidth,
                                      label: nil, rightSlot: rightSlot, monitorLabel: monitorLabel, leftSlot: leftSlot)

        return ZStack {
            V6ClosedPillShape()
                .fill(V6Palette.ink)

            HStack(spacing: 0) {
                leftContent
                    .frame(width: leftWidth, height: 24, alignment: .leading)

                Spacer(minLength: 0)

                if let rightSlot {
                    V6RightSlotView(content: rightSlot)
                }
            }
            .padding(.horizontal, pad)
        }
        .frame(width: outer, height: height)
    }
}

enum V6ClosedLayout: Equatable {
    case external
    case macbook
}

private enum RightSlotKey: Hashable {
    case weekly([WeeklyQuotaPresentation])
    case count(Int)
    case agents(Int)
    case usage(Int?, Int?)

    init(_ content: IslandRightSlotContent) {
        switch content {
        case .weekly(let quotas): self = .weekly(quotas)
        case .count(let n):    self = .count(n)
        case .agents(let cs):  self = .agents(cs.count)
        case .usage(let quota, let time): self = .usage(quota, time)
        }
    }
}

// MARK: - Settings-tab live preview

/// Fixed-width pill that mimics the real island inside the settings-tab
/// preview stage. Parameters match what the tab exposes.
struct IslandPreviewPill: View {
    let mode: UnifiedBars.Mode
    let label: String?
    let rightSlot: IslandRightSlotContent?
    let layout: V6ClosedLayout
    let physicalNotchWidth: CGFloat
    let now: Date

    var body: some View {
        V6ClosedPill(
            mode: mode,
            label: label,
            rightSlot: rightSlot,
            layout: layout,
            physicalNotchWidth: physicalNotchWidth
        )
        .frame(maxWidth: .infinity, alignment: .center)
    }
}
