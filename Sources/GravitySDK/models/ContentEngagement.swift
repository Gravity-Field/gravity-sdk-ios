import Foundation

public class ContentEngagement {
    public let content: CampaignContent
    public let campaign: Campaign
    
    public init(content: CampaignContent, campaign: Campaign) {
        self.content = content
        self.campaign = campaign
    }
}

public class ContentImpressionEngagement: ContentEngagement {
    public override init(content: CampaignContent, campaign: Campaign) {
        super.init(content: content, campaign: campaign)
    }
}

public class ContentVisibleImpressionEngagement: ContentEngagement {
    public override init(content: CampaignContent, campaign: Campaign) {
        super.init(content: content, campaign: campaign)
    }
}

public class ContentCloseEngagement: ContentEngagement {
    public override init(content: CampaignContent, campaign: Campaign) {
        super.init(content: content, campaign: campaign)
    }
}

/// A click on content the app renders itself. Sends the URLs of the content's `click` event, or
/// nothing when the server sent no such event. Do not send it for content rendered by the SDK:
/// its buttons already track their actions, so the click would be counted twice.
public class ContentClickEngagement: ContentEngagement {
    public override init(content: CampaignContent, campaign: Campaign) {
        super.init(content: content, campaign: campaign)
    }
}
