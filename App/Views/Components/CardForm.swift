import SwiftUI

/// A section of a grouped form that's a white card on the canvas in Light Mode. macOS draws those
/// sections in a faint grey that apps can't change, so each one reports where its rows are and
/// `cardSections()` draws a card right behind it. In Dark Mode it's an ordinary section.
struct CardSection<Content: View, Header: View, Footer: View>: View {
  @State private var id = UUID()
  private let content: Content
  private let header: Header
  private let footer: Footer

  init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header, @ViewBuilder footer: () -> Footer) {
    self.content = content()
    self.header = header()
    self.footer = footer()
  }

  var body: some View {
    Section {
      // Applies to every row, and the frames are joined into the section's.
      Group { content }
        .background {
          GeometryReader { proxy in
            Color.clear.preference(key: CardFrames.self, value: [id: proxy.frame(in: .named(CardFrames.space))])
          }
        }
    } header: {
      header
    } footer: {
      footer
    }
  }
}

extension CardSection where Header == EmptyView {
  init(@ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
    self.init(content: content, header: { EmptyView() }, footer: footer)
  }
}

extension CardSection where Footer == EmptyView {
  init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header) {
    self.init(content: content, header: header, footer: { EmptyView() })
  }
}

extension CardSection where Header == EmptyView, Footer == EmptyView {
  init(@ViewBuilder content: () -> Content) {
    self.init(content: content, header: { EmptyView() }, footer: { EmptyView() })
  }
}

extension CardSection where Header == Text, Footer == EmptyView {
  init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
    self.init(content: content, header: { Text(title) }, footer: { EmptyView() })
  }
}

extension View {
  /// Draws the cards behind a grouped form's `CardSection`s.
  func cardSections() -> some View { modifier(CardSections()) }
}

private struct CardFrames: PreferenceKey {
  static let space = "CardForm"
  static let defaultValue: [UUID: CGRect] = [:]

  static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
    value.merge(nextValue()) { $0.union($1) }
  }
}

private struct CardSections: ViewModifier {
  @Environment(\.colorScheme) private var colorScheme
  // The space macOS leaves around a grouped form's sections and rows.
  private static let margin: CGFloat = 20
  private static let rowPadding: CGFloat = 10.5

  func body(content: Content) -> some View {
    content
      .backgroundPreferenceValue(CardFrames.self) { frames in
        if colorScheme == .light {
          GeometryReader { proxy in
            ForEach(frames.sorted { $0.value.minY < $1.value.minY }, id: \.key) { _, frame in
              Color.clear
                .frame(width: max(proxy.size.width - Self.margin * 2, 0), height: frame.height + Self.rowPadding * 2)
                .card(cornerRadius: 12, darkOpacity: 0)
                .offset(x: Self.margin, y: frame.minY - Self.rowPadding)
            }
          }
          .allowsHitTesting(false)
          .accessibilityHidden(true)
        }
      }
      .coordinateSpace(.named(CardFrames.space))
  }
}
