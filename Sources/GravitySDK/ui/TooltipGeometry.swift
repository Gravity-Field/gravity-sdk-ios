import Foundation
import CoreGraphics

internal struct TooltipGeometry {
    let direction: TooltipDirection
    let rect: CGRect?
    let tip: CGPoint?
    let arrowWidth: CGFloat
    let arrowHeight: CGFloat
    let reason: String?
    var arrowDirection: TooltipDirection { direction.opposite }

    init(direction: TooltipDirection, rect: CGRect?, tip: CGPoint?, arrowWidth: CGFloat = 16, arrowHeight: CGFloat = 8, reason: String? = nil) {
        self.direction = direction; self.rect = rect; self.tip = tip
        self.arrowWidth = arrowWidth; self.arrowHeight = arrowHeight; self.reason = reason
    }

    static func space(_ anchor: CGRect, _ safe: CGRect, _ d: TooltipDirection) -> CGFloat {
        switch d { case .top: return anchor.minY - safe.minY; case .bottom: return safe.maxY - anchor.maxY
        case .left: return anchor.minX - safe.minX; case .right: return safe.maxX - anchor.maxX }
    }
    static func select(anchor: CGRect, safe: CGRect, preferred: CGSize, direction: TooltipDirection,
                       offset: CGFloat, allowFlip: Bool) -> TooltipDirection {
        guard allowFlip else { return direction }
        let extent = direction.vertical ? preferred.height : preferred.width
        if space(anchor, safe, direction) >= extent + offset { return direction }
        if space(anchor, safe, direction.opposite) >= extent + offset { return direction.opposite }
        return space(anchor, safe, direction.opposite) > space(anchor, safe, direction) ? direction.opposite : direction
    }
    // Legacy geometry/measurement below is retained only as byte-identical fixture oracles.
    // Production rendering uses TooltipDecisionGeometry.
    static func resolve(anchor: CGRect, safe: CGRect, size: CGSize, preferred: CGSize,
                        direction: TooltipDirection, alignment: TooltipAlignment = .center,
                        offset: CGFloat = 8, allowFlip: Bool = true, arrowAlignment: TooltipAlignment = .center,
                        arrowWidth: CGFloat = 16, arrowHeight: CGFloat = 8, radius: CGFloat = 8,
                        maxWidth: CGFloat = 280) -> Self {
        let a = anchor.intersection(safe)
        guard anchor.width > 0, anchor.height > 0, !a.isNull, a.width > 0, a.height > 0 else {
            return Self(direction: direction, rect: nil, tip: nil, reason: "anchor_not_visible")
        }
        let selected = select(anchor: a, safe: safe, preferred: preferred, direction: direction, offset: offset, allowFlip: allowFlip)
        let main = space(a, safe, selected) - offset
        let ext = max(0, arrowHeight - 1)
        guard main > 0 else { return Self(direction: selected, rect: nil, tip: nil, reason: "no_main_axis_space") }
        guard main - ext >= 24 else { return Self(direction: selected, rect: nil, tip: nil, reason: "body_main_axis_below_24") }
        let vertical = selected.vertical
        let w = min(size.width, safe.width, vertical ? maxWidth : min(main, maxWidth + ext))
        let h = min(size.height, safe.height, vertical ? main : safe.height)
        func cross(_ low: CGFloat, _ high: CGFloat, _ extent: CGFloat) -> CGFloat {
            switch alignment { case .start: return low; case .end: return high - extent; case .center: return (low + high - extent) / 2 }
        }
        var x = vertical ? cross(a.minX, a.maxX, w) : selected == .right ? a.maxX + offset : a.minX - offset - w
        var y = vertical ? (selected == .bottom ? a.maxY + offset : a.minY - offset - h) : cross(a.minY, a.maxY, h)
        x = min(max(x, safe.minX), max(safe.minX, safe.maxX - w))
        y = min(max(y, safe.minY), max(safe.minY, safe.maxY - h))
        let extent = vertical ? w : h, low = radius + arrowWidth, high = extent - radius - arrowWidth
        let target = vertical ? a.midX - x : a.midY - y
        let along = low > high ? extent / 2 : arrowAlignment == .start ? low : arrowAlignment == .end ? high : min(max(target, low), high)
        let tip = vertical ? CGPoint(x: along, y: selected == .bottom ? 0 : h) : CGPoint(x: selected == .right ? 0 : w, y: along)
        return Self(direction: selected, rect: CGRect(x: x, y: y, width: w, height: h), tip: tip, arrowWidth: arrowWidth, arrowHeight: arrowHeight)
    }

    static func initialBodyLimit(safe: CGSize, settings: TooltipSettings) -> CGSize {
        let ext = max(0, settings.arrowHeight - 1)
        return CGSize(width: min(settings.config.maxWidth, safe.width - (settings.direction.vertical ? 0 : ext)),
                      height: safe.height - (settings.direction.vertical ? ext : 0))
    }

    struct BodyMeasurement {
        let limit: CGSize
        let naturalSize: CGSize
        let bodySize: CGSize
        let outerSize: CGSize
        var scrollsVertically: Bool { naturalSize.height > bodySize.height }
    }

    struct Measurement {
        let geometry: TooltipGeometry
        let bodySize: CGSize
        let bodyLimits: [CGSize]
        let sideSelectionCount: Int
        var sideReconsideredAfterSecondMeasure: Bool { sideSelectionCount > 1 }
    }

    static func initialMeasurement(safe: CGSize, settings: TooltipSettings, body: (CGSize) -> CGSize) -> BodyMeasurement {
        let limit = initialBodyLimit(safe: safe, settings: settings)
        let natural = body(limit)
        let size = CGSize(width: min(natural.width, limit.width), height: min(natural.height, limit.height))
        let ext = max(0, settings.arrowHeight - 1)
        return BodyMeasurement(limit: limit, naturalSize: natural, bodySize: size,
            outerSize: CGSize(width: size.width + (settings.direction.vertical ? 0 : ext), height: size.height + (settings.direction.vertical ? ext : 0)))
    }

    /// Measures the body twice at most, without revisiting the chosen side.
    static func measure(anchor: CGRect, safe: CGRect, settings: TooltipSettings,
                        body: (CGSize) -> CGSize) -> (TooltipGeometry, CGSize) {
        let result = measureDetailed(anchor: anchor, safe: safe, settings: settings, body: body)
        return (result.geometry, result.bodySize)
    }

    static func measureDetailed(anchor: CGRect, safe: CGRect, settings: TooltipSettings,
                                body: (CGSize) -> CGSize) -> Measurement {
        let visible = anchor.intersection(safe)
        guard anchor.width > 0, anchor.height > 0, !visible.isNull, visible.width > 0, visible.height > 0 else {
            return Measurement(geometry: Self(direction: settings.direction, rect: nil, tip: nil, reason: "anchor_not_visible"),
                bodySize: .zero, bodyLimits: [], sideSelectionCount: 0)
        }
        let ext = max(0, settings.arrowHeight - 1)
        let initialLimit = initialBodyLimit(safe: safe.size, settings: settings)
        guard initialLimit.width > 0, initialLimit.height > 0 else {
            return Measurement(geometry: Self(direction: settings.direction, rect: nil, tip: nil, reason: "no_main_axis_space"),
                bodySize: .zero, bodyLimits: [], sideSelectionCount: 0)
        }
        let initial = initialMeasurement(safe: safe.size, settings: settings, body: body)
        var limits = [initial.limit]
        var measured = initial.bodySize
        var selections = 0
        func chooseSide() -> TooltipDirection {
            selections += 1
            return select(anchor: visible, safe: safe, preferred: initial.outerSize, direction: settings.direction,
                          offset: settings.offset, allowFlip: settings.allowFlip)
        }
        let selected = chooseSide()
        let main = space(visible, safe, selected) - settings.offset - ext
        var limit = initial.limit
        if selected.vertical { limit.height = min(limit.height, max(0, main)) }
        else { limit.width = min(limit.width, max(0, main)) }
        if !selected.vertical && measured.width > limit.width {
            limits.append(limit)
            measured = body(limit)
        }
        measured.width = min(measured.width, limit.width); measured.height = min(measured.height, limit.height)
        let size = CGSize(width: measured.width + (selected.vertical ? 0 : ext), height: measured.height + (selected.vertical ? ext : 0))
        let geometry = resolve(anchor: anchor, safe: safe, size: size, preferred: size, direction: selected,
            alignment: settings.alignment, offset: settings.offset, allowFlip: false,
            arrowAlignment: settings.arrowAlignment, arrowWidth: settings.arrowWidth, arrowHeight: settings.arrowHeight,
            radius: settings.radius, maxWidth: settings.config.maxWidth)
        return Measurement(geometry: geometry, bodySize: measured, bodyLimits: limits, sideSelectionCount: selections)
    }
}
