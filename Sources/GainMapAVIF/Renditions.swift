import CoreImage
import Foundation
import ImageIO

/// What a source turned out to be: a photo with a gain map, or a plain one.
package enum DynamicRange: String, Sendable {
  case hdr, sdr
}

/// A square cut from the upright image: its centre as fractions of the width and height from the
/// top-left, and its side as a fraction of the short edge.
package struct SquareCrop: Equatable, Sendable {
  package let centerX: Double
  package let centerY: Double
  package let side: Double

  /// From "cx,cy,side", each in (0, 1].
  package init?(_ text: String) {
    let parts = text.split(separator: ",", omittingEmptySubsequences: false).map { Double($0) }
    guard parts.count == 3, let cx = parts[0], let cy = parts[1], let side = parts[2],
      [cx, cy, side].allSatisfy({ $0 > 0 && $0 <= 1 })
    else { return nil }
    self.centerX = cx
    self.centerY = cy
    self.side = side
  }
}

/// Where the rendition of one width waits for the encoder.
package struct RenditionFiles {
  let directory: URL

  /// SDR rendition, Display P3, 16-bit: a wide-gamut base for 10-bit AVIF without banding in skies.
  func base(_ width: Int) -> URL { directory.appending(path: "base-\(width).png") }
  /// HDR rendition (gain map applied), BT.2100 PQ, 16-bit.
  func alternate(_ width: Int) -> URL { directory.appending(path: "alt-\(width).png") }
}

/// Renders `source` at each width into `directory`: an SDR PNG for every width, and beside it an HDR
/// one when the source carries a gain map. Metadata is stripped (a phone's EXIF carries GPS) and the
/// orientation baked in. The crop is cut before scaling, identically for both renditions.
package func renderRenditions(
  of source: URL,
  into directory: URL,
  widths: [Int],
  crop: SquareCrop? = nil
) throws -> DynamicRange {
  guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil) else {
    throw GainMapAVIFError("cannot read \(source.path)")
  }
  guard let largest = widths.max() else { throw GainMapAVIFError("no widths given") }

  // Either gain-map flavour makes the photo HDR-renderable: ISO 21496-1 (iOS 18+) or Apple's 2020
  // one. CoreImage's expandToHDR reads both.
  let hasGainMap = [kCGImageAuxiliaryDataTypeISOGainMap, kCGImageAuxiliaryDataTypeHDRGainMap]
    .contains { CGImageSourceCopyAuxiliaryDataInfoAtIndex(imageSource, 0, $0) != nil }

  func load(hdr: Bool) throws -> CIImage {
    var options: [CIImageOption: Any] = [.applyOrientationProperty: true]
    if hdr { options[.expandToHDR] = true }
    guard let image = CIImage(contentsOf: source, options: options) else {
      throw GainMapAVIFError("cannot decode \(source.path)")
    }
    return image
  }

  // In CoreImage's bottom-left space; the translate re-zeroes the origin so the scale below sees a
  // plain image.
  func cropped(_ image: CIImage) throws -> CIImage {
    guard let crop else { return image }
    let extent = image.extent
    let side = (crop.side * min(extent.width, extent.height)).rounded()
    let left = (crop.centerX * extent.width - side / 2).rounded()
    let top = (crop.centerY * extent.height - side / 2).rounded()
    guard left >= 0, top >= 0, left + side <= extent.width, top + side <= extent.height else {
      throw GainMapAVIFError("the crop leaves the image")
    }
    let rect = CGRect(x: extent.minX + left, y: extent.maxY - top - side, width: side, height: side)
    return image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
  }

  let sdr = try cropped(load(hdr: false))
  let sourceWidth = Int(sdr.extent.width.rounded())
  guard sourceWidth >= largest else {
    throw GainMapAVIFError("image width \(sourceWidth)px is smaller than the largest target \(largest)px")
  }
  let hdr = hasGainMap ? try cropped(load(hdr: true)) : nil

  let context = CIContext()
  guard let displayP3 = CGColorSpace(name: CGColorSpace.displayP3),
    let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
  else { throw GainMapAVIFError("no color space") }
  let files = RenditionFiles(directory: directory)

  for width in widths {
    // srcset descriptors are widths: scale by width, never the long edge. The target height is
    // rounded so a fractional top edge never feathers alpha.
    let scaleX = Double(width) / sdr.extent.width
    let scaleY = (sdr.extent.height * scaleX).rounded() / sdr.extent.height
    func rendition(_ image: CIImage) -> CIImage {
      image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY), highQualityDownsample: true)
        .settingProperties([:])  // EXIF, GPS and XMP never ship
    }
    do {
      try context.writePNGRepresentation(
        of: rendition(sdr), to: files.base(width), format: .RGBA16, colorSpace: displayP3)
      if let hdr {
        try context.writePNGRepresentation(
          of: rendition(hdr), to: files.alternate(width), format: .RGBA16, colorSpace: pq)
      }
    } catch {
      throw GainMapAVIFError("cannot render width \(width): \(error.localizedDescription)")
    }
  }
  return hasGainMap ? .hdr : .sdr
}
