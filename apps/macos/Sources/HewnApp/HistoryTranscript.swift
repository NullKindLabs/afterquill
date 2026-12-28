import SwiftUI

struct HistoryTranscript: View {
    let text: String
    let expanded: Bool
    let expand: () -> Void

    var body: some View {
        Group {
            if expanded {
                Text(verbatim: text)
                    .lineLimit(nil)
                    .textSelection(.enabled)
            } else {
                // A selectable, line-limited Text can draw the entire transcript on
                // focus while SwiftUI still reserves just two lines for the row.
                Button(action: expand) {
                    Text(verbatim: text)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .textSelection(.disabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .clipped()
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Read full transcript")
            }
        }
        .font(.system(size: 13.5))
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .clipped()
    }
}
