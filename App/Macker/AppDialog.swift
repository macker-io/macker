import SwiftUI

private let dialogInset: CGFloat = 22

/// Shared layout for Macker-owned sheets. File pickers stay native AppKit panels.
struct AppDialog<Content: View>: View {
    enum Tone {
        case standard, destructive, error

        var color: Color {
            switch self {
            case .standard: .accentColor
            case .destructive: .red
            case .error: .orange
            }
        }
    }

    let title: String
    let symbol: String
    let primaryTitle: String
    var message: String? = nil
    var tone: Tone = .standard
    var showsCancel = true
    var canConfirm = true
    var onConfirm: () -> Void = {}
    @ViewBuilder var content: () -> Content

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: symbol)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(tone.color)
                        .frame(width: 40, height: 40)
                        .background(tone.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.title3.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        if let message {
                            Text(message)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, dialogInset)
                content()
            }
            .padding(.vertical, dialogInset)

            Divider()
            HStack(spacing: 8) {
                Spacer()
                if showsCancel {
                    Button("Cancel", role: .cancel) { dismiss() }
                        .buttonStyle(.bordered)
                        .keyboardShortcut(.cancelAction)
                }
                Group {
                    if tone == .destructive {
                        Button(primaryTitle, role: .destructive, action: confirm)
                    } else {
                        Button(primaryTitle, action: confirm)
                            .keyboardShortcut(.defaultAction)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(tone == .destructive ? tone.color : Color.accentColor)
                .disabled(!canConfirm)
            }
            .controlSize(.regular)
            .padding(.horizontal, dialogInset)
            .padding(.vertical, 12)
        }
        .frame(width: 440)
        .onExitCommand { dismiss() }
    }

    private func confirm() {
        guard canConfirm else { return }
        onConfirm()
        dismiss()
    }
}

/// Short forms size to their rows; longer forms scroll without moving the sheet's actions.
struct AppDialogForm<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            fields.padding(.horizontal, dialogInset)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView { fields }
                .contentMargins(.horizontal, dialogInset, for: .scrollContent)
                .contentMargins(.trailing, 4, for: .scrollIndicators)
        }
        .frame(maxHeight: 380)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AppDialogSection<Rows: View>: View {
    var title: String? = nil
    @ViewBuilder var rows: () -> Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let title {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, 12)
            }
            VStack(spacing: 0) {
                Group(subviews: rows()) { subviews in
                    ForEach(subviews) { row in
                        row
                        if row.id != subviews.last?.id {
                            Divider().padding(.horizontal, 12)
                        }
                    }
                }
            }
            .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

struct AppDialogField<Field: View>: View {
    let title: String
    var detail: String? = nil
    var detailIsWarning = false
    @ViewBuilder var field: () -> Field

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.medium))
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(detailIsWarning ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            field()
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 220, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(minHeight: 36)
    }
}

/// Match the grouped inspector's menu picker inside a custom dialog row.
struct AppDialogPicker<Selection: Hashable, Options: View>: View {
    let title: String
    let selectedTitle: String
    @Binding var selection: Selection
    @ViewBuilder var options: () -> Options
    @State private var hovering = false

    var body: some View {
        Menu {
            Picker(title, selection: $selection, content: options)
                .pickerStyle(.inline)
                .labelsHidden()
        } label: {
            HStack(spacing: 12) {
                Text(verbatim: selectedTitle)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 10, height: 20)
                    .background {
                        if !hovering {
                            Circle().fill(.primary.opacity(0.08)).frame(width: 20, height: 20)
                        }
                    }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 2)
            .background(hovering ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityValue(selectedTitle)
    }
}

extension View {
    func appErrorDialog(_ title: String, message: Binding<String?>) -> some View {
        sheet(isPresented: Binding(
            get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } }
        )) {
            AppDialog(
                title: title, symbol: "exclamationmark.triangle", primaryTitle: "OK",
                message: message.wrappedValue, tone: .error, showsCancel: false
            ) { EmptyView() }
        }
    }
}
