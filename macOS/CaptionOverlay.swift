import AppKit
import SwiftUI

/// Floating, non-activating caption window. It never takes focus from the meeting app,
/// follows the user across Spaces and over full-screen apps, and can be dragged anywhere.
final class CaptionOverlayPanel: NSPanel {
    static let width: CGFloat = 640
    static let minHeight: CGFloat = 56
    static let maxHeight: CGFloat = 220
    private static let autosaveName = "TokDownCaptionOverlay"

    init(model: LiveCaptionModel) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false

        let root = CaptionOverlayView(model: model) { [weak self] height in
            self?.fitHeight(height)
        }
        let hostingView = NSHostingView(rootView: root)
        // The panel sizes itself from the reported caption height; the hosting view must not
        // impose its own min/max constraints on the window.
        hostingView.sizingOptions = []
        contentView = hostingView

        if !setFrameUsingName(Self.autosaveName) {
            placeAtDefaultPosition()
        }
        setFrameAutosaveName(Self.autosaveName)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// `.none` asks capture APIs to leave the window out. Recent macOS versions do not
    /// honor it for every capture path (ScreenCaptureKit-based sharing may still show it),
    /// so this is best effort, not a guarantee.
    func applySharing(hiddenFromScreenShare: Bool) {
        sharingType = hiddenFromScreenShare ? .none : .readOnly
    }

    /// Bottom-center of the main screen's visible area.
    private func placeAtDefaultPosition() {
        guard let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        let size = frame.size
        setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 80))
    }

    /// Grows or shrinks with the captions while keeping the bottom edge fixed.
    private func fitHeight(_ contentHeight: CGFloat) {
        let height = min(max(contentHeight, Self.minHeight), Self.maxHeight).rounded()
        guard abs(frame.height - height) >= 1 else { return }
        var newFrame = frame
        newFrame.size.height = height
        setFrame(newFrame, display: true)
        invalidateShadow()
    }
}

private struct CaptionOverlayView: View {
    let model: LiveCaptionModel
    let onHeightChange: (CGFloat) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Bold warm accent for the user's own lines; "Them" stays primary white.
    private static let meColor = Color(red: 1.0, green: 0.62, blue: 0.10)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.lines.isEmpty {
                Text("Listening…")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.lines) { line in
                    row(line)
                        .transition(
                            reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8))
                        )
                }
            }
        }
        .font(.system(size: 17, weight: .medium))
        .lineLimit(3)
        .truncationMode(.head)
        .frame(width: CaptionOverlayPanel.width - 40, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.black.opacity(0.35))
                }
        }
        .fixedSize(horizontal: false, vertical: true)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: model.lines)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func row(_ line: CaptionLine) -> some View {
        // With one source there is no one to tell apart, so every line stays white.
        let isMe = model.showsSpeakers && line.speaker == TranscriptLine.me
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if model.showsSpeakers {
                Text(line.speaker.uppercased())
                    .font(.system(size: 10, weight: .heavy))
                    .tracking(0.6)
                    .foregroundStyle(isMe ? Self.meColor : Color.white.opacity(0.6))
                    .frame(width: 40, alignment: .leading)
            }
            Text(line.text)
                .fontWeight(isMe ? .bold : .medium)
                .foregroundStyle(isMe ? Self.meColor : Color.white)
                .opacity(line.isFinal ? 1 : 0.6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
