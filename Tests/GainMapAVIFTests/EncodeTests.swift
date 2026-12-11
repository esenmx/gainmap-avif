import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Testing

@testable import GainMapAVIF

// End to end, through CoreImage and the installed libavif tools, on photos nobody took: a gradient,
// written with a gain map (its HDR rendition two stops brighter) or without one, and stamped with a
// time and a place to see that neither ships.

private let photoSize = CGSize(width: 640, height: 480)

private func syntheticPhoto(gainMap: Bool, in directory: URL) throws -> URL {
  let gradient = CIFilter.linearGradient()
  gradient.point0 = .zero
  gradient.point1 = CGPoint(x: photoSize.width, y: photoSize.height)
  gradient.color0 = CIColor(red: 0.1, green: 0.2, blue: 0.4)
  gradient.color1 = CIColor(red: 1, green: 0.9, blue: 0.7)
  let sdr = try #require(gradient.outputImage).cropped(to: CGRect(origin: .zero, size: photoSize))
    .settingProperties([
      kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifDateTimeOriginal as String: "2024:05:12 18:04:33"],
      kCGImagePropertyGPSDictionary as String: [
        kCGImagePropertyGPSLatitude as String: 33.5, kCGImagePropertyGPSLatitudeRef as String: "S",
        kCGImagePropertyGPSLongitude as String: 70.25, kCGImagePropertyGPSLongitudeRef as String: "W",
      ],
    ])
  let colorSpace = try #require(CGColorSpace(name: CGColorSpace.displayP3))
  let context = CIContext()
  if gainMap {
    let url = directory.appending(path: "photo.heic")
    let hdr = sdr.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 2])
    try context.writeHEIFRepresentation(
      of: sdr, to: url, format: .RGBA8, colorSpace: colorSpace, options: [.hdrImage: hdr])
    return url
  }
  let url = directory.appending(path: "photo.png")
  try context.writePNGRepresentation(of: sdr, to: url, format: .RGBA8, colorSpace: colorSpace)
  return url
}

private func withScratchDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
  let directory = FileManager.default.temporaryDirectory.appending(path: "gainmap-avif-tests-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  return try await body(directory)
}

/// What `avifdec --info` says of a file, by the name of each line.
private func info(of file: URL) async throws -> [String: String] {
  var fields: [String: String] = [:]
  for line in try await LibavifTool.avifdec.run(["--info", file.path]).split(separator: "\n") {
    guard let colon = line.firstIndex(of: ":") else { continue }
    let name = line[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: " *"))
    if fields[name] == nil { fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
  }
  return fields
}

private let unknown = PhotoMetadata(date: nil, latitude: nil, longitude: nil)

@Suite struct EncodeTests {
  @Test func aPhotoWithAGainMapBecomesGainMapAVIFsWhoseBaseClaimsNoHeadroom() async throws {
    try await withScratchDirectory { directory in
      let request = EncodeRequest(
        source: try syntheticPhoto(gainMap: true, in: directory),
        widths: [160, 320],
        outputDirectory: directory.appending(path: "out"),
        name: "photo")
      #expect(try await encodeVariants(request) == .hdr)
      for width in request.widths {
        let headroom = try #require(try baseHeadroom(of: Data(contentsOf: request.output(width))))
        #expect(headroom.numerator == 0)
        let info = try await info(of: request.output(width))
        #expect(info["Resolution"] == "\(width)x\(width * 3 / 4)")
        #expect(info["Bit Depth"] == "10")
        // Half the resolution, and libavif's own reading of the headroom agrees.
        let gainMap = try #require(info["Gain map"])
        #expect(gainMap.hasPrefix("\(width / 2)x\(width * 3 / 8) pixels"))
        #expect(gainMap.contains("Base Headroom 0.00 (SDR)"))
        #expect(try photoMetadata(of: request.output(width)) == unknown)
      }
    }
  }

  @Test func aPhotoWithoutOneBecomesPlainAVIFs() async throws {
    try await withScratchDirectory { directory in
      let request = EncodeRequest(
        source: try syntheticPhoto(gainMap: false, in: directory),
        widths: [160],
        outputDirectory: directory.appending(path: "out"),
        name: "plain")
      #expect(try await encodeVariants(request) == .sdr)
      #expect(try baseHeadroom(of: Data(contentsOf: request.output(160))) == nil)
      let info = try await info(of: request.output(160))
      #expect(info["Bit Depth"] == "10")
      #expect(info["Gain map"] == "Absent")
      #expect(try photoMetadata(of: request.output(160)) == unknown)
    }
  }

  @Test func aCropCutsASquare() async throws {
    try await withScratchDirectory { directory in
      let request = EncodeRequest(
        source: try syntheticPhoto(gainMap: true, in: directory),
        widths: [120],
        outputDirectory: directory.appending(path: "out"),
        name: "square",
        crop: SquareCrop("0.5,0.5,0.5"))
      try await encodeVariants(request)
      #expect(try await info(of: request.output(120))["Resolution"] == "120x120")
    }
  }

  // All or nothing: a width the source cannot give fails the run before a single file is written.
  @Test func aSourceNarrowerThanAWidthWritesNothing() async throws {
    try await withScratchDirectory { directory in
      let request = EncodeRequest(
        source: try syntheticPhoto(gainMap: true, in: directory),
        widths: [160, 641],
        outputDirectory: directory.appending(path: "out"),
        name: "photo")
      await #expect(throws: GainMapAVIFError("image width 640px is smaller than the largest target 641px")) {
        try await encodeVariants(request)
      }
      #expect(!FileManager.default.fileExists(atPath: request.outputDirectory.path))
    }
  }

  @Test(arguments: [true, false])
  func readsWhenAndWhereAPhotoWasTaken(gainMap: Bool) async throws {
    try await withScratchDirectory { directory in
      let metadata = try photoMetadata(of: try syntheticPhoto(gainMap: gainMap, in: directory))
      #expect(metadata == PhotoMetadata(date: "2024:05:12 18:04:33", latitude: -33.5, longitude: -70.25))
    }
  }

  // Every key always: a reader can tell "none" from "not asked".
  @Test func saysNullForWhatAPhotoDoesNotCarry() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    #expect(String(decoding: try encoder.encode(unknown), as: UTF8.self) == #"{"date":null,"lat":null,"lon":null}"#)
  }
}

@Suite struct SquareCropTests {
  @Test func readsThreeFractions() throws {
    let crop = try #require(SquareCrop("0.528,0.529,0.661"))
    #expect(crop.centerX == 0.528)
    #expect(crop.centerY == 0.529)
    #expect(crop.side == 0.661)
  }

  @Test(arguments: ["", "0.5,0.5", "0.5,0.5,0.5,0.5", "0.5,0.5,0", "0.5,1.1,0.5", "a,b,c", "0.5,,0.5"])
  func refusesAnythingElse(_ text: String) {
    #expect(SquareCrop(text) == nil)
  }
}
