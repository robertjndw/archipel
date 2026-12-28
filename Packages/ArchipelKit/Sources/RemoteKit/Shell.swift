import Foundation

enum Shell {
    /// Quotes `text` so that sh, bash, zsh and fish all read it back unchanged.
    ///
    /// Inside single quotes the first three take everything literally, but fish still treats a
    /// backslash before a backslash or a quote as an escape. So both characters go outside of the
    /// quotes, where all four agree on them.
    static func quoted(_ text: String) -> String {
        // By scalar: a combining mark after a quote would merge with it into one character.
        var result = String.UnicodeScalarView()
        result.append("'")
        for scalar in text.unicodeScalars {
            switch scalar {
            case "'": result.append(contentsOf: "'\\''".unicodeScalars)
            case "\\": result.append(contentsOf: "'\\\\'".unicodeScalars)
            default: result.append(scalar)
            }
        }
        result.append("'")
        return String(result)
    }

    /// One line for the user's login shell, whichever it is, that runs `script` in sh.
    static func command(_ script: String) -> String {
        "exec sh -c " + quoted(script)
    }
}
