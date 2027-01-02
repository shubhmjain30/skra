import Foundation
@testable import Skra
import Testing

extension AppTests {
    @Test("Checking for updates offers the download only when there is a newer version")
    func updateResult() {
        let latest = Result<Data, any Error>.success(Data(#"{"tag_name": "v0.2.0"}"#.utf8))
        let newer = clicking("Open Download Page") { AppDelegate.presentUpdateResult(latest, current: "0.1.2") }
        #expect(newer.result)
        #expect(newer.alertText?.contains("0.2.0 is available") == true)

        let same = clicking("OK") { AppDelegate.presentUpdateResult(latest, current: "0.2.0") }
        #expect(!same.result)
        #expect(same.alertText?.contains("up to date") == true)

        let offline = clicking("OK") {
            AppDelegate.presentUpdateResult(.failure(URLError(.notConnectedToInternet)), current: "0.1.2")
        }
        #expect(!offline.result)
        #expect(offline.alertText?.contains("Could not check") == true)
    }
}
