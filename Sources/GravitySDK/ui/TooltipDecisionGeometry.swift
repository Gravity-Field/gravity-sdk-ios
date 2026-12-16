import CoreGraphics

/// Owner decisions D1–D3, D10 and D12. Legacy fixture geometry remains unchanged.
internal enum TooltipDecisionGeometry {
    static func measure(anchor: CGRect, safe: CGRect, settings: TooltipSettings, rtl: Bool,
                        side: TooltipDirection? = nil, heightLimitAtChoice: CGFloat? = nil,
                        body: (CGSize) -> CGSize) -> (TooltipGeometry, CGSize) {
        let bounds = safe.insetBy(dx: 16, dy: 16)
        let width = min(settings.config.maxWidth, bounds.width)
        guard width > 0, bounds.height > 0, anchor.width > 0, anchor.height > 0 else {
            return (TooltipGeometry(direction: settings.direction, rect: nil, tip: nil, reason: "anchor_not_visible"), .zero)
        }
        let arrow = settings.arrowHeight
        let offset = settings.offset
        let full = body(CGSize(width: width, height: bounds.height))
        let selected = side ?? TooltipGeometry.select(anchor: anchor, safe: bounds,
            preferred: CGSize(width: width + arrow, height: full.height + arrow),
            direction: settings.direction, offset: offset, allowFlip: settings.allowFlip)
        let available = max(0, TooltipGeometry.space(anchor, bounds, selected) - offset - arrow)
        let bodyWidth = selected.vertical ? width : min(width, available)
        guard bodyWidth > 0, side != nil || available > 0 else {
            return (TooltipGeometry(direction: selected, rect: nil, tip: nil, reason: "no_main_axis_space"), .zero)
        }
        let natural = selected.vertical || bodyWidth == width ? full : body(CGSize(width: bodyWidth, height: bounds.height))
        let currentLimit = heightLimit(anchor: anchor, safe: safe, settings: settings, side: selected)
        let retainedLimit = side != nil && selected.vertical
            ? max(currentLimit, heightLimitAtChoice ?? currentLimit) : currentLimit
        let bodyHeight = min(natural.height, retainedLimit)
        guard bodyHeight > 0 else {
            return (TooltipGeometry(direction: selected, rect: nil, tip: nil, reason: "empty_body"), .zero)
        }
        return place(anchor: anchor, safe: safe, settings: settings, rtl: rtl,
            side: selected, bodySize: CGSize(width: bodyWidth, height: bodyHeight), clampMainAxis: side == nil)
    }

    /// D3 viewport capacity recorded at side choice, independent of the content's current height.
    static func heightLimit(anchor: CGRect, safe: CGRect, settings: TooltipSettings,
                            side: TooltipDirection) -> CGFloat {
        let bounds = safe.insetBy(dx: 16, dy: 16)
        return side.vertical
            ? max(0, TooltipGeometry.space(anchor, bounds, side) - settings.offset - settings.arrowHeight)
            : bounds.height
    }

    /// D4 follows the anchor on the chosen side with the freshly measured content size.
    private static func place(anchor: CGRect, safe: CGRect, settings: TooltipSettings, rtl: Bool,
                      side selected: TooltipDirection, bodySize: CGSize,
                      clampMainAxis: Bool = false) -> (TooltipGeometry, CGSize) {
        let bounds = safe.insetBy(dx: 16, dy: 16)
        let bodyWidth = bodySize.width, bodyHeight = bodySize.height
        let offset = settings.offset, arrow = settings.arrowHeight
        let alignment: TooltipAlignment = rtl ? (settings.alignment == .start ? .end : settings.alignment == .end ? .start : .center) : settings.alignment
        func aligned(_ low: CGFloat, _ high: CGFloat, _ extent: CGFloat) -> CGFloat {
            switch alignment {
            case .start: return low
            case .end: return high - extent
            case .center: return (low + high - extent) / 2
            }
        }
        var x = selected.vertical ? aligned(anchor.minX, anchor.maxX, bodyWidth) : selected == .right ? anchor.maxX + offset + arrow : anchor.minX - offset - arrow - bodyWidth
        var y = selected.vertical ? (selected == .bottom ? anchor.maxY + offset + arrow : anchor.minY - offset - arrow - bodyHeight) : aligned(anchor.minY, anchor.maxY, bodyHeight)
        if selected.vertical || clampMainAxis {
            x = min(max(x, bounds.minX), bounds.maxX - bodyWidth)
        }
        if !selected.vertical || clampMainAxis {
            y = min(max(y, bounds.minY), bounds.maxY - bodyHeight)
        }
        let extent = selected.vertical ? bodyWidth : bodyHeight
        let inset = settings.radius + settings.arrowWidth / 2
        let target = selected.vertical ? anchor.midX - x : anchor.midY - y
        let along = inset * 2 > extent ? extent / 2 : min(max(target, inset), extent - inset)
        let outer: CGRect
        let tip: CGPoint
        switch selected {
        case .bottom:
            outer = CGRect(x: x, y: y - arrow, width: bodyWidth, height: bodyHeight + arrow)
            tip = CGPoint(x: along, y: 0)
        case .top:
            outer = CGRect(x: x, y: y, width: bodyWidth, height: bodyHeight + arrow)
            tip = CGPoint(x: along, y: outer.height)
        case .right:
            outer = CGRect(x: x - arrow, y: y, width: bodyWidth + arrow, height: bodyHeight)
            tip = CGPoint(x: 0, y: along)
        case .left:
            outer = CGRect(x: x, y: y, width: bodyWidth + arrow, height: bodyHeight)
            tip = CGPoint(x: outer.width, y: along)
        }
        return (TooltipGeometry(direction: selected, rect: outer, tip: tip,
            arrowWidth: settings.arrowWidth, arrowHeight: arrow), CGSize(width: bodyWidth, height: bodyHeight))
    }
}
