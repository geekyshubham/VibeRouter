import SwiftUI

// The layout every settings screen shares: the same cards as the panel and the usage pages,
// with a hairline between rows and every control on the right edge.

/// A scrolling column of `SettingsGroup`s.
struct SettingsForm<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.xxl) { content() }
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(DS.Space.xl)
        }
        .font(DS.Font.body)
        .toggleStyle(SettingToggleStyle())
        .buttonStyle(SoftActionButtonStyle())
    }
}

/// Rows on one card, with an optional title above and a note below.
struct SettingsGroup<Content: View, Header: View, Footer: View>: View {
    @ViewBuilder var content: () -> Content
    @ViewBuilder var header: () -> Header
    @ViewBuilder var footer: () -> Footer

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            header().padding(.horizontal, DS.Space.xs)
            _VariadicView.Tree(SettingsRows()) { content() }
                .cardSurface(tint: Palette.accent)
            footer().padding(.horizontal, DS.Space.xs)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension SettingsGroup where Header == EmptyView, Footer == EmptyView {
    init(@ViewBuilder content: @escaping () -> Content) {
        self.init(content: content, header: { EmptyView() }, footer: { EmptyView() })
    }
}

extension SettingsGroup where Footer == EmptyView {
    init(@ViewBuilder content: @escaping () -> Content, @ViewBuilder header: @escaping () -> Header) {
        self.init(content: content, header: header, footer: { EmptyView() })
    }
}

/// Gives each row its padding and draws the lines between them.
private struct SettingsRows: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(children) { row in
                row
                    .frame(maxWidth: .infinity, minHeight: 20 * DS.Font.scale, alignment: .leading)
                    .padding(.horizontal, DS.Space.lg)
                    .padding(.vertical, 10)
                if row.id != children.last?.id {
                    Rectangle().fill(Palette.hairline).frame(height: 1).padding(.horizontal, DS.Space.lg)
                }
            }
        }
    }
}

/// The name on the left, the switch on the right.
struct SettingToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: DS.Space.lg) {
            // VoiceOver reads the name from the switch itself.
            configuration.label.foregroundStyle(Palette.text).accessibilityHidden(true)
            Spacer(minLength: 0)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .tint(Palette.accentFill)
        }
    }
}

/// A setting chosen from a menu.
struct SettingPicker<Value: Hashable, Options: View>: View {
    let title: String
    var detail: String? = nil
    @Binding var selection: Value
    @ViewBuilder var options: () -> Options

    init(_ title: String, _ detail: String? = nil, selection: Binding<Value>, @ViewBuilder options: @escaping () -> Options) {
        self.title = title
        self.detail = detail
        _selection = selection
        self.options = options
    }

    var body: some View {
        HStack(spacing: DS.Space.lg) {
            SettingLabel(title, detail).accessibilityHidden(true)
            Spacer(minLength: 0)
            Picker(title, selection: $selection, content: options)
                .labelsHidden()
                .fixedSize()
                .accessibilityHint(detail ?? "")
        }
    }
}

/// A number changed in steps, with its value beside the arrows.
struct SettingStepper<Value: Strideable>: View {
    let title: String
    let text: String
    @Binding var value: Value
    let range: ClosedRange<Value>
    let step: Value.Stride

    var body: some View {
        HStack(spacing: DS.Space.md) {
            Text(title).foregroundStyle(Palette.text).accessibilityHidden(true)
            Spacer(minLength: 0)
            Text(text)
                .font(DS.Font.body.monospacedDigit())
                .foregroundStyle(Palette.textSecondary)
                .accessibilityHidden(true)
            Stepper(title, value: $value, in: range, step: step)
                .labelsHidden()
                .accessibilityValue(text)
        }
    }
}

/// A button with more ways to do the same thing behind its arrow. Without a main action, all of it opens the menu.
struct MenuButton<Items: View>: View {
    let title: String
    let spokenTitle: String
    var action: (() -> Void)? = nil
    @ViewBuilder var items: () -> Items

    var body: some View {
        HStack(spacing: 0) {
            if let action {
                Button(title, action: action)
                    .buttonStyle(SegmentButtonStyle(leading: 12, trailing: 10))
                    .accessibilityLabel(spokenTitle)
                Rectangle().fill(Palette.hairline).frame(width: 1, height: 14)
                Menu(content: items) { Image(systemName: "chevron.down").font(DS.Font.size(11, .medium)) }
                    .menuStyle(.button)
                    .buttonStyle(SegmentButtonStyle(leading: 7, trailing: 8))
                    .menuIndicator(.hidden)
                    .accessibilityLabel("\(spokenTitle), other ways")
            } else {
                Menu(content: items) {
                    HStack(spacing: DS.Space.sm) {
                        Text(title)
                        Image(systemName: "chevron.down").font(DS.Font.size(11, .medium)).foregroundStyle(Palette.textSecondary)
                    }
                }
                .menuStyle(.button)
                .buttonStyle(SegmentButtonStyle(leading: 12, trailing: 8))
                .menuIndicator(.hidden)
                .accessibilityLabel(spokenTitle)
            }
        }
        .background(Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
        .fixedSize()
    }
}

/// One part of a `MenuButton`: it fills on hover, and the border belongs to the whole.
private struct SegmentButtonStyle: ButtonStyle {
    let leading: CGFloat
    let trailing: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        Fill(configuration: configuration, leading: leading, trailing: trailing)
    }

    private struct Fill: View {
        let configuration: Configuration
        let leading: CGFloat
        let trailing: CGFloat
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(DS.Font.size(12))
                .foregroundStyle(Palette.text)
                .padding(.leading, leading)
                .padding(.trailing, trailing)
                .frame(minHeight: 28 * DS.Font.scale)
                .background(hovering || configuration.isPressed ? Palette.surfaceSunken : Color.clear)
                .opacity(isEnabled ? 1 : 0.45)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}
