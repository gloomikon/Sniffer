import AppKit
import SwiftUI

/// Two panes with a thin draggable divider. Fills all the space it gets (unlike `VSplitView`/`HSplitView`,
/// whose ideal sizes leave islands of content in big windows). The split is a fraction, saved by the caller.
struct ResizableSplit<First: View, Second: View>: View {
    enum Axis { case horizontal, vertical }

    let axis: Axis
    @Binding var fraction: Double
    var minFirst: CGFloat = 120
    var minSecond: CGFloat = 120
    @ViewBuilder var first: First
    @ViewBuilder var second: Second

    @State private var dragStart: Double?
    /// The fraction while dragging; written to the binding (UserDefaults, the parent view) only when the drag ends.
    @State private var live: Double?

    var body: some View {
        GeometryReader { proxy in
            let total = axis == .vertical ? proxy.size.height : proxy.size.width
            let firstSize = clampedFirst(total)
            if axis == .vertical {
                VStack(spacing: 0) {
                    first.frame(maxWidth: .infinity).frame(height: firstSize)
                    divider(total: total).zIndex(1)
                    second.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                HStack(spacing: 0) {
                    first.frame(maxHeight: .infinity).frame(width: firstSize)
                    divider(total: total).zIndex(1)
                    second.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func clampedFirst(_ total: CGFloat) -> CGFloat {
        let available = max(total - 1, 0)
        let wanted = available * (live ?? fraction)
        let upper = max(available - minSecond, minFirst)
        return min(max(wanted, min(minFirst, available)), min(upper, available)).rounded()
    }

    private func divider(total: CGFloat) -> some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: axis == .horizontal ? 1 : nil, height: axis == .vertical ? 1 : nil)
            .overlay {
                // A wider invisible grab area.
                Color.clear
                    .frame(width: axis == .horizontal ? 7 : nil, height: axis == .vertical ? 7 : nil)
                    .contentShape(Rectangle())
                    .pointerStyle(axis == .vertical ? .rowResize : .columnResize)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = dragStart ?? fraction
                                dragStart = start
                                let delta = axis == .vertical ? value.translation.height : value.translation.width
                                guard total > 1 else { return }
                                live = min(max(start + delta / total, 0.05), 0.95)
                            }
                            .onEnded { _ in
                                if let live { fraction = live }
                                live = nil
                                dragStart = nil
                            }
                    )
            }
            .accessibilityHidden(true)
    }
}
