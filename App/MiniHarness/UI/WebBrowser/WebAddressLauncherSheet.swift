import SwiftUI

/// Compact native sheet for entering a web URL before opening the destination in `SFSafariViewController`.
struct WebAddressLauncherSheet: View {
    let onOpenURL: (URL) -> Void
    let onCancel: () -> Void

    @State private var inputText: String = ""
    @State private var validationError: String?
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "globe")
                            .foregroundStyle(.secondary)

                        TextField(
                            String(localized: "Enter URL"),
                            text: $inputText
                        )
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($isFieldFocused)
                        .onSubmit {
                            submitAddress()
                        }
                        .onChange(of: inputText) { _, _ in
                            if validationError != nil {
                                validationError = nil
                            }
                        }

                        if !inputText.isEmpty {
                            Button {
                                inputText = ""
                                validationError = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(String(localized: "Clear"))
                        }
                    }
                } footer: {
                    if let validationError {
                        Text(validationError)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(String(localized: "Open URL"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) {
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Open")) {
                        submitAddress()
                    }
                    .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                isFieldFocused = true
            }
        }
    }

    private func submitAddress() {
        switch WebAddressParser.parse(inputText) {
        case .url(let url):
            validationError = nil
            onOpenURL(url)
        case .invalid(let reason):
            validationError = reason
        }
    }
}
