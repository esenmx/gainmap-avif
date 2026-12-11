import Foundation
import Testing

@testable import GainMapAVIF

// A file small enough to read here: the boxes `baseHeadroom` walks, and nothing of an image.
private func u16(_ n: Int) -> [UInt8] { [UInt8(n >> 8 & 255), UInt8(n & 255)] }
private func u32(_ n: Int) -> [UInt8] { u16(n >> 16 & 0xffff) + u16(n & 0xffff) }
private func u64(_ n: Int) -> [UInt8] { u32((n >> 32) & 0xffff_ffff) + u32(n & 0xffff_ffff) }
private func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }
private func box(_ type: String, _ payload: [UInt8], size64: Bool = false, toEOF: Bool = false) -> [UInt8] {
  if toEOF { return u32(0) + ascii(type) + payload }
  if size64 { return u32(1) + ascii(type) + u64(16 + payload.count) + payload }
  return u32(8 + payload.count) + ascii(type) + payload
}
private func fullBox(_ type: String, version: UInt8, _ payload: [UInt8]) -> [UInt8] {
  box(type, [version, 0, 0, 0] + payload)
}
private func infe(_ id: Int, _ type: String, version: UInt8 = 2) -> [UInt8] {
  let idBytes = version == 2 ? u16(id) : u32(id)
  return fullBox("infe", version: version, idBytes + u16(0) + ascii(type) + [0])
}

/// Version, minimum_version, writer_version, flags; base headroom; alternate headroom (2/1).
private func tmap(_ numerator: Int, _ denominator: Int, version: UInt8 = 0) -> [UInt8] {
  [version, 0, 0, 0, 0, 0x80] + u32(numerator) + u32(denominator) + u32(2) + u32(1)
}

func avif(
  _ items: [String],
  numerator: Int = 0,
  denominator: Int = 1,
  version: UInt8 = 0,
  iinfVersion: UInt8 = 0,
  infeVersion: UInt8 = 2,
  ilocVersion: UInt8 = 0,
  offsetSize: Int = 4,
  lengthSize: Int = 4,
  baseOffsetSize: Int = 0,
  indexSize: Int = 0,
  constructionMethod: Int = 0,
  extents: Int = 1,
  baseOffset: Int = 0,
  prependLegacyInfe: Bool = false,
  box64: Bool = false,
  mdatToEOF: Bool = false
) -> Data {
  let ftyp = box("ftyp", ascii("avif") + u32(0) + ascii("avif"), size64: box64)
  let legacyInfe = prependLegacyInfe ? fullBox("infe", version: 1, u16(99) + u16(0) + ascii("tmap")) : []
  let entryCount = iinfVersion == 0 ? u16(items.count + (prependLegacyInfe ? 1 : 0)) : u32(items.count + (prependLegacyInfe ? 1 : 0))
  let iinf = fullBox(
    "iinf", version: iinfVersion,
    entryCount + legacyInfe + items.enumerated().flatMap { infe($0.offset + 1, $0.element, version: infeVersion) })
  let payload = tmap(numerator, denominator, version: version)
  func packed(_ n: Int, size: Int) -> [UInt8] {
    switch size {
    case 0: []
    case 4: u32(n)
    case 8: u64(n)
    default: [UInt8](repeating: 0, count: size)
    }
  }
  func iloc(_ at: Int) -> [UInt8] {
    let wide = ilocVersion >= 2
    let sizeBytes = [UInt8((offsetSize << 4) | lengthSize), UInt8((baseOffsetSize << 4) | indexSize)]
    let countBytes = wide ? u32(items.count) : u16(items.count)
    let itemEntries = items.indices.flatMap { idx in
      let idBytes = wide ? u32(idx + 1) : u16(idx + 1)
      let methodBytes = ilocVersion == 0 ? [] : u16(constructionMethod)
      let extentBytes = (0..<extents).flatMap { ext in
        let idxField = ilocVersion == 0 ? [] : packed(ext, size: indexSize)
        return idxField + packed(ext == 0 ? at - baseOffset : 0, size: offsetSize) + packed(payload.count, size: lengthSize)
      }
      return idBytes + methodBytes + u16(0) + packed(baseOffset, size: baseOffsetSize) + u16(extents) + extentBytes
    }
    return fullBox("iloc", version: ilocVersion, sizeBytes + countBytes + itemEntries)
  }
  func meta(_ at: Int) -> [UInt8] { fullBox("meta", version: 0, iinf + iloc(at)) }
  let mdatHeader = (box64 && !mdatToEOF) ? 16 : 8
  let mdatAt = ftyp.count + meta(0).count + mdatHeader
  return Data(ftyp + meta(mdatAt) + box("mdat", payload, size64: box64, toEOF: mdatToEOF))
}

let hdr = ["av01", "tmap", "av01"]

@Suite struct BaseHeadroomTests {
  @Test func readsTheFractionOutOfTheGainMapsMetadata() throws {
    let headroom = try #require(try baseHeadroom(of: avif(hdr, numerator: 221_069, denominator: 1_618_986_580)))
    #expect(headroom.numerator == 221_069)
    #expect(headroom.denominator == 1_618_986_580)
  }

  @Test func isNilForAFileWithoutAGainMap() throws {
    #expect(try baseHeadroom(of: avif(["av01"])) == nil)
    #expect(try baseHeadroom(of: Data()) == nil)
  }

  @Test func readsADataSliceByItsOwnIndices() throws {
    let file = avif(hdr, numerator: 7, denominator: 9)
    let slice = (Data([1, 2, 3]) + file).dropFirst(3)
    #expect(try baseHeadroom(of: slice) == baseHeadroom(of: file))
  }

  @Test func refusesMetadataOfAVersionItDoesNotKnow() {
    #expect(throws: GainMapAVIFError("AVIF: gain-map metadata of version 1")) {
      try baseHeadroom(of: avif(hdr, version: 1))
    }
  }

  // A cut-off download, a half-written file: an error to report, never a crash.
  @Test func throwsOnAFileCutShortAtAnyByte() throws {
    let file = avif(hdr, numerator: 221_069, denominator: 1_618_986_580)
    for length in 0..<file.count {
      _ = try? baseHeadroom(of: file.prefix(length))
    }
    #expect(throws: GainMapAVIFError.self) { try baseHeadroom(of: file.prefix(file.count - 20)) }
  }

  @Test func reads64BitAndEndOfFileBoxes() throws {
    let data = avif(hdr, numerator: 11, denominator: 13, box64: true, mdatToEOF: true)
    let headroom = try #require(try baseHeadroom(of: data))
    #expect(headroom.numerator == 11)
    #expect(headroom.denominator == 13)
  }

  @Test func refusesABoxThatDoesNotFitItsParent() {
    let oversized = Data(u32(100) + ascii("ftyp") + u32(0))
    #expect(throws: GainMapAVIFError("AVIF: box 'ftyp' at 0 does not fit its parent")) {
      try baseHeadroom(of: oversized)
    }
  }

  @Test func readsWideIinfAndInfeVersionsAndSkipsOldInfe() throws {
    let data = avif(hdr, numerator: 17, denominator: 19, iinfVersion: 1, infeVersion: 3, prependLegacyInfe: true)
    let headroom = try #require(try baseHeadroom(of: data))
    #expect(headroom.numerator == 17)
    #expect(headroom.denominator == 19)
  }

  @Test(arguments: [UInt8(1), UInt8(2)])
  func readsIlocVersionsOneAndTwoWithBaseOffsetIndexAndWideOffsets(ilocVersion: UInt8) throws {
    let data = avif(
      hdr, numerator: 23, denominator: 29, infeVersion: ilocVersion == 2 ? 3 : 2,
      ilocVersion: ilocVersion, offsetSize: 8, baseOffsetSize: 4, indexSize: 4,
      extents: 2, baseOffset: 16)
    let headroom = try #require(try baseHeadroom(of: data))
    #expect(headroom.numerator == 23)
    #expect(headroom.denominator == 29)
  }

  @Test func refusesInvalidIlocFieldSize() {
    let data = avif(hdr, offsetSize: 3)
    #expect(throws: GainMapAVIFError("AVIF: an iloc field of 3 bytes")) {
      try baseHeadroom(of: data)
    }
  }

  @Test func refusesNonFileOffsetConstructionMethod() {
    let data = avif(hdr, ilocVersion: 1, constructionMethod: 1)
    #expect(throws: GainMapAVIFError("AVIF: the gain-map metadata is not at a file offset")) {
      try baseHeadroom(of: data)
    }
  }
}

@Suite struct WithSDRBaseTests {
  @Test func setsTheBaseHeadroomToZeroAndChangesNoOtherByte() throws {
    let before = avif(hdr, numerator: 221_069, denominator: 1_618_986_580)
    let after = try withSDRBase(before)
    let at = try #require(try baseHeadroom(of: before)).offset
    #expect(try baseHeadroom(of: after) == BaseHeadroom(offset: at, numerator: 0, denominator: 1))
    #expect(after.count == before.count)
    #expect(after.prefix(at) == before.prefix(at))
    #expect(after.dropFirst(at + 8) == before.dropFirst(at + 8))
  }

  @Test func handsBackTheSameFileWhenThereIsNothingToChange() throws {
    let zero = avif(hdr)
    let plain = avif(["av01"])
    #expect(try withSDRBase(zero) == zero)
    #expect(try withSDRBase(plain) == plain)
  }
}
