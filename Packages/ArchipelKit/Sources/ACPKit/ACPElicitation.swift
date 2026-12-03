import Foundation

// Elicitation: the agent asking the user for input, through a form the client draws or a web
// page the user opens. Adapted from MCP's elicitation; see `docs/protocol/v1/elicitation.mdx`
// of the protocol's repository.

public extension ACPMethod {
    /// A request from the agent. Answer with `ACPClient.respond(toElicitation:with:)`.
    static let elicitationCreate = "elicitation/create"
    /// A notification from the agent: the out-of-band part of a URL elicitation is done.
    static let elicitationComplete = "elicitation/complete"
}

// MARK: - Request

/// Params of the agent's `elicitation/create` request.
public struct CreateElicitationRequest: Sendable, Hashable, Decodable {
    /// What is being asked and why, in the agent's words.
    public var message: String
    public var scope: ElicitationScope
    public var mode: ElicitationMode
    /// The params as they came, for a mode this client does not know.
    public var raw: JSONValue

    public init(message: String, scope: ElicitationScope, mode: ElicitationMode, raw: JSONValue = .null) {
        self.message = message
        self.scope = scope
        self.mode = mode
        self.raw = raw
    }

    private enum CodingKeys: String, CodingKey {
        case message, mode, sessionId, toolCallId, requestId, requestedSchema, elicitationId, url
    }

    /// Form fields come out required first, then by name: a decoder cannot see the order they
    /// were written in. `init(line:)` restores it.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        raw = try JSONValue(from: decoder)
        message = try container.decode(String.self, forKey: .message)
        if let sessionId = container.lenient(String.self, forKey: .sessionId) {
            scope = .session(sessionId: sessionId, toolCallId: container.lenient(String.self, forKey: .toolCallId))
        } else if let requestId = container.lenient(JSONRPCID.self, forKey: .requestId) {
            scope = .request(requestId)
        } else {
            throw DecodingError.dataCorruptedError(forKey: .sessionId, in: container, debugDescription: "An elicitation names a session or a request")
        }
        // The protocol has no default mode, unlike MCP.
        switch try container.decode(String.self, forKey: .mode) {
        case "form":
            mode = .form(try container.decode(ElicitationSchema.self, forKey: .requestedSchema))
        case "url":
            mode = .url(
                elicitationId: try container.decode(String.self, forKey: .elicitationId),
                url: try container.decode(String.self, forKey: .url)
            )
        case let other:
            mode = .unknown(other)
        }
    }

    /// Decodes the params of a whole `elicitation/create` message, with the form's fields in the
    /// order the agent wrote them.
    public init(line: Data) throws {
        guard let params = try ACPCoding.decode(ParamsEnvelope<CreateElicitationRequest>.self, from: line).params else {
            throw DecodingError.valueNotFound(CreateElicitationRequest.self, .init(codingPath: [], debugDescription: "No params"))
        }
        self = params
        if case var .form(schema) = mode, let order = JSONKeyOrder.keys(in: line, at: ["params", "requestedSchema", "properties"]) {
            schema.order(by: order)
            mode = .form(schema)
        }
    }
}

/// What an elicitation belongs to.
public enum ElicitationScope: Sendable, Hashable {
    /// A session, and within it optionally the tool call that asks.
    case session(sessionId: String, toolCallId: String?)
    /// One of the client's own requests still waiting for its answer, such as `session/new` or
    /// `authenticate`: the agent needs the user before it can answer. It ends with that request.
    case request(JSONRPCID)

    public var sessionId: String? {
        if case let .session(sessionId, _) = self { sessionId } else { nil }
    }

    public var toolCallId: String? {
        if case let .session(_, toolCallId) = self { toolCallId } else { nil }
    }
}

public enum ElicitationMode: Sendable, Hashable {
    /// A form for the client to draw from a restricted JSON Schema. Never for secrets.
    case form(ElicitationSchema)
    /// A page for the user to open in the browser, for anything sensitive such as a sign-in.
    /// `url` is kept as sent; the client checks it before offering it.
    case url(elicitationId: String, url: String)
    /// A mode from a later revision or an extension. The protocol forbids showing it as one of
    /// the known ones.
    case unknown(String)
}

/// Notification params of `elicitation/complete`.
struct CompleteElicitationNotification: Decodable {
    let elicitationId: String
}

// MARK: - Schema

/// The form of a form elicitation: a flat list of fields.
public struct ElicitationSchema: Sendable, Hashable, Decodable {
    public var title: String?
    public var description: String?
    /// In the order the agent wrote them, when it is known (see `CreateElicitationRequest.init(line:)`);
    /// otherwise required fields first, then by name.
    public var fields: [ElicitationField]

    public init(title: String? = nil, description: String? = nil, fields: [ElicitationField]) {
        self.title = title
        self.description = description
        self.fields = fields
    }

    private enum CodingKeys: String, CodingKey { case title, description, properties, required }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = container.lenient(String.self, forKey: .title)
        description = container.lenient(String.self, forKey: .description)
        let required = Set(container.lossyArray(String.self, forKey: .required) ?? [])
        let properties = container.lenient([String: JSONValue].self, forKey: .properties) ?? [:]
        fields = properties
            .map { name, schema in ElicitationField(name: name, schema: schema, isRequired: required.contains(name)) }
            .sorted { lhs, rhs in lhs.isRequired != rhs.isRequired ? lhs.isRequired : lhs.name < rhs.name }
    }

    /// Puts the fields named in `names` first, in that order. The rest keep their place after them.
    mutating func order(by names: [String]) {
        let rank = Dictionary(names.enumerated().map { ($1, $0) }) { first, _ in first }
        fields = fields.enumerated()
            .sorted { lhs, rhs in
                let (left, right) = (rank[lhs.element.name] ?? Int.max, rank[rhs.element.name] ?? Int.max)
                return left != right ? left < right : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// Whether the user can give an answer the agent can use: false when a required field is of
    /// a kind this client cannot ask, or a required choice offers nothing to choose. Declining or
    /// dismissing is all that is left then.
    public var isAnswerable: Bool {
        fields.allSatisfy { !$0.isRequired || $0.canBeAnswered }
    }

    public func field(named name: String) -> ElicitationField? {
        fields.first { $0.name == name }
    }
}

/// One question of a form.
public struct ElicitationField: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case text(Text)
        /// One of a list, sent as the chosen option's `value`.
        case singleChoice(SingleChoice)
        case number(Number)
        case integer(Integer)
        case boolean(default: Bool?)
        /// Any number of a list, sent as the chosen options' values.
        case multipleChoice(MultipleChoice)
        /// A property type this client does not know. The protocol forbids showing it as a known
        /// control, so it cannot be answered.
        case unknown(type: String)
    }

    public struct Text: Sendable, Hashable {
        public var format: ElicitationStringFormat?
        /// In Unicode scalars, as JSON Schema counts.
        public var minLength: Int?
        public var maxLength: Int?
        /// An ECMA-262 regular expression the whole value need not match: it is searched for.
        public var pattern: String?
        public var defaultValue: String?

        public init(format: ElicitationStringFormat? = nil, minLength: Int? = nil, maxLength: Int? = nil, pattern: String? = nil, defaultValue: String? = nil) {
            self.format = format
            self.minLength = minLength
            self.maxLength = maxLength
            self.pattern = pattern
            self.defaultValue = defaultValue
        }
    }

    public struct SingleChoice: Sendable, Hashable {
        public var options: [ElicitationOption]
        public var defaultValue: String?

        public init(options: [ElicitationOption], defaultValue: String? = nil) {
            self.options = options
            self.defaultValue = defaultValue
        }
    }

    public struct MultipleChoice: Sendable, Hashable {
        public var options: [ElicitationOption]
        public var minItems: Int?
        public var maxItems: Int?
        public var defaultValue: [String]?

        public init(options: [ElicitationOption], minItems: Int? = nil, maxItems: Int? = nil, defaultValue: [String]? = nil) {
            self.options = options
            self.minItems = minItems
            self.maxItems = maxItems
            self.defaultValue = defaultValue
        }
    }

    public struct Number: Sendable, Hashable {
        public var minimum: Double?
        public var maximum: Double?
        public var defaultValue: Double?

        public init(minimum: Double? = nil, maximum: Double? = nil, defaultValue: Double? = nil) {
            self.minimum = minimum
            self.maximum = maximum
            self.defaultValue = defaultValue
        }
    }

    public struct Integer: Sendable, Hashable {
        public var minimum: Int?
        public var maximum: Int?
        public var defaultValue: Int?

        public init(minimum: Int? = nil, maximum: Int? = nil, defaultValue: Int? = nil) {
            self.minimum = minimum
            self.maximum = maximum
            self.defaultValue = defaultValue
        }
    }

    /// The property name, which is the key of its value in the answer.
    public var name: String
    public var title: String?
    public var description: String?
    public var isRequired: Bool
    public var kind: Kind

    public var id: String { name }

    /// What to call the field: its title, or its name without one.
    public var label: String { title ?? name }

    public init(name: String, title: String? = nil, description: String? = nil, isRequired: Bool = false, kind: Kind) {
        self.name = name
        self.title = title
        self.description = description
        self.isRequired = isRequired
        self.kind = kind
    }

    /// Reads one property schema. Anything it cannot make sense of becomes `.unknown`, so one odd
    /// field never costs the whole form.
    init(name: String, schema: JSONValue, isRequired: Bool) {
        self.name = name
        self.isRequired = isRequired
        title = schema["title"]?.stringValue
        description = schema["description"]?.stringValue
        kind = Self.kind(of: schema)
    }

    private static func kind(of schema: JSONValue) -> Kind {
        guard let type = schema["type"]?.stringValue else { return .unknown(type: "") }
        switch type {
        case "string":
            if let options = titledOptions(schema["oneOf"]) ?? plainOptions(schema["enum"], names: schema["enumNames"]) {
                return .singleChoice(SingleChoice(options: options, defaultValue: schema["default"]?.stringValue))
            }
            return .text(Text(
                format: schema["format"]?.stringValue.map(ElicitationStringFormat.init(rawString:)),
                minLength: count(schema["minLength"]),
                maxLength: count(schema["maxLength"]),
                pattern: schema["pattern"]?.stringValue,
                defaultValue: schema["default"]?.stringValue
            ))
        case "number":
            return .number(Number(
                minimum: schema["minimum"]?.doubleValue,
                maximum: schema["maximum"]?.doubleValue,
                defaultValue: schema["default"]?.doubleValue
            ))
        case "integer":
            return .integer(Integer(
                minimum: schema["minimum"]?.intValue,
                maximum: schema["maximum"]?.intValue,
                defaultValue: schema["default"]?.intValue
            ))
        case "boolean":
            return .boolean(default: schema["default"]?.boolValue)
        case "array":
            let items = schema["items"]
            // Titled items carry no type; MCP names them `anyOf`, and `oneOf` is taken as the same.
            let titled = titledOptions(items?["anyOf"]) ?? titledOptions(items?["oneOf"])
            let typeIsString = items?["type"].map { $0.stringValue == "string" } ?? true
            guard let options = titled ?? (typeIsString ? plainOptions(items?["enum"], names: nil) : nil) else {
                return .unknown(type: type)
            }
            return .multipleChoice(MultipleChoice(
                options: options,
                minItems: count(schema["minItems"]),
                maxItems: count(schema["maxItems"]),
                defaultValue: schema["default"]?.arrayValue?.compactMap(\.stringValue)
            ))
        default:
            return .unknown(type: type)
        }
    }

    /// `[{const, title, description}]`. An option without a value is dropped; one without a title
    /// is named by its value.
    private static func titledOptions(_ value: JSONValue?) -> [ElicitationOption]? {
        guard let list = value?.arrayValue else { return nil }
        return list.compactMap { option in
            guard let value = option["const"]?.stringValue else { return nil }
            return ElicitationOption(value: value, title: option["title"]?.stringValue ?? value, description: option["description"]?.stringValue)
        }
    }

    /// `enum`, with titles from MCP's older `enumNames` when they line up.
    private static func plainOptions(_ value: JSONValue?, names: JSONValue?) -> [ElicitationOption]? {
        guard let values = value?.arrayValue?.compactMap(\.stringValue) else { return nil }
        let titles = names?.arrayValue?.compactMap(\.stringValue)
        let usesTitles = titles?.count == values.count
        return values.enumerated().map { index, value in
            ElicitationOption(value: value, title: usesTitles ? titles![index] : value)
        }
    }

    private static func count(_ value: JSONValue?) -> Int? {
        value?.intValue.flatMap { $0 >= 0 ? $0 : nil }
    }

    /// Whether this field can be given a value at all.
    public var canBeAnswered: Bool {
        switch kind {
        case .unknown: false
        case let .singleChoice(choice): !choice.options.isEmpty
        case let .multipleChoice(choice): !choice.options.isEmpty || (choice.minItems ?? 0) == 0
        case .text, .number, .integer, .boolean: true
        }
    }

    /// The value the form starts with, from the schema's default. Nil when it has none.
    public var defaultValue: ElicitationValue? {
        switch kind {
        case let .text(text): text.defaultValue.map(ElicitationValue.string)
        case let .singleChoice(choice): choice.defaultValue.map(ElicitationValue.string)
        case let .number(number): number.defaultValue.map(ElicitationValue.number)
        case let .integer(integer): integer.defaultValue.map(ElicitationValue.integer)
        case let .boolean(value): value.map(ElicitationValue.bool)
        case let .multipleChoice(choice): choice.defaultValue.map(ElicitationValue.strings)
        case .unknown: nil
        }
    }
}

/// One choice of a single or multiple choice field.
public struct ElicitationOption: Sendable, Hashable, Identifiable {
    /// What is sent back. Show `title`.
    public var value: String
    public var title: String
    public var description: String?

    public var id: String { value }

    public init(value: String, title: String, description: String? = nil) {
        self.value = value
        self.title = title
        self.description = description
    }
}

public enum ElicitationStringFormat: OpenStringEnum {
    case email
    case uri
    /// `YYYY-MM-DD`.
    case date
    /// ISO 8601.
    case dateTime
    case unknown(String)

    public init(rawString: String) {
        switch rawString {
        case "email": self = .email
        case "uri": self = .uri
        case "date": self = .date
        case "date-time": self = .dateTime
        default: self = .unknown(rawString)
        }
    }

    public var rawString: String {
        switch self {
        case .email: "email"
        case .uri: "uri"
        case .date: "date"
        case .dateTime: "date-time"
        case let .unknown(value): value
        }
    }
}

// MARK: - Answer

/// One value of an answer.
public enum ElicitationValue: Sendable, Hashable, Codable {
    case string(String)
    case integer(Int)
    case number(Double)
    case bool(Bool)
    case strings([String])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            self = .strings(try container.decode([String].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .strings(value): try container.encode(value)
        }
    }

    /// An empty string or list is what a form holds for a question nobody answered.
    var isEmpty: Bool {
        switch self {
        case let .string(value): value.isEmpty
        case let .strings(value): value.isEmpty
        case .integer, .number, .bool: false
        }
    }
}

/// The answer to `elicitation/create`.
public enum ElicitationResponse: Sendable, Hashable, Codable {
    /// The user submitted the form, or agreed to open the page (then without content). Agreeing
    /// to open a page does not mean what happens there is done.
    case accept(content: [String: ElicitationValue]?)
    /// The user said no.
    case decline
    /// The user dismissed it without choosing, or it was cancelled for them.
    case cancel

    private enum CodingKeys: String, CodingKey { case action, content }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .action) {
        case "accept": self = .accept(content: container.lenient([String: ElicitationValue].self, forKey: .content))
        case "decline": self = .decline
        default: self = .cancel
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .accept(content):
            try container.encode("accept", forKey: .action)
            try container.encodeIfPresent(content, forKey: .content)
        case .decline:
            try container.encode("decline", forKey: .action)
        case .cancel:
            try container.encode("cancel", forKey: .action)
        }
    }
}

// MARK: - Validation

/// Why a form value cannot be sent. The view words it.
public enum ElicitationProblem: Sendable, Hashable {
    case required
    /// The value is not of the field's type, such as text for a number.
    case wrongType
    /// In Unicode scalars.
    case tooShort(minimum: Int)
    case tooLong(maximum: Int)
    case patternMismatch(pattern: String)
    case invalidFormat(ElicitationStringFormat)
    /// The value, or the first of several, is none of the options.
    case notAnOption(String)
    case notAnInteger
    case belowMinimum(Double)
    case aboveMaximum(Double)
    case tooFewItems(minimum: Int)
    case tooManyItems(maximum: Int)
    /// A field of a kind this client cannot ask; required, it makes the form unanswerable.
    case unsupported
}

extension ElicitationSchema {
    /// Checks `values`, keyed by field name, against the form. Empty when they can be sent.
    /// An empty string or list counts as no answer. Values for names the form does not have are
    /// ignored; `content(for:)` leaves them out.
    public func problems(in values: [String: ElicitationValue]) -> [String: ElicitationProblem] {
        var problems: [String: ElicitationProblem] = [:]
        for field in fields {
            let value = values[field.name].flatMap { $0.isEmpty ? nil : $0 }
            if let problem = field.problem(with: value) { problems[field.name] = problem }
        }
        return problems
    }

    /// What goes out as an accepted answer: the values of known fields, without empty ones, and
    /// numbers in the type their field asks for.
    public func content(for values: [String: ElicitationValue]) -> [String: ElicitationValue] {
        var content: [String: ElicitationValue] = [:]
        for field in fields {
            guard let value = values[field.name], !value.isEmpty else { continue }
            switch (field.kind, value) {
            case (.unknown, _):
                continue
            case let (.integer, .number(number)):
                content[field.name] = Int(exactly: number).map(ElicitationValue.integer) ?? value
            case let (.number, .integer(integer)):
                content[field.name] = .number(Double(integer))
            default:
                content[field.name] = value
            }
        }
        return content
    }
}

extension ElicitationField {
    /// The first thing wrong with `value` for this field, nil when nothing is. `value` is nil for
    /// no answer.
    public func problem(with value: ElicitationValue?) -> ElicitationProblem? {
        if case .unknown = kind {
            return isRequired || value != nil ? .unsupported : nil
        }
        guard let value, !value.isEmpty else { return isRequired ? .required : nil }
        switch kind {
        case let .text(rules):
            guard case let .string(text) = value else { return .wrongType }
            return rules.problem(with: text)
        case let .singleChoice(choice):
            guard case let .string(text) = value else { return .wrongType }
            return choice.options.contains { $0.value == text } ? nil : .notAnOption(text)
        case let .number(range):
            let number: Double
            switch value {
            case let .number(value): number = value
            case let .integer(value): number = Double(value)
            default: return .wrongType
            }
            guard number.isFinite else { return .wrongType }
            if let minimum = range.minimum, number < minimum { return .belowMinimum(minimum) }
            if let maximum = range.maximum, number > maximum { return .aboveMaximum(maximum) }
            return nil
        case let .integer(range):
            let integer: Int
            switch value {
            case let .integer(value): integer = value
            case let .number(value):
                guard let exact = Int(exactly: value) else { return .notAnInteger }
                integer = exact
            default: return .wrongType
            }
            if let minimum = range.minimum, integer < minimum { return .belowMinimum(Double(minimum)) }
            if let maximum = range.maximum, integer > maximum { return .aboveMaximum(Double(maximum)) }
            return nil
        case .boolean:
            guard case .bool = value else { return .wrongType }
            return nil
        case let .multipleChoice(choice):
            guard case let .strings(chosen) = value else { return .wrongType }
            if let stray = chosen.first(where: { value in !choice.options.contains { $0.value == value } }) { return .notAnOption(stray) }
            if let minimum = choice.minItems, chosen.count < minimum { return .tooFewItems(minimum: minimum) }
            if let maximum = choice.maxItems, chosen.count > maximum { return .tooManyItems(maximum: maximum) }
            return nil
        case .unknown:
            return .unsupported
        }
    }
}

extension ElicitationField.Text {
    func problem(with text: String) -> ElicitationProblem? {
        let length = text.unicodeScalars.count
        if let minimum = minLength, length < minimum { return .tooShort(minimum: minimum) }
        if let maximum = maxLength, length > maximum { return .tooLong(maximum: maximum) }
        if let format, !format.accepts(text) { return .invalidFormat(format) }
        // A pattern this engine cannot compile checks nothing; refusing every answer would
        // leave the user stuck on the agent's mistake.
        if let pattern, let expression = try? NSRegularExpression(pattern: pattern),
           expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil
        {
            return .patternMismatch(pattern: pattern)
        }
        return nil
    }
}

extension ElicitationStringFormat {
    /// Whether `text` is in this format. A format this client does not know accepts anything.
    func accepts(_ text: String) -> Bool {
        switch self {
        case .email:
            return text.wholeMatch(of: /[^\s@]+@[^\s@]+\.[^\s@]+/) != nil
        case .uri:
            guard let components = URLComponents(string: text), let scheme = components.scheme else { return false }
            return !scheme.isEmpty
        case .date:
            guard let match = text.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})/),
                  let year = Int(match.1), let month = Int(match.2), let day = Int(match.3)
            else { return false }
            // A day that does not exist, such as February 30, rolls over into the next month.
            let calendar = Calendar(identifier: .gregorian)
            guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return false }
            let resolved = calendar.dateComponents([.year, .month, .day], from: date)
            return resolved.year == year && resolved.month == month && resolved.day == day
        case .dateTime:
            let plain = Date.ISO8601FormatStyle()
            let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            return (try? plain.parse(text)) != nil || (try? fractional.parse(text)) != nil
        case .unknown:
            return true
        }
    }
}
