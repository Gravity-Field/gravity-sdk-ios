import SwiftUI

/// Splits the free height between spacers by `style.weight`.
///
/// A stack gives every spacer the same height. Elements are moved from there to
/// where the weights put them, so the layout itself stays untouched.
struct SpacerShares {
    private let weights: [CGFloat]
    private let isEven: Bool

    /// `elements` are the visible ones, in display order.
    init(_ elements: [Element]) {
        weights = elements.map(Self.weight)
        let spacers = weights.filter { $0 > 0 }
        isEven = spacers.allSatisfy { $0 == spacers.first }
    }

    /// The spacer weight, 1 by default; 0 for other elements and invalid weights.
    static func weight(_ element: Element) -> CGFloat {
        guard element.type == .spacer else { return 0 }
        let weight = CGFloat(element.style.weight ?? 1)
        return weight.isFinite && weight > 0 ? weight : 0
    }

    /// How far to move the element at `index` when every spacer got `height`.
    func offset(at index: Int, height: CGFloat) -> CGFloat {
        guard !isEven, height > 0 else { return 0 }
        let above = weights[..<index].filter { $0 > 0 }
        let all = weights.filter { $0 > 0 }
        let free = height * CGFloat(all.count)
        return free * above.reduce(0, +) / all.reduce(0, +) - height * CGFloat(above.count)
    }
}

struct GravitySpacer: View {
    let element: Element
    @Binding var height: CGFloat

    var body: some View {
        if SpacerShares.weight(element) > 0 {
            Spacer()
                .frame(minHeight: 0, maxHeight: .infinity)
                // Not redundant: a stack puts its default gaps around a spacer framed twice.
                .applyIf(element.style.weight != nil) {
                    $0.frame(maxHeight: .infinity)
                }
                .background(
                    GeometryReader { geometry in
                        Color.clear
                            .onAppear { height = geometry.size.height }
                            .onChange(of: geometry.size.height) { height = $0 }
                    }
                )
        }
    }
}
