import Foundation
import ImageIO

/// What a photo's EXIF says of when and where it was taken. For the caller's own records: nothing
/// this package encodes carries any of it.
package struct PhotoMetadata: Encodable, Equatable, Sendable {
  /// EXIF DateTimeOriginal as written, "yyyy:MM:dd HH:mm:ss" in the camera's local time.
  package let date: String?
  /// Signed degrees, the N/S and E/W references applied.
  package let latitude: Double?
  package let longitude: Double?

  private enum CodingKeys: String, CodingKey {
    case date
    case latitude = "lat"
    case longitude = "lon"
  }

  // Every key always, null included: a reader can tell "none" from "not asked".
  package func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(date, forKey: .date)
    try container.encode(latitude, forKey: .latitude)
    try container.encode(longitude, forKey: .longitude)
  }
}

package func photoMetadata(of source: URL) throws -> PhotoMetadata {
  guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil) else {
    throw GainMapAVIFError("cannot read \(source.path)")
  }
  let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [String: Any] ?? [:]
  let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
  let gps = properties[kCGImagePropertyGPSDictionary as String] as? [String: Any]
  func signed(_ key: CFString, ref: CFString, negative: String) -> Double? {
    (gps?[key as String] as? Double).map { gps?[ref as String] as? String == negative ? -$0 : $0 }
  }
  return PhotoMetadata(
    date: exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String,
    latitude: signed(kCGImagePropertyGPSLatitude, ref: kCGImagePropertyGPSLatitudeRef, negative: "S"),
    longitude: signed(kCGImagePropertyGPSLongitude, ref: kCGImagePropertyGPSLongitudeRef, negative: "W"))
}
