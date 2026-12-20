import SwiftUI
import os

struct GravityElements: View {
    let content: CampaignContent
    let campaign: Campaign
    let onClickCallback: (OnClickModel) -> Void
    var item: Item? = nil
    @Environment(\.gravityFormOpening) private var opening
    @State private var spacerHeight: CGFloat = 0

    var body: some View {
        Group {
            if let opening {
                ObserveForm(session: opening.session) {
                    render(content.variables?.elements ?? [], state: opening.session.state, canSubmit: opening.session.canSubmit(content.variables?.elements ?? []))
                        .animation(.easeInOut(duration: 0.25), value: opening.session.state)
                }
            } else {
                render(content.variables?.elements ?? [], state: nil, canSubmit: false)
            }
        }
        .onAppear {
            if opening == nil && (content.variables?.elements ?? []).contains(where: { $0.formInput != nil || $0.onClick?.action == .submitForm }) {
                GravityLogger.i(prefix: "Form", "Form controls require modal, bottom-sheet or full-screen delivery")
            }
        }
    }
    private func render(_ elements: [Element], state: [String: JSONValue]?, canSubmit: Bool) -> some View {
        let visible = elements.indices.filter { isVisible(elements[$0], state) }
        let shares = SpacerShares(visible.map { elements[$0] })
        return ForEach(elements.indices, id: \.self) { index in
            let element = elements[index]
            elementBody(element, visible: state, canSubmit: canSubmit)
                .offset(y: shares.offset(at: visible.filter { $0 < index }.count, height: spacerHeight))
        }
    }
    private func isVisible(_ element: Element, _ state: [String: JSONValue]?) -> Bool {
        state.map({ element.visibleWhen?.evaluate($0) ?? true }) ?? true
    }
    @ViewBuilder private func elementBody(_ element: Element, visible state: [String: JSONValue]?, canSubmit: Bool) -> some View {
        if isVisible(element, state) {
            Group {
            switch element.type {
            case .image:
                GravityImage(element: element, onClickCallback: onClickCallback, item: item)
            case .text:
                GravityText(element: element, onClickCallback: onClickCallback, item: item)
            case .webview:
                GravityWebview(element: element)
            case .button:
                GravityButton(
                    element: element,
                    onClickCallback: onClickCallback,
                    item: item,
                    enabled: element.onClick?.action != .submitForm || canSubmit
                )
            case .spacer:
                GravitySpacer(element: element, height: $spacerHeight)
            case .productsContainer:
                // A container without products takes no space, margin and padding included.
                if let slots = content.products?.slots, !slots.isEmpty {
                    switch element.style.productContainerType ?? .row {
                    case .row:
                        ProductsRow(
                            element: element,
                            slots: slots,
                            content: content,
                            campaign: campaign
                        )
                    case .grid:
                        ProductsGrid(
                            element: element,
                            slots: slots,
                            content: content,
                            campaign: campaign
                        )
                    }
                }
            case .itemsContainer:
                if let items = content.items {
                    ItemsRow(
                        element: element,
                        items: items,
                        onClickCallback: onClickCallback
                    )
                } else {
                    EmptyView()
                }
            case .textInput:
                if let opening, let input = element.formInput {
                    GravityFormTextInput(element: element, input: input, session: opening.session)
                }
            case .optionSelect:
                if let opening, let input = element.formInput {
                    GravityFormRating(element: element, input: input, session: opening.session, submit: onClickCallback)
                }
            case .unknown:
                EmptyView()
            }
            }
            .transition(element.type == .button ? .identity : .opacity.combined(with: .move(edge: .top)))
            .transaction { if element.type == .button { $0.animation = nil } }
        }
    }
}

struct GravityElementsInCard: View {
    let elements: [Element]
    let onClickCallback: (OnClickModel) -> Void
    let item: Item
    @State private var spacerHeight: CGFloat = 0

    init(elements: [Element], onClickCallback: @escaping (OnClickModel) -> Void, item: Item) {
        self.elements = elements
        self.item = item
        self.onClickCallback = { action in onClickCallback(action.copyWith(itemId: item.id)) }
    }

    var body: some View {
        let shares = SpacerShares(elements)
        ForEach(elements.indices, id: \.self) { index in
            let element = elements[index]

            Group {
            switch element.type {
            case .image:
                GravityImage(element: element, onClickCallback: onClickCallback, item: item)
            case .text:
                GravityText(element: element, onClickCallback: onClickCallback, item: item)
            case .button:
                GravityButton(
                    element: element,
                    onClickCallback: onClickCallback,
                    item: item,
                    enabled: element.onClick?.action != .submitForm
                )
            case .webview:
                GravityWebview(element: element)
            case .spacer:
                GravitySpacer(element: element, height: $spacerHeight)
            default:
                EmptyView()
            }
            }
            .offset(y: shares.offset(at: index, height: spacerHeight))
        }
    }
}
