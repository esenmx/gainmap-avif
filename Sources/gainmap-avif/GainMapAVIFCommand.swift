import ArgumentParser
import Foundation
import GainMapAVIF

@main
struct GainMapAVIFCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "gainmap-avif",
    abstract: "Turn HDR photos into gain-map AVIFs (ISO 21496-1) for the web.",
    version: "0.1.0",
    subcommands: [Encode.self, Meta.self, Check.self]
  )
}

struct Encode: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Encode a photo at one or more widths, as <name>-<width>.avif.",
    discussion: """
      A photo with a gain map (an iPhone's HEIC or JPEG) becomes a 10-bit gain-map AVIF: a Display P3 \
      SDR base and a gain map in one file. HDR displays show the highlights, everything else the SDR \
      base. A photo without one becomes a plain 10-bit AVIF. Prints which: "hdr" or "sdr".

      All metadata is stripped, and nothing is written until every width has encoded and passed its checks.
      """
  )

  @Argument(help: "The photo: HEIC, JPEG, PNG, TIFF, or anything else ImageIO reads.", completion: .file())
  var input: String

  @Option(
    name: .shortAndLong, help: "Pixel widths, comma-separated: 420,640,900,1160.",
    transform: Encode.widths(from:))
  var widths: [Int]

  @Option(name: .shortAndLong, help: "The directory the files go to.", completion: .directory)
  var output: String

  @Option(help: "The files' stem. (default: the input's file name without its extension)")
  var name: String?

  @Option(help: "Quality of the image, 0-100 on libavif's scale.")
  var quality = Quality.photo.base

  @Option(help: "Quality of the gain map, 0-100 on libavif's scale.")
  var gainMapQuality = Quality.photo.gainMap

  @Option(
    help: ArgumentHelp(
      "A square to cut first: its centre and its side.",
      discussion:
        "cx and cy are fractions of the upright image's width and height from the top-left; side is a fraction of its short edge.",
      valueName: "cx,cy,side"),
    transform: Encode.crop(from:))
  var crop: SquareCrop?

  static func widths(from text: String) throws -> [Int] {
    let widths = text.split(separator: ",", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
    guard !widths.isEmpty, widths.allSatisfy({ $0 > 0 }) else {
      throw ValidationError("widths are positive whole numbers, comma-separated")
    }
    guard Set(widths).count == widths.count else { throw ValidationError("a width is given twice") }
    return widths
  }

  static func crop(from text: String) throws -> SquareCrop {
    guard let crop = SquareCrop(text) else { throw ValidationError("crop must be cx,cy,side, each in (0, 1]") }
    return crop
  }

  func validate() throws {
    guard (0...100).contains(quality), (0...100).contains(gainMapQuality) else {
      throw ValidationError("quality is 0-100")
    }
  }

  func run() async throws {
    let source = URL(fileURLWithPath: input)
    let range = try await encodeVariants(
      EncodeRequest(
        source: source,
        widths: widths,
        outputDirectory: URL(fileURLWithPath: output, isDirectory: true),
        name: name ?? source.deletingPathExtension().lastPathComponent,
        quality: Quality(base: quality, gainMap: gainMapQuality),
        crop: crop))
    print(range.rawValue)
  }
}

struct Meta: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Print a photo's capture date and GPS position as one line of JSON.",
    discussion: """
      {"date": "yyyy:MM:dd HH:mm:ss" or null, "lat": degrees or null, "lon": degrees or null}

      Read it before encoding if you want it: the encoded files carry none of it.
      """
  )

  @Argument(help: "The photo.", completion: .file())
  var input: String

  func run() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let json = try encoder.encode(photoMetadata(of: URL(fileURLWithPath: input)))
    print(String(decoding: json, as: UTF8.self))
  }
}

struct Check: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Check that gain-map AVIFs give their SDR base a headroom of exactly zero.",
    discussion: """
      Safari may draw a gain-map AVIF whose base image claims HDR headroom of its own as plain SDR. \
      Lists every such file and fails if there is one; --fix sets the field to zero in place, \
      changing no other byte. Files without a gain map pass.
      """
  )

  @Argument(help: "AVIF files.", completion: .file(extensions: ["avif"]))
  var files: [String]

  @Flag(help: "Set the base headroom of the files that have one to zero.")
  var fix = false

  func run() throws {
    var gainMaps = 0
    var claiming = 0
    for file in files {
      let url = URL(fileURLWithPath: file)
      let avif = try Data(contentsOf: url)
      let headroom: BaseHeadroom?
      do {
        headroom = try baseHeadroom(of: avif)
      } catch {
        throw GainMapAVIFError("\(file): \(error)")
      }
      guard let headroom else { continue }
      gainMaps += 1
      guard headroom.numerator != 0 else { continue }
      claiming += 1
      if fix { try withSDRBase(avif).write(to: url, options: .atomic) }
      print("\(file): base headroom \(headroom.numerator)/\(headroom.denominator)\(fix ? ", set to 0" : "")")
    }
    print(
      "\(files.count) \(files.count == 1 ? "file" : "files"), \(gainMaps) with a gain map, \(claiming) with base headroom\(fix && claiming > 0 ? " (fixed)" : "")"
    )
    if claiming > 0 && !fix { throw ExitCode.failure }
  }
}
