import SwiftUI

struct RenameSheet: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey?
    let validate: (String) throws -> String
    let rename: (String) async throws -> Void

    private let originalName: String
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var name: String
    @State private var selection: TextSelection?
    @State private var saving = false
    @State private var saveError: String?

    init(
        title: LocalizedStringKey, name: String, message: LocalizedStringKey? = nil,
        validate: @escaping (String) throws -> String, rename: @escaping (String) async throws -> Void
    ) {
        self.title = title
        self.message = message
        self.validate = validate
        self.rename = rename
        originalName = name
        _name = State(initialValue: name)
        _selection = State(initialValue: TextSelection(range: name.startIndex..<name.endIndex))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.bold())
            if let message { Text(message).foregroundStyle(.secondary) }
            TextField("Name", text: $name, selection: $selection)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .disabled(saving)
                .onChange(of: name) { saveError = nil }
            if let error = saveError ?? validationError {
                Text(error).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Rename") { Task { await submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(proposedName == nil || proposedName == originalName)
            }
            .disabled(saving)
        }
        .padding(24)
        .frame(width: 360)
        .defaultFocus($nameFocused, true)
        .interactiveDismissDisabled(saving)
    }

    private var proposedName: String? { try? validate(name) }

    private var validationError: String? {
        guard name != originalName else { return nil }
        do {
            _ = try validate(name)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func submit() async {
        guard !saving, let proposedName, proposedName != originalName else { return }
        saving = true
        defer { saving = false }
        do {
            try await rename(proposedName)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
