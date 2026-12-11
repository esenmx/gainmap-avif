import Foundation
import GainMapAVIF
import Testing

private final class BundleAnchor {}

private func cliExecutable() throws -> URL {
  let url = Bundle(for: BundleAnchor.self).bundleURL
    .deletingLastPathComponent()
    .appending(path: "gainmap-avif")
  #expect(FileManager.default.isExecutableFile(atPath: url.path))
  return url
}

private func runCLI(_ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
  let process = Process()
  process.executableURL = try cliExecutable()
  process.arguments = arguments
  let outPipe = Pipe()
  let errPipe = Pipe()
  process.standardOutput = outPipe
  process.standardError = errPipe
  try process.run()
  let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  process.waitUntilExit()
  return (process.terminationStatus, stdout, stderr)
}

@Suite struct CLITests {
  @Test(arguments: [
    (["encode", "x.heic", "--widths", "160,160", "-o", "out"], "a width is given twice"),
    (["encode", "x.heic", "--widths", "0", "-o", "out"], "widths are positive whole numbers, comma-separated"),
    (["encode", "x.heic", "--widths", "a", "-o", "out"], "widths are positive whole numbers, comma-separated"),
    (["encode", "x.heic", "--widths", "160", "-o", "out", "--crop", "bad"], "crop must be cx,cy,side, each in (0, 1]"),
    (["encode", "x.heic", "--widths", "160", "-o", "out", "--quality", "101"], "quality is 0-100"),
    (["encode", "x.heic", "--widths", "160", "-o", "out", "--gain-map-quality=-1"], "quality is 0-100"),
  ])
  func encodeRejectsInvalidArguments(arguments: [String], expectedError: String) throws {
    let result = try runCLI(arguments)
    #expect(result.status != 0)
    #expect(result.stderr.contains(expectedError))
  }

  @Test func encodePrintsDynamicRangeAndDefaultsStemToInputName() async throws {
    try await withScratchDirectory { directory in
      let photo = try syntheticPhoto(gainMap: true, in: directory)
      let outDir = directory.appending(path: "out")
      let result = try runCLI(["encode", photo.path, "--widths", "160", "--output", outDir.path])
      #expect(result.status == 0)
      #expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "hdr")
      let encoded = outDir.appending(path: "photo-160.avif")
      let headroom = try #require(try baseHeadroom(of: Data(contentsOf: encoded)))
      #expect(headroom.numerator == 0)
    }
  }

  @Test func metaPrintsSingleLineJSON() async throws {
    try await withScratchDirectory { directory in
      let photo = try syntheticPhoto(gainMap: false, in: directory)
      let result = try runCLI(["meta", photo.path])
      #expect(result.status == 0)
      #expect(
        result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
          == #"{"date":"2024:05:12 18:04:33","lat":-33.5,"lon":-70.25}"#)
    }
  }

  @Test func checkFailsOnClaimingHeadroomAndPassesOnCleanFiles() async throws {
    try await withScratchDirectory { directory in
      let claiming = directory.appending(path: "claiming.avif")
      let clean = directory.appending(path: "clean.avif")
      let plain = directory.appending(path: "plain.avif")
      try avif(hdr, numerator: 221_069, denominator: 1_618_986_580).write(to: claiming)
      try avif(hdr).write(to: clean)
      try avif(["av01"]).write(to: plain)

      let passResult = try runCLI(["check", clean.path, plain.path])
      #expect(passResult.status == 0)

      let failResult = try runCLI(["check", claiming.path, clean.path, plain.path])
      #expect(failResult.status == 1)
      #expect(failResult.stdout.contains("base headroom 221069/1618986580"))
      #expect(failResult.stdout.contains("3 files, 2 with a gain map, 1 with base headroom"))
    }
  }

  @Test func checkFixZeroesHeadroomInPlaceAndLeavesOtherFilesUntouched() async throws {
    try await withScratchDirectory { directory in
      let claiming = directory.appending(path: "claiming.avif")
      let plain = directory.appending(path: "plain.avif")
      let plainBytes = avif(["av01"])
      try avif(hdr, numerator: 221_069, denominator: 1_618_986_580).write(to: claiming)
      try plainBytes.write(to: plain)

      let fixResult = try runCLI(["check", "--fix", claiming.path, plain.path])
      #expect(fixResult.status == 0)
      #expect(fixResult.stdout.contains(", set to 0"))
      #expect(fixResult.stdout.contains("(fixed)"))
      let fixedHeadroom = try #require(try baseHeadroom(of: Data(contentsOf: claiming)))
      #expect(fixedHeadroom.numerator == 0)
      #expect(try Data(contentsOf: plain) == plainBytes)
      #expect(try runCLI(["check", claiming.path, plain.path]).status == 0)
    }
  }

  @Test func checkIncludesFilenameOnCorruptedFile() async throws {
    try await withScratchDirectory { directory in
      let corrupt = directory.appending(path: "broken.avif")
      try avif(hdr, numerator: 7, denominator: 9).dropLast(20).write(to: corrupt)

      let result = try runCLI(["check", corrupt.path])
      #expect(result.status != 0)
      #expect(result.stderr.contains(corrupt.path))
      #expect(result.stderr.contains("AVIF:"))
    }
  }
}
