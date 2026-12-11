import Foundation
import Testing

@testable import GainMapAVIF

// A file small enough to read here: the boxes `baseHeadroom` walks, and nothing of an image.
private func u16(_ n: Int) -> [UInt8] { [UInt8(n >> 8 & 255), UInt8(n & 255)] }
private func u32(_ n: Int) -> [UInt8] { u16(n >> 16 & 0xffff) + u16(n & 0xffff) }
private func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }
private func box(_ type: String, _ payload: [UInt8]) -> [UInt8] { u32(8 + payload.count) + ascii(type) + payload }
private func fullBox(_ type: String, version: UInt8, _ payload: [UInt8]) -> [UInt8] {
  box(type, [version, 0, 0, 0] + payload)
}
private func infe(_ id: Int, _ type: String) -> [UInt8] {
  fullBox("infe", version: 2, u16(id) + u16(0) + ascii(type) + [0])
}

/// Version, minimum_version, writer_version, flags; base headroom; alternate headroom (2/1).
private func tmap(_ numerator: Int, _ denominator: Int, version: UInt8 = 0) -> [UInt8] {
  [version, 0, 0, 0, 0, 0x80] + u32(numerator) + u32(denominator) + u32(2) + u32(1)
}

private func avif(_ items: [String], numerator: Int = 0, denominator: Int = 1, version: UInt8 = 0) -> Data {
  let ftyp = box("ftyp", ascii("avif") + u32(0) + ascii("avif"))
  let iinf = fullBox("iinf", version: 0, u16(items.count) + items.enumerated().flatMap { infe($0.offset + 1, $0.element) })
  let payload = tmap(numerator, denominator, version: version)
  // iloc, version 0: 4-byte offsets and lengths, no base offset; one extent an item.
  func iloc(_ at: Int) -> [UInt8] {
    fullBox(
      "iloc", version: 0,
      [0x44, 0x00] + u16(items.count)
        + items.indices.flatMap { u16($0 + 1) + u16(0) + u16(1) + u32(at) + u32(payload.count) })
  }
  func meta(_ at: Int) -> [UInt8] { fullBox("meta", version: 0, iinf + iloc(at)) }
  let mdatAt = ftyp.count + meta(0).count + 8
  return Data(ftyp + meta(mdatAt) + box("mdat", payload))
}

private let hdr = ["av01", "tmap", "av01"]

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
