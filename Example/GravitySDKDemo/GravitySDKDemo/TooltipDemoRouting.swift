import GravitySDK

/// The SDK has no public proxy getter. Keep the example's route at its call site.
enum TooltipDemoRouting {
    private(set) static var proxyURL: String?

    static func setProxy(_ url: String?) {
        proxyURL = url
        GravitySDK.instance.setOptions(options: nil, contentSettings: nil, proxyUrl: url)
    }
}
