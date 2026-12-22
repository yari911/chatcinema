import Foundation
import TVServices

/// Fixed, bundled artwork only. This extension does not share the app's
/// Telegram session, cache, Keychain, or network services.
final class ContentProvider: TVTopShelfContentProvider {
    override func loadTopShelfContent(
        completionHandler: @escaping ((any TVTopShelfContent)?) -> Void
    ) {
        guard let imageURL = Bundle.main.url(forResource: "EarthTopShelf", withExtension: "png"),
              imageURL.isFileURL,
              FileManager.default.fileExists(atPath: imageURL.path),
              let homeURL = URL(string: "chatcinema://home") else {
            // Retain the existing static brand asset as the system fallback.
            completionHandler(nil)
            return
        }

        let item = TVTopShelfCarouselItem(identifier: "chatcinema-fixed-doll-v1")
        item.title = "ChatCinema"
        // The same local bundled PNG supplies both screen scales.
        item.setImageURL(imageURL, for: .screenScale1x)
        item.setImageURL(imageURL, for: .screenScale2x)
        item.displayAction = TVTopShelfAction(url: homeURL)
        // There is no movie/trailer here: do not attach a play action or video.
        completionHandler(TVTopShelfCarouselContent(style: .actions, items: [item]))
    }
}
