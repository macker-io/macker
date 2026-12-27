import SwiftUI

/// Shared two-line resource row geometry: ~28 pt leading icon, truncating title/subtitle, optional trailing.
struct ResourceListRow<Icon: View, Trailing: View>: View {
    let icon: Icon
    let title: Text
    let subtitle: String
    let trailing: Trailing

    init(
        icon: Icon,
        title: Text,
        subtitle: String,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                title
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailing
                .layoutPriority(1)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

func resourceRowIconButton(
    _ systemImage: String, help: String, label: String, enabled: Bool, action: @escaping () -> Void
) -> some View {
    Button(action: action) {
        Image(systemName: systemImage)
            .font(.system(size: 15, weight: .semibold))
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .disabled(!enabled)
    // Keep disabled icons visibly dim even when selection changes the row's foreground.
    .opacity(enabled ? 1 : 0.35)
    .help(help)
    .accessibilityLabel(label)
}
