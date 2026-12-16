import Foundation

public struct FrameUI: Decodable {
    public let arrow: TooltipArrow?
    public let container: Container
    public let close: Close?

    public init(container: Container, close: Close? = nil) {
        self.arrow = nil
        self.container = container
        self.close = close
    }
    private enum CodingKeys: String, CodingKey { case container, close, arrow }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        arrow = try? values.decode(TooltipArrow.self, forKey: .arrow)
        container = try values.decode(Container.self, forKey: .container)
        close = try values.decodeIfPresent(Close.self, forKey: .close)
    }
}
