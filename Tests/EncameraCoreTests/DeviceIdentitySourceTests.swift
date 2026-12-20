import XCTest
@testable import EncameraCore

final class DeviceIdentitySourceTests: XCTestCase {

    /// Readers that record which ones were asked, returning fixed values.
    private final class Readers {
        var unameCalls = 0
        var sysctlNames: [String] = []
        var systemNameCalls = 0
        var hwModel: String? = "Mac16,8"

        func source(_ platform: VaultLockPolicy.Platform) -> DeviceIdentitySource {
            DeviceIdentitySource(
                platform: platform,
                unameMachine: { self.unameCalls += 1; return "arm64" },
                sysctlString: { name in
                    self.sysctlNames.append(name)
                    return name == "hw.model" ? self.hwModel : nil
                },
                systemDeviceName: { self.systemNameCalls += 1; return "iPad" }
            )
        }
    }

    func testCatalystUsesHWModel() {
        let readers = Readers()

        XCTAssertEqual(readers.source(.macCatalyst).machineIdentifier, "Mac16,8")
        XCTAssertEqual(readers.sysctlNames, ["hw.model"])
        XCTAssertEqual(readers.unameCalls, 0)
    }

    func testCatalystFallsBackToUnameWhenHWModelIsUnreadable() {
        let readers = Readers()
        readers.hwModel = nil

        XCTAssertEqual(readers.source(.macCatalyst).machineIdentifier, "arm64")
    }

    func testIOSUsesUnameMachine() {
        let readers = Readers()
        let source = DeviceIdentitySource(
            platform: .iOS,
            unameMachine: { readers.unameCalls += 1; return "iPhone16,1" },
            sysctlString: { readers.sysctlNames.append($0); return "D83AP" },
            systemDeviceName: { "iPhone" }
        )

        XCTAssertEqual(source.machineIdentifier, "iPhone16,1")
        XCTAssertEqual(readers.unameCalls, 1)
        XCTAssertEqual(readers.sysctlNames, [])
    }

    func testIOSDeviceNameIsTheSystemName() {
        let readers = Readers()

        XCTAssertEqual(readers.source(.iOS).deviceName, "iPad")
        XCTAssertEqual(readers.systemNameCalls, 1)
        XCTAssertEqual(readers.sysctlNames, [])
    }

    func testCatalystDeviceNameIsMacFamily() {
        let readers = Readers()
        let expected: [String?: String] = [
            "MacBookPro18,3": "MacBook Pro",
            "MacBookAir10,1": "MacBook Air",
            "Macmini9,1": "Mac mini",
            "iMac21,1": "iMac",
            "Mac16,8": "Mac",
            "Mac14,2": "Mac",
            "iMacPro1,1": "Mac",
            "": "Mac",
            nil: "Mac"
        ]

        for (hwModel, name) in expected {
            readers.hwModel = hwModel
            XCTAssertEqual(readers.source(.macCatalyst).deviceName, name, "hw.model \(String(describing: hwModel))")
        }
        // Never the placeholder UIKit name ("iPad") on a Mac.
        XCTAssertEqual(readers.systemNameCalls, 0)
    }

    func testMacIdentifierIsNotInTheModelMapping() {
        XCTAssertNil(DeviceModelMapping.modelName(for: "Mac16,8"))
    }

    #if os(macOS) || targetEnvironment(macCatalyst)
    /// The real `sysctlbyname("hw.model")` read, natively on the Mac that runs
    /// `swift test` (or the Catalyst test host).
    func testRealHWModelReadReturnsAMacIdentifier() throws {
        let model = try XCTUnwrap(SystemDeviceReaders.sysctlString("hw.model"))

        XCTAssertFalse(model.isEmpty)
        XCTAssertTrue(
            model.range(of: #"^(Mac|MacBook|MacBookPro|MacBookAir|Macmini|MacPro|iMac|iMacPro|VirtualMac)\d+,\d+$"#,
                        options: .regularExpression) != nil,
            "Unexpected hw.model \(model)"
        )
        XCTAssertNil(SystemDeviceReaders.sysctlString("hw.no-such-value"))
    }
    #endif
}
