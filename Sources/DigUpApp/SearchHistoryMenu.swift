import SwiftUI
import DigUpKit

struct SearchHistoryMenu: View {
    @Bindable var controller: SearchPanelController

    var body: some View {
        let history = controller.history
        let query = controller.query.trimmingCharacters(in: .whitespacesAndNewlines)
        Menu {
            Toggle("Private Mode", isOn: Binding(
                get: { controller.history.isPrivate },
                set: { enabled in
                    if !enabled { controller.query = "" }
                    controller.history.isPrivate = enabled
                }
            ))
            if history.isPrivate {
                Text("History and new pins are paused")
            } else {
                Button(history.queries.contains(query) ? "Unpin Search" : "Pin Search") {
                    controller.history.toggleQuery(query)
                }.disabled(query.isEmpty)
                if let path = controller.selectedRow?.url.path {
                    Button(history.paths.contains(path) ? "Unpin Selected File" : "Pin Selected File") {
                        controller.history.toggleFile(path)
                    }
                }
            }
            if !history.queries.isEmpty {
                Section("Pinned Searches") {
                    ForEach(history.queries, id: \.self) { raw in
                        Menu(raw) {
                            Button("Search") { controller.query = raw }
                            Button("Unpin") { controller.history.toggleQuery(raw) }
                        }
                    }
                }
            }
            if !history.paths.isEmpty {
                Section("Pinned Files") {
                    ForEach(history.paths, id: \.self) { path in
                        Menu((path as NSString).lastPathComponent) {
                            Text(verbatim: path)
                            Button("Open") { controller.openPin(path) }
                            Button("Unpin") { controller.history.toggleFile(path) }
                        }
                    }
                }
            }
            Section("Recent Searches") {
                if !history.isPrivate {
                    ForEach(history.recent, id: \.self) { raw in
                        Button(raw) { controller.query = raw }
                    }
                }
                Button("Clear History") { controller.history.clear() }.disabled(history.recent.isEmpty)
            }
        } label: {
            Image(systemName: history.isPrivate ? "eye.slash.fill" : "clock.arrow.circlepath")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Search history and pins")
        .help(history.isPrivate ? "Private Mode is on" : "Search history and pins")
    }
}
