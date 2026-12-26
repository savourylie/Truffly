import AppKit
import SwiftUI
import PDFKit

// Render the production view offscreen. No folder prompts, network or Accessibility grants.
_ = NSApplication.shared
for (ready, denied) in [(false, 0), (false, 1), (true, 0), (true, 2)] {
    let view = FirstSearch(status: "Indexing 50%", modelReady: ready, deniedCount: denied,
                           recover: {}, search: { _ in })
    let renderer = ImageRenderer(content: view.frame(width: 584).padding())
    let data = NSMutableData()
    renderer.render { size, draw in
        var box = CGRect(origin: .zero, size: size)
        let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        context.beginPDFPage(nil)
        draw(context)
        context.endPDFPage()
        context.closePDF()
    }
    let text = PDFDocument(data: data as Data)?.string ?? ""
    precondition(text.contains("Indexing 50%"))
    precondition(text.contains("Open Privacy Settings") == (denied > 0))
    if denied > 0 { precondition(text.contains("Folders without access: \(denied)")) }
    let expected = ready ? ["Describe a file", "flight receipt", "whiteboard notes", "rental agreement"]
                         : ["Search by filename now", "receipt", "Screenshot", "report"]
    for phrase in expected { precondition(text.contains(phrase), "Missing \(phrase) in \(text)") }
    print("Passed first search with model ready = \(ready), denied folders = \(denied)")
}
