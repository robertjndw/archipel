/// Reads a terminal agent's prompt off the screen. Agents draw placeholders and suggestions where
/// typed text goes, and the two look the same here, so this can only say that a prompt is empty, not
/// that the user typed something into it.
public enum PromptLine {
    /// True when the prompt at the bottom of the screen has nothing in it.
    public static func isEmpty(screen: String) -> Bool {
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map(content)
        guard let prompt = lines.lastIndex(where: { $0.first.map(markers.contains) == true }) else { return false }
        guard lines[prompt].count == 1 else { return false }
        // A prompt can begin with an empty line. What follows it is then not a border or a gap.
        return prompt + 1 == lines.count || lines[prompt + 1].isEmpty
    }

    private static let markers: Set<Character> = ["❯", "›", ">"]
    private static let borders: Set<Character> = ["│", "┃", "|", "╭", "╮", "╰", "╯", "─"]

    private static func content(_ line: Substring) -> Substring {
        func isDecoration(_ character: Character) -> Bool { character.isWhitespace || borders.contains(character) }
        guard let start = line.firstIndex(where: { !isDecoration($0) }),
              let end = line.lastIndex(where: { !isDecoration($0) })
        else { return "" }
        return line[start...end]
    }
}
