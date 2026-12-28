import SwiftUI

// Measure the actual SwiftUI content with a constrained text column, without
// reading user history, opening a window or touching the clipboard.
let long = String(repeating: "A long transcript with enough words to wrap. ", count: 24)
for width: CGFloat in [200, 460, 650] {
    func height(_ text: String, expanded: Bool) -> CGFloat {
        let host = NSHostingView(rootView: HistoryTranscript(text: text, expanded: expanded, expand: {})
            .frame(width: width, alignment: .leading))
        return host.fittingSize.height
    }
    let twoLines = height("First\nSecond", expanded: false)
    precondition(twoLines > height("First", expanded: false))
    for text in [long, long + "\n\n" + long, String(repeating: "a", count: 600)] {
        let preview = height(text, expanded: false)
        precondition(abs(preview - twoLines) < 1, "Preview exceeded two lines at width \\(width)")
        let full = height(text, expanded: true)
        precondition(full > twoLines * 2, "Reading must reserve height for all lines")
        precondition(height(text, expanded: false) == preview)
    }
}
print("History transcript layout passed at three widths")

// Reuse the same host to catch stale row heights after expansion or collapse.
@MainActor func rows(expanded: Bool) -> some View {
    VStack(alignment: .leading) {
        HistoryTranscript(text: long, expanded: expanded, expand: {})
        Text("Source and time")
        Divider()
        Text("Next transcript")
    }.frame(width: 360)
}
let rowsHost = NSHostingView(rootView: rows(expanded: false))
let collapsedHeight = rowsHost.fittingSize.height
rowsHost.rootView = rows(expanded: true)
precondition(rowsHost.fittingSize.height > collapsedHeight + 100)
rowsHost.rootView = rows(expanded: false)
precondition(rowsHost.fittingSize.height == collapsedHeight)
print("History row expansion and collapse passed")
