import XCTest
@testable import LurosCore

final class PackageFileNameTests: XCTestCase {
    func testDistributionTargetsAndEpoch() {
        XCTAssertEqual(PackageFileName.distribution(package: "com.fluoxetine.luros", version: "1.1.2", flavor: "rootless"), "com.fluoxetine.luros-1.1.2-rootless-arm64.deb")
        XCTAssertEqual(PackageFileName.distribution(package: "com.fluoxetine.luros", version: "1.1.2", flavor: "roothide"), "com.fluoxetine.luros-1.1.2-roothide-arm64e.deb")
        XCTAssertEqual(PackageFileName.distribution(package: "example.test", version: "2:1.0", flavor: "rootless"), "example.test-2%3a1.0-rootless-arm64.deb")
        XCTAssertEqual(PackageFileName.legacy(package: "example.test", version: "2:1.0", architecture: "iphoneos-arm64"), "example.test_2%3a1.0_iphoneos-arm64.deb")
    }

    func testRejectsPathsAndUnknownTargets() {
        XCTAssertNil(PackageFileName.distribution(package: "../escape", version: "1", flavor: "rootless"))
        XCTAssertNil(PackageFileName.distribution(package: "example.test", version: "1/escape", flavor: "rootless"))
        XCTAssertNil(PackageFileName.distribution(package: "example.test", version: "1", flavor: "unknown"))
        XCTAssertNil(PackageFileName.distribution(package: "", version: "1", flavor: "roothide"))
        XCTAssertNil(PackageFileName.distribution(package: String(repeating: "a", count: 250), version: "1", flavor: "rootless"))
    }
}
