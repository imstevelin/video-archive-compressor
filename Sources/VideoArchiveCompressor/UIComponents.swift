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

struct JobRow: View {
    @Binding var job: VideoJob
    let isLocked: Bool
    let onRetry: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Toggle("", isOn: $job.isSelected)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .disabled(isLocked || job.state != .ready)
                .opacity(job.state == .ready ? 1 : 0)
                .frame(width: 18)

            Image(systemName: stateIcon)
                .font(.body.weight(.medium))
                .foregroundStyle(stateColor)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 4) {
                Text(job.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)

                Text("\(job.sourceDisplayName)  ·  \(job.mediaRole.rawValue)  ·  \(job.dimensionsText)  ·  \(job.durationText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if job.state == .compressing || job.state == .paused {
                    ProgressView(value: job.progress)
                        .controlSize(.small)
                        .padding(.top, 2)
                } else if let message = job.message, !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(job.state == .failed ? .red : .secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 5) {
                Text(ByteFormatter.string(job.originalBytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                StatusPill(text: job.state.label, color: stateColor)
                if job.state == .failed || job.state == .cancelled {
                    Button("重試", action: onRetry)
                        .controlSize(.small)
                        .applyingGlassButtonStyle()
                        .disabled(isLocked)
                        .accessibilityLabel("重試 \(job.displayName)")
                }
            }
            .frame(minWidth: 82, alignment: .trailing)
        }
        .padding(.vertical, 6)
    }

    private var stateIcon: String {
        switch job.state {
        case .ready: return job.mediaRole.systemImage
        case .compressing: return "arrow.triangle.2.circlepath"
        case .paused: return "pause.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .skipped: return "forward.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled: return "stop.circle.fill"
        }
    }

    private var stateColor: Color {
        switch job.state {
        case .ready: return .secondary
        case .compressing: return .blue
        case .paused, .skipped: return .orange
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }
}

struct EmptyDropView: View {
    let isTargeted: Bool
    let sourceCount: Int
    let chooseFolders: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(
                isTargeted ? "放開以加入資料夾" : "加入影音專案",
                systemImage: isTargeted ? "arrow.down.circle.fill" : "film.stack"
            )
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
