//
//  MDComponents.swift
//  Midoku
//
//  SwiftUI versions of Midoku Web's building blocks (src/styles.css):
//  page head, square icon buttons, chips, search field, section labels, progress bar.
//

import SwiftUI

extension Font {
    /// Bricolage Grotesque at an exact size (web `--display`).
    static func mdDisplay(_ size: CGFloat, weight: Font.Weight = .heavy) -> Font {
        guard MDFont.available else { return .system(size: size, weight: weight) }
        let name = weight == .heavy || weight == .black ? "BricolageGrotesque-ExtraBold"
            : weight == .bold ? "BricolageGrotesque-Bold" : "BricolageGrotesque-SemiBold"
        return .custom(name, size: size, relativeTo: .largeTitle)
    }
}

/// `.page-head`: mono kicker over a 40pt display title, square actions on the right.
struct MDPageHeader<Actions: View>: View {
    var kicker: String?
    let title: String
    @ViewBuilder var actions: Actions

    init(kicker: String? = nil, title: String, @ViewBuilder actions: () -> Actions) {
        self.kicker = kicker
        self.title = title
        self.actions = actions()
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                if let kicker {
                    Text(kicker)
                        .font(.mdMono(12, weight: .medium))
                        .textCase(.uppercase)
                        .tracking(0.4)
                        .foregroundStyle(Color.mdText3)
                        .lineLimit(1)
                }
                Text(title)
                    .font(.mdDisplay(40))
                    .tracking(-1.4)
                    .foregroundStyle(Color.mdText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) { actions }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
    }
}

extension MDPageHeader where Actions == EmptyView {
    init(kicker: String? = nil, title: String) {
        self.init(kicker: kicker, title: title) { EmptyView() }
    }
}

/// `.icon-btn`: 44pt square, raised surface, hairline border. Use as a Button or Menu label.
struct MDIconBox: View {
    let systemImage: String
    var active = false
    var badge: Int?
    var size: CGFloat = 44
    /// `.icon-btn--glass`: flat dark translucent square over artwork (no blur, no liquid glass).
    var glass = false

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size > 40 ? 18 : 15, weight: .medium))
            .foregroundStyle(active ? Color.mdAccent : Color.mdText)
            .frame(width: size, height: size)
            .background(glass ? Color(red: 9 / 255, green: 9 / 255, blue: 11 / 255).opacity(0.55) : Color.mdS1)
            .overlay(Rectangle().strokeBorder(active ? Color.mdAccent : glass ? Color.white.opacity(0.12) : Color.mdLine, lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                if let badge, badge > 0 {
                    Text("\(badge)")
                        .font(.mdMono(11, weight: .bold))
                        .foregroundStyle(Color(uiColor: MDColor.onAccent))
                        .padding(.horizontal, 4)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(Color.mdAccent)
                        .offset(x: 6, y: -6)
                }
            }
            .contentShape(Rectangle())
    }
}

struct MDIconButton: View {
    let systemImage: String
    let label: String
    var active = false
    var badge: Int?
    var glass = false
    let action: () -> Void

    var body: some View {
        Button(action: action) { MDIconBox(systemImage: systemImage, active: active, badge: badge, glass: glass) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
    }
}

/// `.chip` / `.chip--lg`: square tab or filter chip; the selected one is filled white.
struct MDChip: View {
    let title: String
    var count: Int?
    var active = false
    var systemImage: String?
    var large = true
    var dashed = false

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage { Image(systemName: systemImage).font(.system(size: 12, weight: .semibold)) }
            if !title.isEmpty {
                Text(title)
                    .font(.mdSystem(size: large ? 14 : 13, weight: active ? .semibold : .medium))
                    .lineLimit(1)
            }
            if let count {
                Text("\(count)").font(.mdMono(12, weight: .medium)).opacity(0.6)
            }
        }
        .foregroundStyle(active ? Color(uiColor: MDColor.onAccent) : Color.mdText2)
        .padding(.horizontal, large ? 14 : 12)
        .frame(height: large ? 38 : 34)
        .background(active ? Color.mdText : Color.clear)
        .overlay(
            Rectangle().strokeBorder(active ? Color.mdText : Color.mdLine2,
                                     style: StrokeStyle(lineWidth: 1, dash: dashed ? [3, 3] : []))
        )
        .contentShape(Rectangle())
    }
}

/// `.field`: search / text field row.
struct MDSearchField: View {
    @Binding var text: String
    var prompt = "Search"
    var autofocus = true
    var onClose: (() -> Void)?
    var onSubmit: (() -> Void)?
    /// `.field--lg`: 54pt, 17pt medium text (the Search page's main field).
    var large = false
    /// Changing it puts the cursor in the field.
    var focusRequest = 0
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: large ? 18 : 16, weight: .medium))
            TextField(prompt, text: $text)
                .font(.mdSystem(size: large ? 17 : 16, weight: large ? .medium : .regular))
                .foregroundStyle(Color.mdText)
                .focused($focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { onSubmit?() }
            if onClose == nil, !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).frame(width: large ? 36 : 30, height: large ? 36 : 30).background(Color.mdS3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
            if let onClose {
                Button {
                    text = ""
                    onClose()
                } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .semibold)).frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close search")
            }
        }
        .foregroundStyle(focused ? Color.mdText : Color.mdText3)
        .padding(.leading, 14)
        .padding(.trailing, large ? 8 : 14)
        .frame(height: large ? 54 : 46)
        .background(Color.mdS1)
        .overlay(Rectangle().strokeBorder(focused ? Color.mdAccent : Color.mdLine, lineWidth: 1))
        .onAppear { if autofocus { focused = true } }
        .onChange(of: focusRequest) { _ in focused = true }
    }
}

/// `.label`: mono uppercase section label.
struct MDSectionLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.mdMono(11))
            .textCase(.uppercase)
            .tracking(1)
            .foregroundStyle(Color.mdText3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// `.thumb__bar`: 4pt reading progress along the bottom of a cover.
struct MDProgressBar: View {
    let fraction: Double
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.black.opacity(0.55))
                Rectangle().fill(Color.mdText).frame(width: geometry.size.width * max(0, min(1, fraction)))
            }
        }
        .frame(height: 4)
    }
}

/// `.badge`: square accent count badge (mono).
struct MDBadge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.mdMono(11, weight: .bold))
            .foregroundStyle(Color(uiColor: MDColor.onAccent))
            .padding(.horizontal, 5)
            .frame(minWidth: 20, minHeight: 20)
            .background(Color.mdAccent)
    }
}

/// `.underline-tabs`: text tabs over a hairline; the selected one is bold with a 2pt accent rule.
struct MDUnderlineTabs<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 24) { content }
                .padding(.horizontal, 16)
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Color.mdLine).frame(height: 1).allowsHitTesting(false) }
    }
}

struct MDUnderlineTab: View {
    let title: String
    var on = false
    /// Shows an × after the title (search / filter tabs that clear themselves).
    var clears = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.mdSystem(size: 15, weight: on ? .semibold : .medium))
                    .lineLimit(1)
                if clears { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)) }
            }
            .foregroundStyle(on ? Color.mdText : Color.mdText3)
            .padding(.bottom, 11)
            .overlay(alignment: .bottom) { Rectangle().fill(on ? Color.mdAccent : Color.clear).frame(height: 2) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}


/// `.chip` as a filter option: off (hairline), on (white fill), excluded (accent, struck through).
struct MDFilterChipStyle: ButtonStyle {
    enum State { case off, on, excluded }
    var state: State = .off
    var trailingSymbol: String?

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.label
                .strikethrough(state == .excluded)
            if let trailingSymbol {
                Image(systemName: trailingSymbol).font(.system(size: 11, weight: .bold))
            }
        }
        .font(.mdSystem(size: 13, weight: state == .off ? .medium : .semibold))
        .lineLimit(1)
        .foregroundStyle(state == .on ? Color(uiColor: MDColor.onAccent) : state == .excluded ? Color.mdAccent : Color.mdText2)
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(state == .on ? Color.mdText : state == .excluded ? Color.mdAccentSoft : Color.clear)
        .overlay(Rectangle().strokeBorder(state == .on ? Color.mdText : state == .excluded ? Color.mdAccent : Color.mdLine2, lineWidth: 1))
        .contentShape(Rectangle())
        .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Square check / cross box for filter lists.
struct MDCheckBox: View {
    enum State { case off, on, excluded }
    var state: State = .off

    var body: some View {
        Image(systemName: state == .excluded ? "xmark" : "checkmark")
            .font(.system(size: 12, weight: .heavy))
            .foregroundStyle(state == .off ? Color.clear : Color(uiColor: MDColor.onAccent))
            .frame(width: 22, height: 22)
            .background(state == .on ? Color.mdText : state == .excluded ? Color.mdAccent : Color.clear)
            .overlay(Rectangle().strokeBorder(state == .on ? Color.mdText : state == .excluded ? Color.mdAccent : Color.mdLine2, lineWidth: 1.5))
    }
}

/// Wrapping row of chips (`.chips--wrap`).
struct MDFlow: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0; y += lineHeight + lineSpacing; lineHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX; y += lineHeight + lineSpacing; lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

/// `.segmented`: equal-width square segments, the selected one filled white.
struct MDSegmented<Value: Hashable>: View {
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                if index > 0 { Rectangle().fill(Color.mdLine2).frame(width: 1) }
                let on = option == selection
                Button { selection = option } label: {
                    Text(title(option))
                        .font(.mdSystem(size: 13, weight: on ? .semibold : .medium))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(on ? Color(uiColor: MDColor.onAccent) : Color.mdText2)
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(on ? Color.mdText : Color.clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .frame(minHeight: 44)
        .fixedSize(horizontal: false, vertical: true)
        .overlay(Rectangle().strokeBorder(Color.mdLine2, lineWidth: 1))
    }
}
