import SwiftUI

/// Explanatory text (section footers, notes) that wraps. On the Mac a long
/// single-line Text keeps its full one-line width, which made the whole
/// settings column wider than the window and cut off both edges.
struct WrappingText: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
