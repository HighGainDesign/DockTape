// © 2026 High Gain Design. All rights reserved.

import Foundation
import CLibUSB
import HiDockKit

/// Real USB connection to a HiDock device using libusb-1.0.
/// This matches the approach used by all working HiDock tools
/// (pyusb, node-usb — both libusb backends).
public final class USBConnection: DeviceTransport, @unchecked Sendable {
    private var context: OpaquePointer?      // libusb_context*
    private var handle: OpaquePointer?       // libusb_device_handle*
    private let target: USBDeviceMonitor.USBDevice
    private let interfaceNum: Int32 = 0
    private let ioQueue = DispatchQueue(label: "com.hidock.usb-io")
    private let timeoutMs: UInt32 = 5000     // 5 second timeout

    // USB bulk transfer endpoints (macOS-specific, not in cross-platform DeviceConstants)
    private static let bulkOutEndpoint: UInt8 = 0x01
    private static let bulkInEndpoint: UInt8 = 0x82

    public init(device: USBDeviceMonitor.USBDevice) {
        target = device
    }

    public convenience init(vendorID: UInt16, productID: UInt16) {
        self.init(device: .init(vendorID: vendorID, productID: productID))
    }

    private func openSelectedDevice(_ context: OpaquePointer?) throws -> OpaquePointer {
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(context, &list)
        guard count >= 0, let list else { throw TransportError.deviceNotFound }
        defer { libusb_free_device_list(list, 1) }

        // Resolve the registry entry after taking the libusb snapshot. A stale
        // selection cannot silently follow another recorder to the same port.
        let matches = USBDeviceMonitor.findConnectedDevices().filter {
            $0.vendorID == target.vendorID && $0.productID == target.productID &&
                (target.id == 0 || $0.id == target.id)
        }
        guard let selected = matches.first else { throw TransportError.deviceNotFound }
        guard matches.count == 1 else {
            throw TransportError.openFailed("Several matching recorders are connected. Select a specific recorder.")
        }

        // Darwin libusb uses the high byte of locationID for its bus number.
        // USB addresses are unique on a bus, including behind external hubs.
        var candidates: [OpaquePointer] = []
        for index in 0..<count {
            guard let device = list[index],
                  libusb_get_bus_number(device) == UInt8(selected.locationID >> 24),
                  libusb_get_device_address(device) == selected.address else { continue }
            var descriptor = libusb_device_descriptor()
            if libusb_get_device_descriptor(device, &descriptor) == 0,
               descriptor.idVendor == selected.vendorID, descriptor.idProduct == selected.productID {
                candidates.append(device)
            }
        }
        guard let device = candidates.first, candidates.count == 1 else { throw TransportError.deviceNotFound }
        var handle: OpaquePointer?
        let result = libusb_open(device, &handle)
        guard result == 0, let handle else {
            throw TransportError.openFailed("Could not open \(selected.displayLabel) (USB error \(result)).")
        }
        return handle
    }

    /// Open the device, detach kernel driver if needed, claim interface.
    public func open() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.ioQueue.async {
                guard self.handle == nil else { continuation.resume(); return }
                // Init libusb
                var ctx: OpaquePointer?
                let initResult = libusb_init(&ctx)
                guard initResult == 0 else {
                    continuation.resume(throwing: TransportError.openFailed("libusb_init failed: \(initResult)"))
                    return
                }
                do {
                    self.handle = try self.openSelectedDevice(ctx)
                    self.context = ctx
                } catch {
                    libusb_exit(ctx)
                    continuation.resume(throwing: error)
                    return
                }

                // Auto-detach kernel driver when claiming (works cross-platform;
                // on macOS this enables IOKit device seize)
                let autoDetach = libusb_set_auto_detach_kernel_driver(self.handle, 1)
                print("    auto_detach_kernel_driver: \(autoDetach)")

                // Try set_configuration first (like midock does).
                // On macOS this can fail — not fatal, claim_interface is what matters.
                let configResult = libusb_set_configuration(self.handle, 1)
                print("    set_configuration: \(configResult)")

                // Claim interface
                let claimResult = libusb_claim_interface(self.handle, self.interfaceNum)
                if claimResult != 0 {
                    print("    claim_interface failed: \(claimResult)")
                    print("")
                    print("    On macOS, grant USB access to your terminal app:")
                    print("    System Settings → Privacy & Security → USB")
                    print("    (Add Terminal.app or your IDE)")
                    print("")
                    print("    Also try: unplug/replug device, close HiNotes browser tab")
                    libusb_close(self.handle)
                    self.handle = nil
                    libusb_exit(ctx)
                    self.context = nil
                    continuation.resume(throwing: TransportError.openFailed("libusb_claim_interface failed: \(claimResult)"))
                    return
                }

                continuation.resume()
            }
        }
    }

    public func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.ioQueue.async {
                guard let handle = self.handle else {
                    continuation.resume(throwing: TransportError.deviceDisconnected)
                    return
                }
                var transferred: Int32 = 0
                let result = data.withUnsafeBytes { rawBuffer -> Int32 in
                    guard let ptr = rawBuffer.baseAddress else { return -1 }
                    return libusb_bulk_transfer(
                        handle,
                        Self.bulkOutEndpoint,
                        UnsafeMutablePointer(mutating: ptr.assumingMemoryBound(to: UInt8.self)),
                        Int32(rawBuffer.count),
                        &transferred,
                        self.timeoutMs
                    )
                }
                if result == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: TransportError.writeFailed(result))
                }
            }
        }
    }

    public func receive(maxLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            self.ioQueue.async {
                guard let handle = self.handle else {
                    continuation.resume(throwing: TransportError.deviceDisconnected)
                    return
                }
                var buffer = [UInt8](repeating: 0, count: maxLength)
                var transferred: Int32 = 0
                let result = libusb_bulk_transfer(
                    handle,
                    Self.bulkInEndpoint,
                    &buffer,
                    Int32(maxLength),
                    &transferred,
                    self.timeoutMs
                )
                if result == 0 || result == LIBUSB_ERROR_TIMEOUT.rawValue {
                    // Timeout with some data is OK for streaming
                    if transferred > 0 {
                        continuation.resume(returning: Data(buffer.prefix(Int(transferred))))
                    } else if result == LIBUSB_ERROR_TIMEOUT.rawValue {
                        continuation.resume(throwing: TransportError.readTimeout)
                    } else {
                        continuation.resume(returning: Data())
                    }
                } else {
                    continuation.resume(throwing: TransportError.readFailed(result))
                }
            }
        }
    }

    public func close() async {
        // Dispatch through ioQueue to serialize with in-flight send/receive operations
        ioQueue.sync {
            if let h = handle {
                libusb_release_interface(h, interfaceNum)
                libusb_close(h)
                handle = nil
            }
            if let ctx = context {
                libusb_exit(ctx)
                context = nil
            }
        }
    }
}
