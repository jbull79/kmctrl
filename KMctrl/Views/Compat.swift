import SwiftUI

/// macOS 12 stand-ins for the SwiftUI pieces that arrived in 13.
extension View {
    /// The grouped Settings form on 13+; 12's own form style otherwise.
    @ViewBuilder func groupedForm() -> some View {
        if #available(macOS 13, *) { formStyle(.grouped) } else { self }
    }
}

/// `LabeledContent` on 13+; a label and its value side by side on 12.
struct Labeled<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        if #available(macOS 13, *) {
            LabeledContent(title, content: content)
        } else {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                Spacer()
                content()
            }
        }
    }
}
