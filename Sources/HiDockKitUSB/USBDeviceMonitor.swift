// © 2026 High Gain Design. All rights reserved.

import Foundation
import IOKit
import IOKit.usb
import HiDockKit

// Non-capturing C callbacks for IOKit notifications
private func ioKitMatchCallback(refcon: UnsafeMutableRawPointer?, iterator: io_iterator_t) {
    guard let refcon else { return }
    let monitor = Unmanaged<USBDeviceMonitor>.fromOpaque(refcon).takeUnretainedValue()
    monitor.drainIterator(iterator, isConnect: true)
}

private func ioKitRemoveCallback(refcon: UnsafeMutableRawPointer?, iterator: io_iterator_t) {
    guard let refcon else { return }
    let monitor = Unmanaged<USBDeviceMonitor>.fromOpaque(refcon).takeUnretainedValue()
    monitor.drainIterator(iterator, isConnect: false)
}

/// Enumerates and observes the same IOKit USB device services. An entry ID lasts
/// for one attachment, even when another recorder later occupies the same port.
public final class USBDeviceMonitor: @unchecked Sendable {
    public struct USBDevice: Identifiable, Hashable, Sendable {
        public let id: UInt64
        public let vendorID: UInt16
        public let productID: UInt16
        public let locationID: UInt32
        public let address: UInt8
        public var model: HiDockModel { HiDockModel.from(vendorID: vendorID, productID: productID) }
        public var displayLabel: String {
            "\(model.rawValue) · USB \(String(format: "%08X", locationID))"
        }

        public init(vendorID: UInt16, productID: UInt16, id: UInt64, locationID: UInt32, address: UInt8) {
            self.vendorID = vendorID
            self.productID = productID
            self.id = id
            self.locationID = locationID
            self.address = address
        }

        /// A model-only descriptor for legacy callers. A connection using it
        /// requires exactly one attached recorder with the requested VID/PID.
        public init(vendorID: UInt16, productID: UInt16) {
            self.init(vendorID: vendorID, productID: productID, id: 0, locationID: 0, address: 0)
        }
    }

    public typealias DeviceCallback = @Sendable (USBDevice) -> Void

    private var notifyPort: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var attached: [USBDevice.ID: USBDevice] = [:]
    private var onConnect: DeviceCallback?
    private var onDisconnect: DeviceCallback?
    private let queue = DispatchQueue(label: "com.hidock.usb-monitor")
    private let queueKey = DispatchSpecificKey<Bool>()

    public init() {
        queue.setSpecific(key: queueKey, value: true)
    }

    /// A metadata-only snapshot. No interfaces are opened or claimed.
    public static func findConnectedDevices() -> [USBDevice] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator)
                == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [USBDevice] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let id = entryID(service), let recorder = device(service, id: id) {
                found.append(recorder)
            }
        }
        return found.sorted { ($0.locationID, $0.id) < ($1.locationID, $1.id) }
    }

    public func start(onConnect: @escaping DeviceCallback, onDisconnect: @escaping DeviceCallback) {
        onQueue {
            stopMonitoring()
            guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
            self.onConnect = onConnect
            self.onDisconnect = onDisconnect
            notifyPort = port
            IONotificationPortSetDispatchQueue(port, queue)
            register(port, isConnect: false)
            register(port, isConnect: true)
        }
    }

    public func stop() { onQueue { stopMonitoring() } }

    deinit { stop() }

    private func onQueue(_ operation: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            operation()
        } else {
            queue.sync(execute: operation)
        }
    }

    private func stopMonitoring() {
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
        for iter in iterators { IOObjectRelease(iter) }
        iterators.removeAll()
        attached.removeAll()
        onConnect = nil
        onDisconnect = nil
    }

    private func register(_ port: IONotificationPortRef, isConnect: Bool) {
        var iterator: io_iterator_t = 0
        let callback: IOServiceMatchingCallback
        if isConnect {
            callback = ioKitMatchCallback
        } else {
            callback = ioKitRemoveCallback
        }
        let result = IOServiceAddMatchingNotification(
            port,
            isConnect ? kIOFirstMatchNotification : kIOTerminatedNotification,
            IOServiceMatching("IOUSBHostDevice"),
            callback,
            Unmanaged.passUnretained(self).toOpaque(),
            &iterator
        )
        guard result == KERN_SUCCESS else { return }
        iterators.append(iterator)
        drainIterator(iterator, isConnect: isConnect)
    }

    fileprivate func drainIterator(_ iterator: io_iterator_t, isConnect: Bool) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let id = Self.entryID(service) else { continue }
            if isConnect, let recorder = Self.device(service, id: id) {
                attached[id] = recorder
                onConnect?(recorder)
            } else if !isConnect, let recorder = attached.removeValue(forKey: id) ?? Self.device(service, id: id) {
                // Terminated services may no longer expose their USB properties.
                onDisconnect?(recorder)
            }
        }
    }

    private static func entryID(_ service: io_service_t) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS ? id : nil
    }

    private static func device(_ service: io_service_t, id: UInt64) -> USBDevice? {
        func property(_ key: String) -> NSNumber? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber
        }
        guard let vid = property(kUSBVendorID)?.uint16Value,
              let pid = property(kUSBProductID)?.uint16Value,
              DeviceConstants.allDeviceIDs.contains(where: { $0.vendorID == vid && $0.productID == pid }),
              let location = property("locationID")?.uint32Value,
              let address = (property("USB Address") ?? property("kUSBAddress"))?.uint8Value else { return nil }
        return USBDevice(vendorID: vid, productID: pid, id: id, locationID: location, address: address)
    }
}
