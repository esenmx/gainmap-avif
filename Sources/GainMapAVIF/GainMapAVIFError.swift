/// Anything this package refuses, in words fit for a terminal.
package struct GainMapAVIFError: Error, CustomStringConvertible, Equatable {
  package let description: String

  package init(_ description: String) {
    self.description = description
  }
}
