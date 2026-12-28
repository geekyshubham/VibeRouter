import SwiftUI

// MARK: - Design tokens

/// Central design system for VibeRouter.
///
/// Direction: an instrument panel for quota. Graphite surfaces that stay out of
/// the way, one cobalt accent for the primary action and selection, and color
/// reserved for data: provider series and quota state. Depth comes from surface
/// steps and hairlines, not glass, glows or gradients. Colors live in `Palette`
/// and resolve per appearance, so light and dark share one set of names.
enum DS {
    /// 4-pt rhythm, with a 2-pt step for nudges inside small controls.
    enum Space {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 6
        static let md: CGFloat = 8
        static let lg: CGFloat = 12
        static let xl: CGFloat = 16
        static let xxl: CGFloat = 20
        static let xxxl: CGFloat = 28
    }

    enum Radius {
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let pill: CGFloat = 999
    }

    /// One ease-out curve, two durations. No springs that overshoot.
    /// Every animated call site should check `accessibilityReduceMotion`.
    enum Motion {
        static let quick = Animation.easeOut(duration: 0.14)
        static let spring = Animation.easeOut(duration: 0.24)
        static let springSnappy = Animation.easeOut(duration: 0.18)
        static let expand = Animation.easeOut(duration: 0.22)
    }

    /// Figures are tabular everywhere so columns of numbers line up. Nothing is smaller than
    /// 11 pt. macOS has no system text size for apps, so the Settings choice scales these;
    /// `textSizeRoot()` rebuilds a window when it changes.
    enum Font {
        static var scale: CGFloat { CGFloat(AppSettings.shared.textScale) }

        static func size(_ points: CGFloat, _ weight: SwiftUI.Font.Weight = .regular) -> SwiftUI.Font {
            .system(size: (max(11, points) * scale).rounded(), weight: weight)
        }

        static var label: SwiftUI.Font { size(11) }
        static var labelStrong: SwiftUI.Font { size(11, .medium) }
        static var meta: SwiftUI.Font { size(11).monospacedDigit() }
        static var row: SwiftUI.Font { size(12) }
        static var rowStrong: SwiftUI.Font { size(12, .medium) }
        static var body: SwiftUI.Font { size(13) }
        static var title: SwiftUI.Font { size(13, .medium) }
        static var heading: SwiftUI.Font { size(17, .medium) }
        static var figure: SwiftUI.Font { size(20, .medium).monospacedDigit() }
        static var display: SwiftUI.Font { size(28, .medium).monospacedDigit() }
    }
}

// MARK: - Live status dot

/// The proxy's live dot: the product's one signature detail. A solid dot with a
/// thin ring when live, a hollow muted ring when stopped. No looping pulse.
struct PulsingDot: View {
    var color: Color
    var active: Bool = true
    var size: CGFloat = 8

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(active ? color.opacity(0.35) : Palette.textMuted, lineWidth: 1)
                .frame(width: size + 6, height: size + 6)
            if active {
                Circle().fill(color).frame(width: size, height: size)
            }
        }
        .frame(width: size + 8, height: size + 8)
        .accessibilityHidden(true)
    }
}

// MARK: - Brand mark

/// The VibeRouter glyph on its cobalt tile, the same mark as the console.
struct BrandMark: View {
    var size: CGFloat = 26

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(Palette.accentFill)
            .overlay {
                if let glyph = IconCatalog.shared.image(named: "glyph.png", template: true) {
                    Image(nsImage: glyph)
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(Palette.onAccent)
                        .padding(size * 0.21)
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// "91% used · 9% left": what is used leads, what is left follows quietly.
struct UsedLeftText: View {
    let text: String

    var body: some View {
        let parts = text.components(separatedBy: " · ")
        (Text(parts[0]).font(DS.Font.rowStrong.monospacedDigit()).foregroundColor(Palette.text)
            + Text(parts.dropFirst().map { "  " + $0 }.joined()).font(DS.Font.row.monospacedDigit()).foregroundColor(Palette.textSecondary))
            .accessibilityLabel(text.replacingOccurrences(of: " · ", with: ", "))
    }
}

// MARK: - Segmented tab bar

/// Segmented control on a sunken track. The selected segment is raised out of it,
/// and slides with a short ease-out.
struct SegmentedTabBar<Tab: Hashable & Identifiable>: View {
    let tabs: [Tab]
    @Binding var selection: Tab
    var title: (Tab) -> String
    var icon: (Tab) -> String? = { _ in nil }
    var accent: Color = Palette.accent

    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                segment(for: tab)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Palette.track)
        )
    }

    private func segment(for tab: Tab) -> some View {
        let isSelected = tab == selection
        return Button {
            if reduceMotion {
                selection = tab
            } else {
                withAnimation(DS.Motion.springSnappy) { selection = tab }
            }
        } label: {
            HStack(spacing: 6) {
                if let symbol = icon(tab) {
                    Image(systemName: symbol)
                        .font(DS.Font.size(11, .regular))
                }
                Text(title(tab))
                    .font(DS.Font.size(12, isSelected ? .medium : .regular))
            }
            .foregroundStyle(isSelected ? Palette.text : Palette.textSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 28 * DS.Font.scale)
            .background(indicator(isSelected: isSelected))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    @ViewBuilder
    private func indicator(isSelected: Bool) -> some View {
        if isSelected {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Palette.raised)
                .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                .matchedGeometryEffect(id: "tab.indicator", in: namespace)
        }
    }
}

// MARK: - Section header

/// Section title with an optional muted icon, subtitle and trailing accessory.
/// Icons take the text color; they never get their own chip or tint.
struct SectionHeaderLabel<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var systemImage: String? = nil
    var tint: Color = Palette.accent
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: DS.Space.md) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(DS.Font.size(13, .regular))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(width: 16)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(DS.Font.size(13, .medium))
                    .foregroundStyle(Palette.text)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DS.Font.label)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DS.Space.sm)
            trailing()
        }
    }
}

extension SectionHeaderLabel where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, systemImage: String? = nil, tint: Color = Palette.accent) {
        self.init(title: title, subtitle: subtitle, systemImage: systemImage, tint: tint, trailing: { EmptyView() })
    }
}

// MARK: - Stat tile

/// A label, a figure and what the figure compares to. Nothing else.
struct StatTile: View {
    let label: String
    let value: String
    var sublabel: String? = nil
    var systemImage: String? = nil
    var tint: Color = Palette.accent
    var alignment: HorizontalAlignment = .leading

    var body: some View {
        VStack(alignment: alignment, spacing: DS.Space.xs) {
            Text(label)
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
            Text(value)
                .font(DS.Font.figure)
                .foregroundStyle(Palette.text)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let sublabel, !sublabel.isEmpty {
                Text(sublabel)
                    .font(DS.Font.meta)
                    .foregroundStyle(Palette.textMuted)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .center)
        .padding(DS.Space.lg)
        .cardSurface(tint: tint)
    }
}

// MARK: - Text size

private struct TextSizeRoot: ViewModifier {
    @ObservedObject private var settings = AppSettings.shared
    func body(content: Content) -> some View {
        content.font(DS.Font.body).id(settings.textScale)
    }
}

extension View {
    /// Put this on the outermost view of every window, so the text size setting applies at once.
    func textSizeRoot() -> some View { modifier(TextSizeRoot()) }
}

// MARK: - Small shared pieces

/// A short status word. Neutral background, because a tinted one takes the text below 4.5:1.
struct Chip: View {
    let text: String
    var systemImage: String? = nil
    var color: Color = Palette.textSecondary

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage).accessibilityHidden(true) }
            Text(text).lineLimit(1)
        }
        .font(DS.Font.labelStrong)
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Palette.surfaceSunken, in: Capsule())
        .fixedSize()
    }
}

/// The outcome of an action, shown where the action was taken.
struct InlineNotice: Equatable {
    var text: String
    var isError = false
    /// Raw output for support. Shown only on request.
    var details: String? = nil
}

struct InlineNoticeView: View {
    let notice: InlineNotice
    var onDismiss: (() -> Void)? = nil
    @State private var showsDetails = false

    var body: some View {
        HStack(alignment: .top, spacing: DS.Space.sm) {
            Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(notice.isError ? MenuBarDesign.danger : MenuBarDesign.success)
                .accessibilityLabel(notice.isError ? "Problem" : "Done")
            VStack(alignment: .leading, spacing: 2) {
                Text(Privacy.text(notice.text))
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let details = notice.details, !details.isEmpty {
                    Button(showsDetails ? "Hide details" : "Show details") { showsDetails.toggle() }
                        .buttonStyle(.plain)
                        .foregroundStyle(Palette.accent)
                    if showsDetails {
                        Text(Privacy.text(details))
                            .foregroundStyle(Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            Spacer(minLength: 0)
            if let onDismiss {
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.textSecondary)
                    .accessibilityLabel("Dismiss")
            }
        }
        .font(DS.Font.label)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Surfaces

extension View {
    /// Card surface: one step up from the panel with a hairline, identical on
    /// every macOS version. `tint` is accepted for call-site compatibility only.
    func cardSurface(tint: Color, cornerRadius: CGFloat = MenuBarDesign.cardCornerRadius) -> some View {
        background(GlassCardBackground(tint: tint, cornerRadius: cornerRadius))
    }
}

// MARK: - Button styles

/// Filled primary action. Hover deepens a step; press scales to 0.98.
struct ProminentActionButtonStyle: ButtonStyle {
    var tint: Color = Palette.accentFill
    var fullWidth: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        StyleBody(configuration: configuration, tint: tint, fullWidth: fullWidth)
    }

    private struct StyleBody: View {
        let configuration: Configuration
        let tint: Color
        let fullWidth: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(DS.Font.size(12, .medium))
                .foregroundStyle(Palette.onAccent)
                .padding(.horizontal, DS.Space.lg)
                .frame(minHeight: 28 * DS.Font.scale)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(tint)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.black.opacity(hovering ? 0.08 : 0))
                        )
                )
                .opacity(isEnabled ? 1 : 0.45)
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .animation(DS.Motion.quick, value: hovering)
                .animation(DS.Motion.quick, value: configuration.isPressed)
                .onHover { hovering = $0 }
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

/// Bordered secondary action on the surface. Hover fills one surface step.
struct SoftActionButtonStyle: ButtonStyle {
    var tint: Color = Palette.accent
    var fullWidth: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        StyleBody(configuration: configuration, fullWidth: fullWidth)
    }

    private struct StyleBody: View {
        let configuration: Configuration
        let fullWidth: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(DS.Font.size(12, .regular))
                .foregroundStyle(Palette.text)
                .padding(.horizontal, DS.Space.lg)
                .frame(minHeight: 28 * DS.Font.scale)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hovering ? Palette.surfaceSunken : Palette.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Palette.hairline, lineWidth: 1)
                        )
                )
                .opacity(isEnabled ? 1 : 0.45)
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .animation(DS.Motion.quick, value: hovering)
                .animation(DS.Motion.quick, value: configuration.isPressed)
                .onHover { hovering = $0 }
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

/// Compact icon button. Muted at rest; hover shows a sunken square and text color.
struct IconActionButtonStyle: ButtonStyle {
    /// Applied on hover only, so destructive actions (Quit) still read as such.
    var tint: Color = Palette.text

    func makeBody(configuration: Configuration) -> some View {
        StyleBody(configuration: configuration, tint: tint)
    }

    private struct StyleBody: View {
        let configuration: Configuration
        let tint: Color
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(DS.Font.size(13, .regular))
                .foregroundStyle(hovering ? tint : Palette.textSecondary)
                .frame(width: 28 * DS.Font.scale, height: 28 * DS.Font.scale)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering ? Palette.surfaceSunken : Color.clear)
                )
                .opacity(isEnabled ? 1 : 0.4)
                .scaleEffect(configuration.isPressed ? 0.94 : 1)
                .animation(DS.Motion.quick, value: hovering)
                .animation(DS.Motion.quick, value: configuration.isPressed)
                .onHover { hovering = $0 }
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }
}
