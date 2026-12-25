import ClaudexCore
import SwiftUI

/// Callbacks from the island's views to the window controller.
struct IslandActions {
    var activateSession: (String) -> Void = { _ in }
    var togglePin: () -> Void = {}
    var collapse: () -> Void = {}
    var openSettings: () -> Void = {}
    var refresh: () -> Void = {}
    var openUpdate: () -> Void = {}
    var signIn: (Provider) -> Void = { _ in }
    var quit: () -> Void = {}
}

enum EarSide { case left, right }

/// One side of the band: glyph at the outer edge, traffic light next to the notch. When
/// expanded, the provider name and plan fade in beside the glyph. A ZStack keeps both ends
/// pinned so the content can never overflow the ear, whatever its (animated) width.
struct EarView: View {
    let summary: IslandViewModel.ProviderSummary
    let side: EarSide
    let expanded: Bool
    let showRing: Bool
    let compact: Bool

    var body: some View {
        let outer: CGFloat = expanded ? 14 : (compact ? 6 : 7)
        let inner: CGFloat = expanded ? 12 : (compact ? 4 : 5)
        ZStack {
            HStack(spacing: 8) {
                if side == .left {
                    glyph
                    if expanded { labels(alignment: .leading).transition(Self.labelTransition) }
                } else {
                    if expanded { labels(alignment: .trailing).transition(Self.labelTransition) }
                    glyph
                }
            }
            .frame(maxWidth: .infinity, alignment: side == .left ? .leading : .trailing)
            TrafficLight(lamps: summary.lamps, style: compact && !expanded ? .earCompact : .ear)
                .frame(maxWidth: .infinity, alignment: side == .left ? .trailing : .leading)
        }
        .padding(.leading, side == .left ? outer : inner)
        .padding(.trailing, side == .left ? inner : outer)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary.accessibility)
    }

    /// Labels appear once the band has mostly spread out (so they never overlap the glyph or
    /// get clipped by the still-growing island) and vanish quickly on collapse.
    static let labelTransition = AnyTransition.asymmetric(
        insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.16)),
        removal: .opacity.animation(.easeIn(duration: 0.08))
    )

    private var glyph: some View {
        GlyphWithRing(provider: summary.provider, fraction: summary.ring, level: summary.ringLevel,
                      diameter: compact && !expanded ? 17 : 19, showRing: showRing)
    }

    private func labels(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 0) {
            Text(summary.provider.displayName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.primaryText)
            if let plan = summary.plan {
                Text(plan)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }
}

struct BandView: View {
    let vm: IslandViewModel
    let notchWidth: CGFloat
    let expanded: Bool
    let showRing: Bool
    let compact: Bool

    var body: some View {
        HStack(spacing: 0) {
            EarView(summary: vm.claude, side: .left, expanded: expanded, showRing: showRing, compact: compact)
                .frame(maxWidth: .infinity)
            Color.clear.frame(width: notchWidth)
            EarView(summary: vm.codex, side: .right, expanded: expanded, showRing: showRing, compact: compact)
                .frame(maxWidth: .infinity)
        }
    }
}

struct PeekLineView: View {
    let event: PeekEvent

    var body: some View {
        HStack(spacing: 8) {
            TrafficLight(lamps: lamps, style: .row)
            ProviderGlyph(provider: event.provider, size: 11)
            Text(event.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.primaryText)
            Text(event.detail)
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .padding(.horizontal, 16)
    }

    private var lamps: LampTriple {
        switch event.lamp {
        case .red: return LampTriple(red: .blinking)
        case .yellow: return LampTriple(yellow: .steady)
        case .green: return LampTriple(green: .breathing)
        }
    }

    static func textWidth(_ e: PeekEvent) -> CGFloat {
        let bold = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let regular = NSFont.systemFont(ofSize: 12)
        let a = (e.title as NSString).size(withAttributes: [.font: bold]).width
        let b = (e.detail as NSString).size(withAttributes: [.font: regular]).width
        // lamp (14) + glyph (11) + four 8-pt gaps + 16-pt padding each side + slack.
        return ceil(a + b + 14 + 11 + 4 * 8 + 32 + 12)
    }
}

// MARK: - Expanded

struct UsageBar: View {
    let fraction: Double?
    let level: UsageLevel
    var isOld = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                // A bar that drains is empty at the limit; the red track still says so.
                Capsule().fill(level == .critical ? Theme.usage(level).opacity(0.35) : Theme.track)
                if let fraction, fraction > 0 || level != .critical {
                    Capsule()
                        .fill(isOld ? Theme.tertiaryText : Theme.usage(level))
                        .frame(width: max(3, geo.size.width * fraction))
                        .animation(.spring(response: 0.5, dampingFraction: 0.85), value: fraction)
                }
            }
        }
        .frame(height: 4)
    }
}

struct UsageCardView: View {
    let summary: IslandViewModel.ProviderSummary
    let rows: Int
    let metrics: IslandMetrics
    var signIn: (Provider) -> Void = { _ in }

    private static let maxLabelWidth: CGFloat = 80

    private static func width(_ label: String) -> CGFloat {
        ceil((label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium)]).width) + 1
    }

    /// Wide enough for the longest ordinary label ("Weekly · Opus"). Longer ones, such as model
    /// names, take the room they need on their own row and leave the reset time to the tooltip.
    private var labelWidth: CGFloat {
        summary.usage.filter { !$0.isNote }.map { Self.width($0.label) }
            .filter { $0 <= Self.maxLabelWidth }.max().map { max(40, $0) } ?? 40
    }

    private var countsRemaining: Bool { summary.provider.showsRemainingUsage }

    private func hintLabel(_ hint: UsageHint, _ symbol: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 8.5, weight: .semibold))
            Text(hint.text).font(.system(size: 10, weight: .medium)).underline(hint.signsIn)
        }
        .foregroundStyle(color)
        .lineLimit(1)
        .frame(height: metrics.usageRowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// Fits "≈↻ 23h 59m", "↻ 12:44 on 28 Dec" or "↻ 12:44 PM on 28 Dec".
    private var resetWidth: CGFloat { countsRemaining ? (ClockStyle.system.uses24Hour ? 98 : 114) : 58 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                ProviderGlyph(provider: summary.provider, size: 11)
                Text(summary.provider.displayName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                if let plan = summary.plan {
                    Text(plan).font(.system(size: 10)).foregroundStyle(Theme.tertiaryText)
                }
                Spacer(minLength: 0)
                if let note = summary.usageNote, !summary.usage.isEmpty {
                    Text(note).font(.system(size: 9.5)).foregroundStyle(Theme.tertiaryText)
                }
            }
            .lineLimit(1)
            .frame(height: metrics.usageCardChrome - 6, alignment: .center)
            .padding(.bottom, 6)

            if summary.usage.isEmpty {
                Text(summary.usageNote ?? "No usage data")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.tertiaryText)
                    .lineLimit(1)
                    .frame(height: metrics.usageRowHeight, alignment: .leading)
            }
            let labelWidth = labelWidth
            ForEach(summary.usage.prefix(rows)) { row in
                let isWide = row.isNote || Self.width(row.label) > Self.maxLabelWidth
                HStack(spacing: 7) {
                    Text(row.label)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryText)
                        .truncationMode(.middle)
                        .frame(minWidth: isWide ? 0 : labelWidth, maxWidth: isWide ? nil : labelWidth, alignment: .leading)
                        .layoutPriority(isWide ? 1 : 0)
                    if row.isNote {
                        Spacer(minLength: 0)
                    } else {
                        UsageBar(fraction: row.fraction, level: row.level, isOld: row.isOld).frame(minWidth: 28)
                    }
                    Text(row.percentText)
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(row.isOld ? Theme.tertiaryText : Theme.primaryText)
                        .contentTransition(.numericText())
                        .fixedSize()
                        .frame(minWidth: countsRemaining ? 51 : 34, alignment: .trailing)
                    if !isWide {
                        Text(row.resetText ?? "")
                            .font(.system(size: 9.5).monospacedDigit())
                            .foregroundStyle(Theme.tertiaryText)
                            .frame(width: resetWidth, alignment: .leading)
                    }
                }
                .help(row.resetHelp ?? "")
                .lineLimit(1)
                .frame(height: metrics.usageRowHeight)
            }
            if let forecast = summary.forecast {
                HStack(spacing: 5) {
                    Image(systemName: "hourglass").font(.system(size: 8.5, weight: .semibold))
                    Text(forecast).font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(Theme.usage(.high))
                .lineLimit(1)
                .frame(height: metrics.usageRowHeight, alignment: .leading)
                .help(summary.forecastHelp ?? forecast)
                .accessibilityElement(children: .combine)
            } else if let hint = summary.hint {
                if hint.signsIn {
                    Button { signIn(summary.provider) } label: { hintLabel(hint, "person.crop.circle", Theme.primaryText) }
                        .buttonStyle(.plain)
                        .help(hint.help)
                } else {
                    hintLabel(hint, "arrow.clockwise", Theme.secondaryText)
                        .help(hint.help)
                        .accessibilityElement(children: .combine)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// How full a session's context is: a short bar over "38% context".
struct ContextMeter: View {
    let context: IslandViewModel.ContextModel

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                Capsule().fill(context.isHigh ? Theme.usage(.high) : Color.white.opacity(0.45))
                    .frame(width: max(3, 54 * context.fraction))
            }
            .frame(width: 54, height: 3)
            .padding(.top, 5)
            Text(context.text)
                .font(.system(size: 9, weight: .medium).monospacedDigit())
                .foregroundStyle(context.isHigh ? Theme.usage(.high) : Theme.tertiaryText)
        }
        .lineLimit(1)
        .fixedSize()
        .help(context.help)
    }
}

struct SessionRowView: View {
    let row: IslandViewModel.SessionRowModel
    let height: CGFloat
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                TrafficLight(lamps: row.lamps, style: .row)
                ProviderGlyph(provider: row.provider, size: 11)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.primaryText)
                    Text(row.activity)
                        .font(.system(size: 10.5))
                        .foregroundStyle(row.isAttention ? Color(nsColor: Theme.red).opacity(0.95) : Theme.secondaryText)
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                if let context = row.context { ContextMeter(context: context) }
                VStack(alignment: .trailing, spacing: 2) {
                    TimelineView(.periodic(from: .now, by: 15)) { ctx in
                        Text(Formatters.elapsed(since: row.since, now: ctx.date))
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(Theme.secondaryText)
                    }
                    Text(row.badge)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(Theme.tertiaryText)
                }
                .lineLimit(1)
                .frame(minWidth: 54, alignment: .trailing)   // keeps the meters in one column
            }
            .padding(.horizontal, 10)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 9).fill(hovering ? Theme.rowHover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(row.provider.displayName) session \(row.title): \(row.activity)"
            + (row.context.map { ", \($0.text)" } ?? ""))
    }
}

struct FooterView: View {
    let vm: IslandViewModel
    let actions: IslandActions
    let pinned: Bool

    var body: some View {
        HStack(spacing: 14) {
            TimelineView(.periodic(from: .now, by: 10)) { ctx in
                Text(Self.updatedText(vm.lastUpdate, now: ctx.date))
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.tertiaryText)
            }
            if let update = vm.update {
                Button(action: actions.openUpdate) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.circle.fill").font(.system(size: 10))
                        Text("Version \(update.description) is available").font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(Color(nsColor: Theme.green))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open the download page on GitHub")
            }
            Spacer()
            footerButton("arrow.clockwise", "Refresh now", actions.refresh)
            footerButton(pinned ? "pin.fill" : "pin", pinned ? "Unpin" : "Keep open", actions.togglePin)
            footerButton("gearshape", "Settings", actions.openSettings)
            footerButton("power", "Quit ClaudexBar", actions.quit)
        }
        .padding(.horizontal, 6)
    }

    static func updatedText(_ date: Date?, now: Date) -> String {
        guard let date else { return "Starting…" }
        let e = Formatters.elapsed(since: date, now: now)
        return e == "now" ? "Updated just now" : "Updated \(e) ago"
    }

    private func footerButton(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

struct ExpandedContentView: View {
    let vm: IslandViewModel
    let metrics: IslandMetrics
    let actions: IslandActions
    let pinned: Bool

    var body: some View {
        let content = vm.contentMetrics
        VStack(spacing: 0) {
            Color.clear.frame(height: metrics.contentTopGap)
            HStack(alignment: .top, spacing: 18) {
                UsageCardView(summary: vm.claude, rows: content.usageRows, metrics: metrics, signIn: actions.signIn)
                UsageCardView(summary: vm.codex, rows: content.usageRows, metrics: metrics, signIn: actions.signIn)
            }
            .frame(height: metrics.usageCardChrome + CGFloat(content.usageRows) * metrics.usageRowHeight, alignment: .top)
            .padding(.horizontal, 6)

            Rectangle().fill(Theme.separator).frame(height: 1)
                .padding(.vertical, (metrics.sectionGap - 1) / 2)

            if vm.rows.isEmpty {
                VStack(spacing: 2) {
                    Text("No active sessions")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.secondaryText)
                    Text("Claude Code and Codex sessions appear here while they run")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.tertiaryText)
                }
                .frame(height: metrics.emptyStateHeight)
            } else {
                VStack(spacing: 0) {
                    ForEach(vm.rows) { row in
                        SessionRowView(row: row, height: metrics.sessionRowHeight) { actions.activateSession(row.id) }
                    }
                    if vm.hiddenRowCount > 0 {
                        Text("+\(vm.hiddenRowCount) more")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.tertiaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 10)
                            .frame(height: metrics.sessionRowHeight)
                    }
                }
            }

            Rectangle().fill(Theme.separator).frame(height: 1)
                .padding(.vertical, (metrics.sectionGap - 1) / 2)
            FooterView(vm: vm, actions: actions, pinned: pinned)
                .frame(height: metrics.footerHeight)
            Color.clear.frame(height: metrics.bottomPadding)
        }
        .padding(.horizontal, 12)
    }
}
