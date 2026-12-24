import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit

/// Full detail inspector sheet for a tool execution (arguments, output, error code, offloaded log).
struct ToolExecutionDetailSheet: View {
    let entry: ToolExecutionDisplayItem
    let onOpenOffload: (String) -> Void
    var onOpenLiveBrowser: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var copiedOutput = false

    private var presentation: ToolExecutionPresentation {
        ToolExecutionPresentation.make(for: entry)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Header status strip (Liquid Glass tile aligned with transcript tool capsules)
                    HStack(spacing: 10) {
                        Image(systemName: presentation.iconName)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(entry.isError ? .red : presentation.swiftUITint)
                            .frame(width: 32, height: 32)
                            .background(
                                (entry.isError ? Color.red : presentation.swiftUITint).opacity(0.14),
                                in: Circle()
                            )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.toolName)
                                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                            HStack(spacing: 8) {
                                switch entry.state {
                                case .queued:
                                    Text(String(localized: "Queued…"))
                                        .foregroundStyle(.secondary)
                                case .running:
                                    Text(String(localized: "Running…"))
                                        .foregroundStyle(.blue)
                                case .completed(let result):
                                    Text(result.isError ? String(localized: "Failed") : String(localized: "Completed"))
                                        .foregroundStyle(result.isError ? .red : .green)
                                }
                                if let duration = entry.result?.durationMilliseconds {
                                    Text("· \(duration) ms")
                                        .foregroundStyle(.secondary)
                                }
                                if let code = entry.result?.errorCode, !code.isEmpty {
                                    Text("· \(code)")
                                        .foregroundStyle(.red)
                                }
                            }
                            .font(.caption)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .modifier(
                        LiquidGlassTileModifier(
                            cornerRadius: 16,
                            tint: entry.isError ? Color.red.opacity(0.10) : nil
                        )
                    )

                    // Arguments
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Arguments")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Copy") {
                                UIPasteboard.general.string = entry.argumentsJSON
                            }
                            .font(.caption)
                        }
                        ScrollView(.horizontal, showsIndicators: true) {
                            Text(prettyJSON(entry.argumentsJSON))
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                        .background(ChatTheme.codeBlockFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(ChatTheme.toolCapsuleBorder, lineWidth: 0.6)
                        )
                    }

                    // Output
                    if let result = entry.result {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(result.isError ? String(localized: "Error Output") : String(localized: "Output"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(result.isError ? Color.red : Color.secondary)
                                Spacer()
                                Button(copiedOutput ? String(localized: "Copied") : String(localized: "Copy")) {
                                    UIPasteboard.general.string = result.output
                                    copiedOutput = true
                                    Task {
                                        try? await Task.sleep(for: .seconds(1.5))
                                        copiedOutput = false
                                    }
                                }
                                .font(.caption)
                            }
                            ScrollView(.horizontal, showsIndicators: true) {
                                Text(result.output.isEmpty ? String(localized: "(empty output)") : result.output)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(result.output.isEmpty ? Color.secondary : Color.primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            }
                            .background(ChatTheme.codeBlockFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(
                                        result.isError ? Color.red.opacity(0.35) : ChatTheme.toolCapsuleBorder,
                                        lineWidth: 0.6
                                    )
                            )
                        }

                        LiquidGlassGroupContainer(spacing: 10) {
                            VStack(spacing: 10) {
                                if entry.toolName == BuiltInWebToolName.browserUse, let onOpenLiveBrowser {
                                    Button {
                                        dismiss()
                                        onOpenLiveBrowser()
                                    } label: {
                                        HStack(spacing: 7) {
                                            Image(systemName: "safari")
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(Color.accentColor)
                                            Text("Open Live Browser")
                                                .font(.system(size: 15, weight: .semibold))
                                                .foregroundStyle(ChatTheme.primaryText)
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.horizontal, 10)
                                    }
                                    .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
                                }

                                if let offloadPath = result.offloadedPath {
                                    let filename = URL(fileURLWithPath: offloadPath).lastPathComponent
                                    Button {
                                        dismiss()
                                        onOpenOffload(offloadPath)
                                    } label: {
                                        HStack(spacing: 7) {
                                            Image(systemName: "doc.text.magnifyingglass")
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(ChatTheme.secondaryText)
                                            Text("Open Full Offloaded Log (\(filename))")
                                                .font(.system(size: 14.5, weight: .medium))
                                                .foregroundStyle(ChatTheme.primaryText)
                                                .lineLimit(1)
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.horizontal, 10)
                                    }
                                    .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle(presentation.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func prettyJSON(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: pretty, encoding: .utf8) else {
            return raw
        }
        return str
    }
}
