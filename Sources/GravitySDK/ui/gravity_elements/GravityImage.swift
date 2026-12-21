import SwiftUI

struct GravityImage: View {
    let element: Element
    let onClickCallback: (OnClickModel) -> Void
    var item: Item? = nil
    var fillsLoadingWidth = true

    private var style: Style {
        element.style
    }
    private var fit: GravityContentScale {
        style.fit ?? .crop
    }
    private var hasDeterminedWidth: Bool {
        style.size?.width != nil || style.layoutWidth == .matchParent
    }
    private var resolvedSrc: String? {
        if let item = item, let key = element.src {
            return item.values[key]
        }
        return element.src
    }
    private var url: URL? {
        guard let src = resolvedSrc, let url = EngagementTransport.url(src), let scheme = url.scheme?.lowercased(),
              !["http", "https"].contains(scheme) || url.host != nil
        else { return nil }
        return url
    }

    var body: some View {
        ZStack {
            if let url = url {
                AsyncUIImage(url: url, phaseContent: { uiImage, isLoading in
                    if let uiImage {
                        if style.size?.height != nil {
                            GravityScaledImageView(uiImage: uiImage, fit: fit)
                        } else if hasDeterminedWidth {
                            Image(uiImage: uiImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                        } else {
                            Image(uiImage: uiImage)
                        }
                    } else if isLoading {
                        GravityImageLoadingIndicator()
                            .allowsHitTesting(false)
                            .frame(maxWidth: min(36, style.size?.width ?? 36))
                            .frame(height: min(36, style.size?.height ?? 36))
                            .applyIf(fillsLoadingWidth) { $0.frame(maxWidth: .infinity) }
                    } else {
                        Color.clear.frame(maxWidth: fillsLoadingWidth ? .infinity : 0).frame(height: 0)
                    }
                }).id(url)
            }
        }
        .applyIf(style.size?.width != nil) {
            $0.frame(width: style.size!.width!)
        }
        .applyIf(style.size?.height != nil) {
            $0.frame(height: style.size!.height!)
        }
        .applyIf(style.layoutWidth == .matchParent) {
            $0.frame(maxWidth: .infinity)
        }
        .clipped()
        .applyIf(style.cornerRadius != nil) {
            $0.clipShape(
                RoundedRectangle(cornerRadius: style.cornerRadius!)
            )
        }
        .applyIf(style.margin != nil) {
            $0.padding(
                .init(
                    top: style.margin!.top,
                    leading: style.margin!.left,
                    bottom: style.margin!.bottom,
                    trailing: style.margin!.right
                )
            )
        }
        .applyIf(element.onClick != nil) {
            $0.onTapGesture {
                onClickCallback(element.onClick!)
            }
        }
    }
}
