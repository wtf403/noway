import SwiftUI
import WidgetKit

struct ParallaxMemoryWidget: Widget {
    let kind = "ParallaxMemoryWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: MemoryTimelineProvider()) { entry in
            MemoryWidgetView(entry: entry)
        }
        .configurationDisplayName("Top Memories")
        .description("Series and Highlights, Photos and Special Moments from your previous years.")
        .supportedFamilies([.systemSmall])
        .contentMarginsDisabled()
    }
}
