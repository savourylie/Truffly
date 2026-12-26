import SwiftUI

/// Examples use filename fragments until semantic search is available.
struct FirstSearch: View {
    let status: String
    let modelReady: Bool
    let deniedCount: Int
    let recover: () -> Void
    let search: (String) -> Void

    var examples: [String] {
        modelReady ? ["flight receipt", "whiteboard notes", "rental agreement"] : ["receipt", "Screenshot", "report"]
    }

    var body: some View {
        VStack(spacing: 12) {
            Text(status)
                .font(.headline)
                .accessibilityIdentifier("onboarding.indexStatus")
            if deniedCount > 0 {
                Text("Folders without access: \(deniedCount). Allow Truffly in Files and Folders, then reopen Truffly.")
                Button("Open Privacy Settings…", action: recover)
            }
            Text(modelReady
                 ? "Describe a file or search by name. More results appear as indexing continues."
                 : "Search by filename now. Search by meaning needs the model and indexed content.")
                .foregroundStyle(.secondary)
            HStack {
                ForEach(examples, id: \.self) { example in
                    Button(example) { search(example) }
                        .accessibilityLabel("Search for \(example)")
                }
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
}
