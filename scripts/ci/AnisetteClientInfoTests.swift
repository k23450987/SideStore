import Foundation

@main
struct AnisetteClientInfoTests {
    static func main() {
        let legacy = "<TestModel> <macOS;26.0;Build> <Client/1.0>"
        let compatible = "<TestModel> <Mac OS X;26.0;Build> <Client/1.0>"
        let custom = "<TestModel> <iOS;18.7;Build> <custom-macOS;value>"
        func header(_ value: String) -> String {
            AnisetteClientInfo.forRequest(value, fallback: legacy)
        }

        precondition(header("") == compatible)
        precondition(header(legacy) == compatible)
        precondition(header(compatible) == compatible)
        precondition(header(custom) == custom)
        precondition(header(legacy + legacy) == compatible + compatible)
        precondition(header(header(legacy)) == compatible)
        print("Anisette client info tests passed")
    }
}
