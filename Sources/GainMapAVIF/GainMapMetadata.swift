import Foundation

// The gain-map metadata of an HDR AVIF (ISO 21496-1, the file's `tmap` item), read and corrected as
// bytes: no decoder, so it can check any file anywhere.
//
// Why it exists: `avifgainmaputil combine` works out an HDR headroom for the base image too, and for
// some photos it comes out a sliver over zero (about 0.0001) where an SDR base has none. Safari may
// then draw the file as its SDR base alone (README, "Findings"). The base this package encodes is
// always an SDR rendition, so its headroom is 0 by definition.

/// The HDR headroom an AVIF's gain-map metadata claims for its base image.
package struct BaseHeadroom: Equatable, Sendable {
  /// Where the fraction sits in the file: 32 bits of numerator, then 32 of denominator, big-endian.
  package let offset: Int
  package let numerator: Int
  package let denominator: Int
}

/// The base image's headroom; nil for a file without a gain map.
package func baseHeadroom(of avif: Data) throws -> BaseHeadroom? {
  try baseHeadroom(in: Bytes(bytes: [UInt8](avif)))
}

/// The same file with its base image's headroom at exactly zero (0/1), and not a byte else changed;
/// the file itself when it is so already.
package func withSDRBase(_ avif: Data) throws -> Data {
  guard let headroom = try baseHeadroom(of: avif), headroom.numerator != 0 else { return avif }
  var fixed = [UInt8](avif)
  fixed.replaceSubrange(headroom.offset..<headroom.offset + 8, with: [0, 0, 0, 0, 0, 0, 0, 1])
  return Data(fixed)
}

// MARK: - ISO-BMFF, as far as the gain map's metadata

/// Big-endian reads that throw where the file ends, never trap.
private struct Bytes {
  let bytes: [UInt8]

  var count: Int { bytes.count }

  func uint(_ at: Int, size: Int) throws -> Int {
    guard at >= 0, size >= 0, size <= 8, at <= bytes.count - size else {
      throw GainMapAVIFError("AVIF: the file ends inside a box")
    }
    let value = bytes[at..<at + size].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    guard let int = Int(exactly: value) else { throw GainMapAVIFError("AVIF: a field too large to read") }
    return int
  }

  func u8(_ at: Int) throws -> Int { try uint(at, size: 1) }
  func u16(_ at: Int) throws -> Int { try uint(at, size: 2) }
  func u32(_ at: Int) throws -> Int { try uint(at, size: 4) }

  func fourCC(_ at: Int) throws -> String {
    guard at >= 0, at <= bytes.count - 4 else { throw GainMapAVIFError("AVIF: the file ends inside a box") }
    return String(String.UnicodeScalarView(bytes[at..<at + 4].map { Unicode.Scalar($0) }))
  }
}

private struct Box {
  let type: String
  /// Of the box's payload, after its header.
  let start: Int
  let end: Int
}

/// The boxes that lie one after another in [from, to).
private func boxes(in file: Bytes, from: Int, to: Int) throws -> [Box] {
  var boxes: [Box] = []
  var at = from
  while at + 8 <= to {
    let size32 = try file.u32(at)
    let type = try file.fourCC(at + 4)
    let header = size32 == 1 ? 16 : 8
    // 1: the size follows as 64 bits. 0: the box runs to the end.
    let size = size32 == 1 ? try file.uint(at + 8, size: 8) : size32 == 0 ? to - at : size32
    guard size >= header, size <= to - at else {
      throw GainMapAVIFError("AVIF: box '\(type)' at \(at) does not fit its parent")
    }
    boxes.append(Box(type: type, start: at + header, end: at + size))
    at += size
  }
  return boxes
}

/// An unsigned field of 0, 4 or 8 bytes: the widths `iloc` declares for its own fields.
private func field(_ file: Bytes, at: Int, size: Int) throws -> Int {
  guard size == 0 || size == 4 || size == 8 else { throw GainMapAVIFError("AVIF: an iloc field of \(size) bytes") }
  return try file.uint(at, size: size)
}

/// The id of the file's `tmap` item, the gain map's metadata, if it has one.
private func tmapItem(in file: Bytes, iinf: Box) throws -> Int? {
  // A FullBox (version + flags, 4 bytes), then the entry count: 16 bits in version 0, else 32.
  let entries = iinf.start + 4 + (try file.u8(iinf.start) == 0 ? 2 : 4)
  for infe in try boxes(in: file, from: entries, to: iinf.end) {
    guard infe.type == "infe" else { continue }
    let version = try file.u8(infe.start)
    guard version >= 2 else { continue }
    // item_ID (16 bits in version 2, else 32), item_protection_index (16), item_type.
    let idSize = version == 2 ? 2 : 4
    guard try file.fourCC(infe.start + 4 + idSize + 2) == "tmap" else { continue }
    return try file.uint(infe.start + 4, size: idSize)
  }
  return nil
}

/// Where in the file the item's bytes start, by `iloc`.
private func itemStart(in file: Bytes, iloc: Box, item: Int) throws -> Int? {
  let version = try file.u8(iloc.start)
  let wide = version >= 2
  var at = iloc.start + 4
  let sizes = try file.u16(at)
  at += 2
  let offsetSize = sizes >> 12
  let lengthSize = (sizes >> 8) & 15
  let baseOffsetSize = (sizes >> 4) & 15
  let indexSize = version == 0 ? 0 : sizes & 15
  let count = try file.uint(at, size: wide ? 4 : 2)
  at += wide ? 4 : 2
  for _ in 0..<count {
    let id = try file.uint(at, size: wide ? 4 : 2)
    at += wide ? 4 : 2
    // construction_method. 0: an offset into the file, the only one libavif writes for it.
    let method = version == 0 ? 0 : try file.u16(at) & 15
    at += version == 0 ? 0 : 2
    at += 2  // data_reference_index
    let base = try field(file, at: at, size: baseOffsetSize)
    at += baseOffsetSize
    let extents = try file.u16(at)
    at += 2
    var first: Int?
    for _ in 0..<extents {
      at += indexSize
      if first == nil { first = base + (try field(file, at: at, size: offsetSize)) }
      at += offsetSize + lengthSize
    }
    guard id == item else { continue }
    guard method == 0, let first else {
      throw GainMapAVIFError("AVIF: the gain-map metadata is not at a file offset")
    }
    return first
  }
  return nil
}

private func baseHeadroom(in file: Bytes) throws -> BaseHeadroom? {
  guard let meta = try boxes(in: file, from: 0, to: file.count).first(where: { $0.type == "meta" }) else { return nil }
  let inMeta = try boxes(in: file, from: meta.start + 4, to: meta.end)
  guard let iinf = inMeta.first(where: { $0.type == "iinf" }),
    let iloc = inMeta.first(where: { $0.type == "iloc" }),
    let item = try tmapItem(in: file, iinf: iinf),
    let start = try itemStart(in: file, iloc: iloc, item: item)
  else { return nil }
  let version = try file.u8(start)
  guard version == 0 else { throw GainMapAVIFError("AVIF: gain-map metadata of version \(version)") }
  // version (8 bits), minimum_version (16), writer_version (16), flags (8), then base_hdr_headroom.
  let offset = start + 6
  return BaseHeadroom(offset: offset, numerator: try file.u32(offset), denominator: try file.u32(offset + 4))
}
