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
        testPendingLogin()
    }

    static func testPendingLogin() {
        let id = UUID()
        let encoded = withUnsafeBytes(of: id.uuid) { Data($0).base64EncodedString() }
        let server = URL(string: "https://second.invalid")!
        let original = AnisetteState(identifier: encoded, provisioning: Data([1]).base64EncodedString(),
                                     server: "https://first.invalid", acceptedLegacyServer: nil,
                                     onDevice: false, rotationDisabled: false, serverList: "list")
        let cancelled = AnisetteUpdate(original)
        precondition(cancelled.deviceID == id && cancelled.changes(ifCurrent: original) == nil)
        cancelled.select(server)
        cancelled.acceptLegacyServer(server)
        cancelled.provision(Data([2]))
        // Dropping an attempt does not affect a subsequent login or an existing session.
        let login = AnisetteUpdate(original)
        precondition(login.state == original && login.deviceID == id)
        precondition(login.state.server != server.absoluteString && login.state.acceptedLegacyServer == nil)
        login.select(server)
        login.provision(Data([3]))
        login.provision(nil)
        var expected = original
        expected.server = server.absoluteString
        expected.provisioning = Data([3]).base64EncodedString()
        precondition(login.changes(ifCurrent: original) == expected)
        precondition(login.changes(ifCurrent: expected) == nil)
        precondition(cancelled.changes(ifCurrent: expected) == nil)
        var edited = original
        edited.server = "https://user-selected.invalid"
        precondition(login.changes(ifCurrent: edited) == nil)
        edited = original
        edited.provisioning = Data([4]).base64EncodedString()
        precondition(login.changes(ifCurrent: edited) == nil)

        let local = AnisetteState(identifier: nil, provisioning: nil, server: original.server,
                                  acceptedLegacyServer: nil, onDevice: true, rotationDisabled: true, serverList: "list")
        let first = AnisetteUpdate(local)
        first.provision(Data([5]))
        precondition(local.identifier == nil && local.provisioning == nil)
        let saved = first.changes(ifCurrent: local)!
        precondition(saved.identifier == first.deviceID.uuidString && saved.deviceID == first.deviceID)
        precondition(saved.onDevice && saved.rotationDisabled && saved.server == original.server)
        precondition(AnisetteUpdate(saved).changes(ifCurrent: saved) == nil)
        print("Login isolation passed: discarded, accepted, superseded and on-device settings")
    }
}
