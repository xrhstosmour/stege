import Testing

@testable import StegeCore

struct TOMLReaderTests {
    @Test(arguments: [
        ("[a]\nlist = [\"x\", \"y\"]\n", ["x", "y"]),
        ("[a]\nlist = []\n", []),
        ("[a]\nother = 1\n", []),
        ("", []),
        ("[a]\nlist = [\n  \"x\", # first\n  'y',\n]\nafter = 1\n", ["x", "y"]),
        ("[a]\nlist = [\"has ] and # inside\"]\n", ["has ] and # inside"]),
        ("[a]\n# list = [\"x\"]\nlist = [\"y\"]\n", ["y"]),
        ("[b]\nlist = [\"x\"]\n[a]\nlist = [\"y\"]\n", ["y"]),
        ("[b]\nlist = [\"x\"]\n[a]\nother = 1\n", []),
    ])
    func theListInTheNamedTableIsRead(text: String, expected: [String]) {
        #expect(TOMLReader.strings(in: text, key: "a.list") == expected)
    }

    @Test func aTopLevelKeyIsReadOnlyBeforeTheFirstTable() {
        let text = "list = [\"x\"]\n[a]\nlist = [\"y\"]\n"
        #expect(TOMLReader.strings(in: text, key: "list") == ["x"])
    }

    /// The writer's escaping and the reader's unescaping are one contract,
    /// a name that does not survive the round trip is hidden under the wrong
    /// spelling and never matches.
    @Test func whatTheWriterEscapesComesBackUnchanged() {
        let list = ["Bob's \"App\"", "back\\slash", "plain"]
        let text = TOMLWriter.setting(
            "[a]\n", key: "a.list", rawValue: RevealFilter.tomlArray(list))
        #expect(TOMLReader.strings(in: text, key: "a.list") == list)
    }
}
