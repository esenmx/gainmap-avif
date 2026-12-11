import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import GainMapAVIF

// End to end, through CoreImage and the installed libavif tools, on photos nobody took: a gradient,
// written with a gain map (its HDR rendition two stops brighter) or without one, and stamped with a
// time and a place to see that neither ships.

private let photoSize = CGSize(width: 640, height: 480)

func syntheticPhoto(gainMap: Bool, in directory: URL) throws -> URL {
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

func withScratchDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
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

private func withSyntheticEncode(
  gainMap: Bool,
  widths: [Int],
  name: String = "photo",
  crop: SquareCrop? = nil,
  _ body: (EncodeRequest) async throws -> Void
) async throws {
  try await withScratchDirectory { directory in
    let request = EncodeRequest(
      source: try syntheticPhoto(gainMap: gainMap, in: directory),
      widths: widths,
      outputDirectory: directory.appending(path: "out"),
      name: name,
      crop: crop)
    try await body(request)
  }
}

@Suite struct EncodeTests {
  @Test func aPhotoWithAGainMapBecomesGainMapAVIFsWhoseBaseClaimsNoHeadroom() async throws {
    try await withSyntheticEncode(gainMap: true, widths: [160, 320]) { request in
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
    try await withSyntheticEncode(gainMap: false, widths: [160], name: "plain") { request in
      #expect(try await encodeVariants(request) == .sdr)
      #expect(try baseHeadroom(of: Data(contentsOf: request.output(160))) == nil)
      let info = try await info(of: request.output(160))
      #expect(info["Bit Depth"] == "10")
      #expect(info["Gain map"] == "Absent")
      #expect(try photoMetadata(of: request.output(160)) == unknown)
    }
  }

  @Test func aCropCutsASquare() async throws {
    try await withSyntheticEncode(
      gainMap: true, widths: [120], name: "square", crop: SquareCrop("0.5,0.5,0.5")
    ) { request in
      try await encodeVariants(request)
      #expect(try await info(of: request.output(120))["Resolution"] == "120x120")
    }
  }

  // All or nothing: a width the source cannot give fails the run before a single file is written.
  @Test func aSourceNarrowerThanAWidthWritesNothing() async throws {
    try await withSyntheticEncode(gainMap: true, widths: [160, 641]) { request in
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

  @Test func aCropUsesTopLeftOrigin() async throws {
    try await withScratchDirectory { directory in
      let context = CIContext()
      let colorSpace = try #require(CGColorSpace(name: CGColorSpace.displayP3))
      let black = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 200))
      let topWhite = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 100, width: 200, height: 100))
      let source = directory.appending(path: "split.png")
      try context.writePNGRepresentation(
        of: topWhite.composited(over: black), to: source, format: .RGBA8, colorSpace: colorSpace)

      let outDir = directory.appending(path: "out")
      for (name, cy) in [("top", 0.25), ("bottom", 0.75)] {
        let request = EncodeRequest(
          source: source, widths: [80], outputDirectory: outDir, name: name,
          crop: SquareCrop("0.5,\(cy),0.4"))
        try await encodeVariants(request)
      }

      func centerRed(of url: URL) throws -> UInt8 {
        let image = try #require(CIImage(contentsOf: url))
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(
          image, toBitmap: &pixel, rowBytes: 4,
          bounds: CGRect(x: 40, y: 40, width: 1, height: 1), format: .RGBA8, colorSpace: colorSpace)
        return pixel[0]
      }
      #expect(try centerRed(of: outDir.appending(path: "top-80.avif")) > 200)
      #expect(try centerRed(of: outDir.appending(path: "bottom-80.avif")) < 50)
    }
  }

  @Test func aCropLeavingTheImageIsRefused() async throws {
    try await withSyntheticEncode(
      gainMap: true, widths: [120], crop: SquareCrop("0.1,0.5,0.5")
    ) { request in
      await #expect(throws: GainMapAVIFError("the crop leaves the image")) {
        try await encodeVariants(request)
      }
    }
  }

  @Test func aCroppedSourceNarrowerThanAWidthIsRefused() async throws {
    try await withSyntheticEncode(
      gainMap: true, widths: [300], crop: SquareCrop("0.5,0.5,0.5")
    ) { request in
      await #expect(throws: GainMapAVIFError("image width 240px is smaller than the largest target 300px")) {
        try await encodeVariants(request)
      }
    }
  }

  @Test func bakesEXIFOrientationBeforeScaling() async throws {
    try await withScratchDirectory { directory in
      let colorSpace = try #require(CGColorSpace(name: CGColorSpace.displayP3))
      let image = CIImage(color: .white).cropped(to: CGRect(origin: .zero, size: photoSize))
      let cgImage = try #require(CIContext().createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace))
      let source = directory.appending(path: "rotated.jpg")
      let destination = try #require(
        CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
      CGImageDestinationAddImage(
        destination, cgImage, [kCGImagePropertyOrientation as String: 6] as CFDictionary)
      #expect(CGImageDestinationFinalize(destination))

      let request = EncodeRequest(
        source: source, widths: [240], outputDirectory: directory.appending(path: "out"), name: "rotated")
      try await encodeVariants(request)
      #expect(try await info(of: request.output(240))["Resolution"] == "240x320")
    }
  }

  @Test(arguments: [[], [0], [-10], [160, 0]])
  func refusesEmptyOrNonPositiveWidths(widths: [Int]) async throws {
    try await withSyntheticEncode(gainMap: false, widths: widths) { request in
      await #expect(throws: GainMapAVIFError("widths must be positive whole numbers")) {
        try await encodeVariants(request)
      }
    }
  }

  @Test func aFailedEncodePreservesExistingOutputFiles() async throws {
    try await withSyntheticEncode(gainMap: true, widths: [160, 641]) { request in
      try FileManager.default.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
      let sentinel = request.outputDirectory.appending(path: "existing.avif")
      let original = Data("keep".utf8)
      try original.write(to: sentinel)

      await #expect(throws: GainMapAVIFError.self) {
        try await encodeVariants(request)
      }
      #expect(try Data(contentsOf: sentinel) == original)
    }
  }

  @Test func refusesUnreadableSource() async throws {
    try await withScratchDirectory { directory in
      let missing = directory.appending(path: "missing.heic")
      let request = EncodeRequest(
        source: missing, widths: [160], outputDirectory: directory.appending(path: "out"), name: "missing")
      await #expect(throws: GainMapAVIFError("cannot read \(missing.path)")) {
        try await encodeVariants(request)
      }
      #expect(throws: GainMapAVIFError("cannot read \(missing.path)")) {
        try photoMetadata(of: missing)
      }
    }
  }

  @Test func readsPositiveGPSAndPartialMetadata() async throws {
    try await withScratchDirectory { directory in
      let colorSpace = try #require(CGColorSpace(name: CGColorSpace.displayP3))
      let image = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
      let cgImage = try #require(CIContext().createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace))
      let source = directory.appending(path: "gps.jpg")
      let destination = try #require(
        CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
      CGImageDestinationAddImage(
        destination, cgImage,
        [
          kCGImagePropertyGPSDictionary as String: [
            kCGImagePropertyGPSLatitude as String: 35.5, kCGImagePropertyGPSLatitudeRef as String: "N",
            kCGImagePropertyGPSLongitude as String: 139.75, kCGImagePropertyGPSLongitudeRef as String: "E",
          ]
        ] as CFDictionary)
      #expect(CGImageDestinationFinalize(destination))
      #expect(try photoMetadata(of: source) == PhotoMetadata(date: nil, latitude: 35.5, longitude: 139.75))
    }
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
