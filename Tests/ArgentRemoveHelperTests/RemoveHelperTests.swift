import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentRemoveHelper

@Suite struct RemoveHelperTests {
    @Test func theFolderTheHelperServesIsTheBridges() {
        #expect(RemovalFolder.engineFile == "engine.json" && RemovalFolder.prepareFile == "prepare.json")
    }
}
