import SwiftUI

extension View {
    @ViewBuilder
    func applyingGlassButtonStyle() -> some View {
        if #available(macOS 26.0, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    func applyingProminentGlassButtonStyle() -> some View {
        if #available(macOS 26.0, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent)
        }
    }
}

struct PageHeading: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.title2.weight(.semibold))
            Text(subtitle)
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsSummaryRow: View {
    let title: String
    let value: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: systemImage)
                .foregroundStyle(.tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }
}

struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.11), in: Capsule())
    }
}

struct EmptyDropView: View {
    let isTargeted: Bool
    let sourceCount: Int
    let chooseFolders: () -> Void

    var body: some View {
        ContentUnavailableView {
            VStack(spacing: 14) {
                Image(systemName: isTargeted ? "arrow.down.circle.fill" : "film.stack")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                    .overlay(alignment: .topTrailing) {
                        if sourceCount > 0 {
                            Text("\(sourceCount)")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .frame(minWidth: 24, minHeight: 24)
                                .background(Color.accentColor, in: Capsule())
                                .overlay(Capsule().stroke(Color(nsColor: .controlBackgroundColor), lineWidth: 2))
                                .offset(x: 12, y: -9)
                                .accessibilityLabel("已加入 \(sourceCount) 個來源")
                        }
                    }
                Text(isTargeted ? "放開以加入資料夾" : (sourceCount > 0 ? "繼續加入來源" : "加入封存專案"))
                    .font(.title2.weight(.semibold))
            }
        } description: {
            Text(sourceCount == 0
                 ? "將一個或多個專案資料夾拖到這裡，或從 Finder 選取。"
                 : "已加入 \(sourceCount) 個來源。可繼續加入，完成後開始掃描。")
        } actions: {
            Button("選擇資料夾…", systemImage: "folder.badge.plus", action: chooseFolders)
                .applyingProminentGlassButtonStyle()
                .controlSize(.large)
        }
        .frame(maxWidth: .infinity, minHeight: 270)
        .contentShape(.rect)
        .background(
            isTargeted ? Color.accentColor.opacity(0.08) : Color.clear,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    isTargeted ? Color.accentColor : Color.secondary.opacity(0.28),
                    style: StrokeStyle(lineWidth: isTargeted ? 2 : 1, dash: [7, 6])
                )
        }
        .animation(.easeOut(duration: 0.16), value: isTargeted)
    }
}
