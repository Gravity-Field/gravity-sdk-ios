import SwiftUI

internal struct GravityDragHandle: View {
    let handle: DragHandle
    var maximumSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

    var body: some View {
        // Bound chrome independently so even extreme server values leave room for content.
        let width = min(handle.width, maximumSize.width)
        let height = min(handle.height, maximumSize.height)
        let top = min(handle.margin.top, max(0, maximumSize.height - height))
        let bottom = min(handle.margin.bottom, max(0, maximumSize.height - height - top))
        let left = min(handle.margin.left, max(0, maximumSize.width - width))
        let right = min(handle.margin.right, max(0, maximumSize.width - width - left))
        RoundedRectangle(cornerRadius: handle.cornerRadius)
            .fill(handle.color)
            .frame(width: width, height: height)
            .padding(EdgeInsets(top: top, leading: left, bottom: bottom, trailing: right))
            .accessibilityHidden(true)
    }
}
