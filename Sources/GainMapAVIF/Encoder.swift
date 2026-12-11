import Foundation
import Subprocess

/// libavif's 0-100 scale (100 is lossless), not the JPEG-like one of other encoders.
package struct Quality: Equatable, Sendable {
  package var base: Int
  package var gainMap: Int

  package init(base: Int, gainMap: Int) {
    self.base = base
    self.gainMap = gainMap
  }

  /// The defaults, tuned on iPhone photos.
  package static let photo = Quality(base: 60, gainMap: 55)
}

package struct EncodeRequest: Sendable {
  package var source: URL
  package var widths: [Int]
  /// The files land here as `<name>-<width>.avif`.
  package var outputDirectory: URL
  package var name: String
  package var quality: Quality
  package var crop: SquareCrop?

  package init(
    source: URL,
    widths: [Int],
    outputDirectory: URL,
    name: String,
    quality: Quality = .photo,
    crop: SquareCrop? = nil
  ) {
    self.source = source
    self.widths = widths
    self.outputDirectory = outputDirectory
    self.name = name
    self.quality = quality
    self.crop = crop
  }

  package func output(_ width: Int) -> URL {
    outputDirectory.appending(path: "\(name)-\(width).avif")
  }
}

/// Renders the source at each width and encodes it: a gain-map AVIF (ISO 21496-1, SDR base and gain
/// map in one file) when the source has a gain map, a plain SDR AVIF otherwise. Returns which.
///
/// Every width is encoded and checked in a temporary directory; only a complete, valid set is copied
/// to the output directory. A failed encode or check leaves what was there as it was.
@discardableResult
package func encodeVariants(_ request: EncodeRequest) async throws -> DynamicRange {
  guard !request.widths.isEmpty, request.widths.allSatisfy({ $0 > 0 }) else {
    throw GainMapAVIFError("widths must be positive whole numbers")
  }
  for tool in LibavifTool.allCases { try await tool.require() }

  let files = FileManager.default
  let staging = files.temporaryDirectory.appending(path: "gainmap-avif-\(UUID().uuidString)", directoryHint: .isDirectory)
  try files.createDirectory(at: staging, withIntermediateDirectories: true)
  defer { try? files.removeItem(at: staging) }

  let range = try renderRenditions(of: request.source, into: staging, widths: request.widths, crop: request.crop)
  let renditions = RenditionFiles(directory: staging)
  func staged(_ width: Int) -> URL { staging.appending(path: "out-\(width).avif") }

  for width in request.widths {
    let out = staged(width)
    switch range {
    case .hdr:
      // libavif does the muxing, not ImageIO: browsers that decode with libavif refused the gain-map
      // AVIFs ImageIO wrote when this was built (README, "Findings").
      try await LibavifTool.avifgainmaputil.run([
        "combine", renditions.base(width).path, renditions.alternate(width).path, out.path,
        "--cicp-base", "12/13/6",  // Display P3: a wide-gamut SDR base, the gamut an iPhone captures
        "--cicp-alternate", "9/16/9",  // BT.2020, PQ
        "-q", String(request.quality.base),
        "--qgain-map", String(request.quality.gainMap),
        "--downscaling", "2",  // half-resolution gain map; renderers upscale it
        "-d", "10",
        "-s", "4",
        "-j", "all",
      ])
      // libavif can give the SDR base a sliver of HDR headroom, and Safari may then draw the file SDR.
      let fixed = try withSDRBase(Data(contentsOf: out))
      try fixed.write(to: out)
      // What ships is read once more: a gain map is there, and its base claims nothing.
      guard let headroom = try baseHeadroom(of: fixed) else {
        throw GainMapAVIFError("\(request.output(width).path): no gain map came out of the encoder")
      }
      guard headroom.numerator == 0 else {
        throw GainMapAVIFError("\(request.output(width).path): the SDR base still claims HDR headroom")
      }
      // The strictest parser in the chain accepts what ships.
      try await LibavifTool.avifgainmaputil.run(["printmetadata", out.path])
    case .sdr:
      try await LibavifTool.avifenc.run([
        "--cicp", "12/13/6", "-q", String(request.quality.base), "-d", "10", "-s", "4", "-j", "all",
        renditions.base(width).path, out.path,
      ])
    }
    // Whitespace-tolerant: avifdec pads its columns, and that is not a contract.
    let info = try await LibavifTool.avifdec.run(["--info", out.path])
    guard info.contains(/Alpha\s*:\s*Absent/) else {
      throw GainMapAVIFError("\(request.output(width).path): unexpected alpha stream in an opaque image")
    }
  }

  try files.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
  for width in request.widths {
    try Data(contentsOf: staged(width)).write(to: request.output(width), options: .atomic)
  }
  return range
}

/// The libavif command-line tools this package drives (`brew install libavif`).
enum LibavifTool: String, CaseIterable {
  case avifgainmaputil, avifenc, avifdec

  func require() async throws {
    do {
      _ = try await Executable.name(rawValue).resolveExecutablePath(in: .inherit)
    } catch {
      throw GainMapAVIFError("\(rawValue) not found. Install libavif: brew install libavif")
    }
  }

  /// Runs the tool to its end and returns what it printed; a failure carries what it said.
  @discardableResult
  func run(_ arguments: [String]) async throws -> String {
    let limit = 1 << 20
    let result = try await Subprocess.run(
      .name(rawValue),
      arguments: Arguments(arguments),
      output: .string(limit: limit),
      error: .string(limit: limit))
    guard result.terminationStatus.isSuccess else {
      let said = [result.standardError, result.standardOutput]
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty }
      throw GainMapAVIFError("\(rawValue) \(arguments.first ?? "") failed (\(result.terminationStatus)): \(said ?? "no output")")
    }
    return result.standardOutput
  }
}
