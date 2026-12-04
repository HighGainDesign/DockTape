// © 2026 High Gain Design. All rights reserved.
import XCTest
@testable import HiDockKit

final class DeviceConstantsTests: XCTestCase {
    func testObservedP1MiniUSBIdentityIsRecognized() {
        // Read from a physical P1 Mini's USB descriptor on macOS.
        let vendor: UInt16 = 0x3887, product: UInt16 = 0x2041
        XCTAssertTrue(DeviceConstants.allDeviceIDs.contains { $0.vendorID == vendor && $0.productID == product },
                      "USB discovery must include the physical P1 Mini identity")
        XCTAssertEqual(HiDockModel.from(vendorID: vendor, productID: product), .p1Mini)
    }

    func testExistingUSBIdentitiesRemainRecognized() {
        let known: [(UInt16, UInt16, HiDockModel)] = [
            (0x10D6, 0xB00C, .h1), (0x10D6, 0xB00D, .h1e),
            (0x10D6, 0xB00E, .p1), (0x10D6, 0xB00F, .p1Mini),
            (0x388F, 0x0100, .p1), (0x388F, 0x0101, .p1Mini),
            (0x388F, 0x0102, .h1), (0x388F, 0x0103, .h1e),
            (0x388F, 0x0240, .p1), (0x388F, 0x0241, .p1Mini),
        ]
        for (vendor, product, model) in known {
            XCTAssertTrue(DeviceConstants.allDeviceIDs.contains { $0.vendorID == vendor && $0.productID == product })
            XCTAssertEqual(HiDockModel.from(vendorID: vendor, productID: product), model)
        }
    }

    func testP1MiniIdentityDoesNotClaimOtherVendorProductPairs() {
        for (vendor, product) in [(UInt16(0x3887), UInt16(0x2040)), (0x3886, 0x2041)] {
            XCTAssertFalse(DeviceConstants.allDeviceIDs.contains { $0.vendorID == vendor && $0.productID == product })
            XCTAssertEqual(HiDockModel.from(vendorID: vendor, productID: product), .unknown)
        }
    }
}
