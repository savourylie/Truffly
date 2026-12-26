import AppKit
import DigUpKit
import SwiftUI

struct SearchFilterBar: View {
    @Binding var query: String
    @State private var dates = false
    @State private var sizes = false

    var body: some View {
        let chips = FilterQuery(query).chips
        HStack(spacing: 6) {
            Menu("Kind") {
                ForEach(["Screenshot", "Image", "PDF", "Document", "Audio", "Video", "Code"], id: \.self) { kind in
                    Button(kind) { add("kind:" + kind.lowercased()) }
                }
            }
            .fixedSize()
            Button("Modified") { dates.toggle() }
                .popover(isPresented: $dates) { DateBounds(add: add) }
            Button("Size") { sizes.toggle() }
                .popover(isPresented: $sizes) { SizeBound(add: add) }
            Menu("Folder") {
                Button("Include Folder…") { chooseFolder(excluding: false) }
                Button("Exclude Folder…") { chooseFolder(excluding: true) }
            }
            .fixedSize()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(chips.indices, id: \.self) { index in
                        let chip = chips[index]
                        Button {
                            let current = FilterQuery(query)
                            guard current.chips == chips else { return }
                            query = current.removing(index)
                        } label: {
                            HStack(spacing: 4) {
                                Text(verbatim: chip).lineLimit(1).truncationMode(.middle).frame(maxWidth: 190)
                                Image(systemName: "xmark.circle.fill")
                            }
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.13), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(chip)")
                        .help("Remove \(chip)")
                    }
                }
            }
            .frame(height: 26)
        }
        .controlSize(.small)
        .font(.callout)
    }

    private func add(_ token: String) {
        query = FilterQuery(query).adding(token)
    }

    private func chooseFolder(excluding: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = excluding ? "Exclude" : "Include"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        add(FilterQuery.folder(url.path, excluding: excluding))
    }
}

private struct DateBounds: View {
    let add: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var from = Date()
    @State private var until = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
    @State private var lower = true
    @State private var upper = false

    var body: some View {
        VStack(alignment: .trailing) {
            HStack {
                Toggle("On or after", isOn: $lower)
                Spacer()
                DatePicker("Start", selection: $from, displayedComponents: .date).labelsHidden().disabled(!lower)
            }
            HStack {
                Toggle("Before", isOn: $upper)
                Spacer()
                DatePicker("End", selection: $until, displayedComponents: .date).labelsHidden().disabled(!upper)
            }
            Button("Add Dates") {
                var tokens: [String] = []
                if lower { tokens.append("after:" + day(from)) }
                if upper { tokens.append("before:" + day(until)) }
                add(tokens.joined(separator: " "))
                dismiss()
            }
            .disabled((!lower && !upper) || (lower && upper && day(from) >= day(until)))
        }
        .padding().frame(width: 280)
    }

    private func day(_ date: Date) -> String {
        let calendar = Calendar.current
        return String(format: "%04d-%02d-%02d", calendar.component(.year, from: date),
                      calendar.component(.month, from: date), calendar.component(.day, from: date))
    }
}

private struct SizeBound: View {
    let add: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var comparison = ">="
    @State private var amount = ""
    @State private var unit = "MB"

    var body: some View {
        let token = "size:" + comparison + amount + unit.lowercased()
        HStack {
            Picker("Comparison", selection: $comparison) {
                ForEach([">=", ">", "=", "<", "<="], id: \.self) { Text($0) }
            }.labelsHidden().fixedSize()
            TextField("Amount", text: $amount).frame(width: 85)
            Picker("Unit", selection: $unit) {
                ForEach(["B", "KB", "MB", "GB", "TB"], id: \.self) { Text($0) }
            }.labelsHidden().fixedSize()
            Button("Add") {
                add(token)
                dismiss()
            }
            .disabled(!amount.allSatisfy { $0.isNumber || $0 == "." } || SearchFilter.parse(token).filter.isEmpty)
        }.padding()
    }
}
