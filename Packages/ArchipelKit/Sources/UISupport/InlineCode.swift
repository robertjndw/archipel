import Foundation

extension AttributedString {
    /// Text an agent wrote, with `code` drawn as code and everything else as typed. The rest of
    /// Markdown is left alone: it would turn `src/**/*.swift` and `__init__` into something else, and
    /// hide where a link goes.
    public init(inlineCode text: String) {
        self.init()
        var rest = text.startIndex
        for match in text.matches(of: /(`+)([^`\n]+)(`+)/) where match.1.count == 1 && match.3.count == 1 {
            append(AttributedString(text[rest..<match.range.lowerBound]))
            var code = AttributedString(match.2)
            code.inlinePresentationIntent = .code
            append(code)
            rest = match.range.upperBound
        }
        append(AttributedString(text[rest...]))
    }
}
