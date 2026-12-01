// Work kept between renders. A streaming reply changes a dozen times a
// second, and rows are rebuilt each time they scroll back into view: parsing
// Markdown, highlighting code and decoding photos again every time is what
// makes the thread stutter.
import ImageIO
import SwiftUI
import UIKit

// Parsed blocks, inline Markdown and highlighted code, keyed by their source.
@MainActor
enum RenderCache {
  private final class Box<T> {
    let value: T
    init(_ value: T) { self.value = value }
  }

  private static let store: NSCache<NSString, AnyObject> = {
    let c = NSCache<NSString, AnyObject>()
    c.countLimit = 3000
    return c
  }()

  static func value<T>(_ key: String, make: () -> T) -> T {
    if let hit = store.object(forKey: key as NSString) as? Box<T> { return hit.value }
    let value = make()
    store.setObject(Box(value), forKey: key as NSString)
    return value
  }
}

// Images from the server, downsampled to the size they're drawn at and kept
// in memory, so a row scrolling back in shows its photo at once.
@MainActor
final class ImageStore {
  static let shared = ImageStore()

  // Pixel sizes the thread asks for: thumbnails in a message, full width in a step.
  static let thumbnail = 300
  static let full = 2000

  private let cache: NSCache<NSString, UIImage> = {
    let c = NSCache<NSString, UIImage>()
    c.totalCostLimit = 80 * 1024 * 1024
    return c
  }()
  private var loading: [String: Task<UIImage?, Never>] = [:]

  func cached(_ url: URL, maxPixel: Int) -> UIImage? {
    cache.object(forKey: key(url, maxPixel) as NSString)
  }

  // For an image just sent: what the user picked is already here, so the
  // message doesn't wait on a download to show it.
  func put(_ image: UIImage, for url: URL, maxPixel: Int) {
    let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    cache.setObject(image, forKey: key(url, maxPixel) as NSString, cost: cost)
  }

  func load(_ url: URL, maxPixel: Int) async -> UIImage? {
    let k = key(url, maxPixel)
    if let hit = cache.object(forKey: k as NSString) { return hit }
    if let running = loading[k] { return await running.value }
    let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
      guard let (data, response) = try? await URLSession.shared.data(from: url),
            (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
      return Thumbnail.make(data, maxPixel: maxPixel)
    }
    loading[k] = task
    let image = await task.value
    loading[k] = nil
    if let image { put(image, for: url, maxPixel: maxPixel) }
    return image
  }

  private func key(_ url: URL, _ maxPixel: Int) -> String { "\(maxPixel) \(url.absoluteString)" }
}

enum Thumbnail {
  // Decodes straight to the size needed, off the main thread, turned upright.
  nonisolated static func make(_ data: Data, maxPixel: Int) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixel,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return UIImage(cgImage: image)
  }
}

struct RemoteImage: View {
  let url: URL
  var maxPixel = ImageStore.thumbnail
  var mode: ContentMode = .fill

  @State private var image: UIImage?
  @State private var failed = false

  var body: some View {
    Group {
      if let image = image ?? ImageStore.shared.cached(url, maxPixel: maxPixel) {
        Image(uiImage: image)
          .resizable()
          .aspectRatio(contentMode: mode)
      } else if failed {
        Image(systemName: "photo").foregroundStyle(Color.text3)
      } else {
        // Fitted images have no height until they load: hold some room.
        Rectangle().fill(Color.fillGray).frame(height: mode == .fit ? 180 : nil)
      }
    }
    .task(id: url) {
      guard ImageStore.shared.cached(url, maxPixel: maxPixel) == nil else { return }
      if let loaded = await ImageStore.shared.load(url, maxPixel: maxPixel) {
        image = loaded
      } else {
        failed = true
      }
    }
  }
}
