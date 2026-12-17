import Testing

@testable import TributariesKit

private let schema: JSONValue = [
    "type": "object",
    "additionalProperties": false,
    "properties": [
        "volume": ["type": "number", "minimum": 0, "maximum": 1, "default": 0.5],
        "ticks": ["type": "integer", "enum": [0, 1, 2], "default": 2],
        "rate": ["type": "number", "exclusiveMinimum": 0, "default": 60],
        "label": ["type": ["string", "null"], "default": nil],
        "loud": ["type": "boolean", "default": false],
    ],
]

private func errorMessage(_ text: String) -> String? {
    do {
        _ = try parseConfig(schema: schema, text: text)
        return nil
    } catch {
        return (error as? ConfigError)?.description
    }
}

struct ConfigTests {
    @Test func fillsInDefaults() throws {
        let config = try parseConfig(schema: schema, text: "{\"volume\": 0.25}")
        #expect(config == ["volume": 0.25, "ticks": 2, "rate": 60, "label": nil, "loud": false])
    }

    @Test func emptyTextIsAnEmptyObject() throws {
        #expect(try parseConfig(schema: schema, text: "  ")["volume"] == 0.5)
    }

    @Test func checksBoundsAndTypes() {
        #expect(errorMessage("{\"volume\": 3}") == "volume: 3 is greater than the maximum of 1")
        #expect(errorMessage("{\"volume\": -1}") == "volume: -1 is less than the minimum of 0")
        #expect(errorMessage("{\"rate\": 0}") == "rate: 0 must be greater than 0")
        #expect(errorMessage("{\"ticks\": 1.5}") == "ticks: 1.5 is not of type integer")
        #expect(errorMessage("{\"ticks\": 3}") == "ticks: 3 is not one of 0, 1, 2")
        #expect(errorMessage("{\"loud\": 1}") == "loud: 1 is not of type boolean")
        #expect(errorMessage("{\"volume\": \"high\"}") == "volume: \"high\" is not of type number")
        #expect(errorMessage("{\"label\": \"hi\"}") == nil)
    }

    @Test func aWholeNumberIsAnIntegerAndANumber() {
        #expect(errorMessage("{\"ticks\": 1.0}") == nil)
        #expect(errorMessage("{\"volume\": 1}") == nil)
    }

    @Test func refusesUnknownSettingsNamingTheKnownOnes() {
        #expect(errorMessage("{\"colour\": 1}") == "colour is not a setting; the settings are label, loud, rate, ticks, volume")
    }

    @Test func refusesWhatIsNotAJSONObject() {
        #expect(errorMessage("{volume: 1}") == "Configuration is not valid JSON")
        #expect(errorMessage("[1]") == "Configuration must be a JSON object")
    }

    @Test func reportsEveryProblemAtOnce() {
        #expect(errorMessage("{\"volume\": 3, \"ticks\": 7}") == "ticks: 7 is not one of 0, 1, 2; volume: 3 is greater than the maximum of 1")
    }

    @Test func checkSchemaRefusesKeywordsItCannotEnforce() {
        #expect(throws: ConfigError.self) {
            try checkSchema(["type": "object", "properties": ["name": ["type": "string", "pattern": "^a"]]])
        }
    }

    @Test func checkSchemaRefusesDefaultsThatDoNotFit() {
        #expect(throws: ConfigError.self) {
            try checkSchema(["type": "object", "properties": ["n": ["type": "number", "maximum": 1, "default": 2]]])
        }
    }

    @Test func serializesWholeNumbersAsIntegers() {
        #expect(JSONValue.object(["a": 30.0, "b": 0.5, "c": "x"]).serialized() == "{\"a\":30,\"b\":0.5,\"c\":\"x\"}")
    }
}
