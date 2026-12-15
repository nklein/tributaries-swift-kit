/// Checking a configuration against a factory's JSON Schema.
///
/// No JSON Schema library is used: this checks the keywords that configuration
/// schemas need (`type`, `properties`, `additionalProperties: false`, `enum`,
/// `minimum`, `maximum`, `exclusiveMinimum`, `exclusiveMaximum`, `default`, and
/// `description`). `checkSchema` refuses any other keyword, so a schema can't
/// promise a rule that nothing enforces.

/// The configuration is not valid JSON or doesn't fit the schema.
public struct ConfigError: Error, CustomStringConvertible, Equatable {
    public var description: String
    public init(_ description: String) { self.description = description }
}

private let supportedKeywords: Set<String> = [
    "type", "properties", "additionalProperties", "enum", "minimum", "maximum",
    "exclusiveMinimum", "exclusiveMaximum", "default", "description", "title",
]

/// Throws if the schema uses keywords this checker doesn't support, or if its
/// defaults don't fit it. Called when a host starts, so mistakes show up early.
public func checkSchema(_ schema: JSONValue) throws {
    try checkKeywords(schema, at: "")
    do {
        _ = try parseConfig(schema: schema, text: "{}")
    } catch let error as ConfigError {
        throw ConfigError("Schema defaults don't fit the schema: \(error)")
    }
}

private func checkKeywords(_ schema: JSONValue, at path: String) throws {
    guard let fields = schema.objectValue else {
        throw ConfigError("schema\(path) is not an object")
    }
    for key in fields.keys where !supportedKeywords.contains(key) {
        throw ConfigError("schema\(path) uses \(key), which this checker doesn't support")
    }
    if let additional = fields["additionalProperties"], additional != .bool(false) {
        throw ConfigError("schema\(path): only additionalProperties: false is supported")
    }
    for (name, property) in fields["properties"]?.objectValue ?? [:] {
        try checkKeywords(property, at: "\(path).\(name)")
    }
}

/// Parses a JSON configuration, fills in the schema's defaults, and checks it.
/// Throws `ConfigError`, so the caller can leave the old configuration in place.
public func parseConfig(schema: JSONValue?, text: String) throws -> [String: JSONValue] {
    let value: JSONValue
    if text.allSatisfy(\.isWhitespace) {
        value = [:]
    } else {
        do {
            value = try JSONValue.parse(text)
        } catch {
            throw ConfigError("Configuration is not valid JSON")
        }
    }
    guard case let .object(config) = value else {
        throw ConfigError("Configuration must be a JSON object")
    }
    guard let schema else { return config }

    let filled = withDefaults(schema, config)
    var errors: [String] = []
    check(.object(filled), against: schema, at: "", errors: &errors)
    if !errors.isEmpty {
        throw ConfigError(errors.sorted().joined(separator: "; "))
    }
    return filled
}

private func withDefaults(_ schema: JSONValue, _ value: [String: JSONValue]) -> [String: JSONValue] {
    var result = value
    for (name, property) in schema["properties"]?.objectValue ?? [:] {
        if result[name] == nil, let fallback = property["default"] {
            result[name] = fallback
        }
        if case let .object(nested)? = result[name], property["type"] == "object" {
            result[name] = .object(withDefaults(property, nested))
        }
    }
    return result
}

private func check(_ value: JSONValue, against schema: JSONValue, at path: String, errors: inout [String]) {
    let prefix = path.isEmpty ? "" : "\(path.dropFirst()): "

    if let allowed = schema["type"] {
        let names: [String] = switch allowed {
        case let .string(name): [name]
        case let .array(items): items.compactMap(\.stringValue)
        default: []
        }
        let actual = value.schemaType
        let fits = names.contains(actual) || (actual == "integer" && names.contains("number"))
        if !fits {
            errors.append("\(prefix)\(value.serialized()) is not of type \(names.joined(separator: " or "))")
            return
        }
    }

    if case let .array(options)? = schema["enum"], !options.contains(value) {
        let listed = options.map { $0.serialized() }.joined(separator: ", ")
        errors.append("\(prefix)\(value.serialized()) is not one of \(listed)")
    }

    if let n = value.doubleValue {
        let number = value.serialized()
        if let min = schema["minimum"]?.doubleValue, n < min {
            errors.append("\(prefix)\(number) is less than the minimum of \(JSONValue.number(min).serialized())")
        }
        if let max = schema["maximum"]?.doubleValue, n > max {
            errors.append("\(prefix)\(number) is greater than the maximum of \(JSONValue.number(max).serialized())")
        }
        if let min = schema["exclusiveMinimum"]?.doubleValue, n <= min {
            errors.append("\(prefix)\(number) must be greater than \(JSONValue.number(min).serialized())")
        }
        if let max = schema["exclusiveMaximum"]?.doubleValue, n >= max {
            errors.append("\(prefix)\(number) must be less than \(JSONValue.number(max).serialized())")
        }
    }

    if case let .object(fields) = value {
        let properties = schema["properties"]?.objectValue ?? [:]
        for (name, field) in fields {
            if let property = properties[name] {
                check(field, against: property, at: "\(path).\(name)", errors: &errors)
            } else if schema["additionalProperties"] == .bool(false) {
                errors.append("\(prefix)\(name) is not a setting; the settings are \(properties.keys.sorted().joined(separator: ", "))")
            }
        }
    }
}
