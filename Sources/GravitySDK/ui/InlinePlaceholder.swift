import SwiftUI

extension GravityInlineView {
    public convenience init(selector: String, placeholderId: String?, rules: [RtRule]? = nil) {
        self.init(selector: selector, rules: rules)
        self.placeholderId = placeholderId
    }
}

extension GravityInlineSwiftUIView {
    public init(selector: String, pageContext: PageContext, placeholderId: String?, rules: [RtRule]? = nil) {
        self.init(selector: selector, pageContext: pageContext, rules: rules)
        self.placeholderId = placeholderId
    }

    public init<Loader: View>(selector: String, pageContext: PageContext, placeholderId: String?,
                             rules: [RtRule]? = nil, @ViewBuilder loader: () -> Loader) {
        self.init(selector: selector, pageContext: pageContext, rules: rules, loader: loader)
        self.placeholderId = placeholderId
    }
}
