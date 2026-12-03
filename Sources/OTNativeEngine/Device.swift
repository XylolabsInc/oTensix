// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

import CTTNN

public struct DeviceInfo: Sendable {
    public let arch: String
    public let gridX: UInt32
    public let gridY: UInt32
    public let dramBanks: UInt32
    public let l1Bytes: UInt32
    public let simulator: Bool
}

/// A device whose calls, including tensor destruction, run on its dedicated host thread.
public final class Device: Sendable {
    private final class State: @unchecked Sendable {
        // Only the device thread reads or writes this handle.
        var handle: OpaquePointer?

        init(_ handle: OpaquePointer) {
            self.handle = handle
        }
    }

    private let thread: DeviceThread
    private let state: State

    public init(id: Int32 = 0, l1SmallSize: Int = 24 * 1024, traceRegionSize: Int = 0) throws {
        guard l1SmallSize >= 0, traceRegionSize >= 0 else {
            throw NativeEngineError.invalidRegionSize
        }
        let thread = DeviceThread()
        state = try thread.call {
            var handle: OpaquePointer?
            try checkStatus(otx_open(id, l1SmallSize, traceRegionSize, &handle))
            guard let handle else { throw NativeEngineError.missingHandle }
            return State(handle)
        }
        self.thread = thread
    }

    deinit {
        try? close()
    }

    /// Close explicitly to receive errors. Live tensors keep the device open.
    public func close() throws {
        try thread.call { [state] in
            if let handle = state.handle {
                try checkStatus(otx_close(handle))
                state.handle = nil
            }
        }
    }

    public func info() throws -> DeviceInfo {
        try call { handle in
            var properties = otx_device_properties()
            try checkStatus(otx_device_info(handle, &properties))
            let arch = withUnsafeBytes(of: properties.arch) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            return DeviceInfo(
                arch: arch, gridX: properties.grid_x, gridY: properties.grid_y,
                dramBanks: properties.dram_banks, l1Bytes: properties.l1_bytes, simulator: properties.simulator
            )
        }
    }

    func call<Value: Sendable>(_ body: @escaping @Sendable (OpaquePointer) throws -> Value) throws -> Value {
        try thread.call { [state] in
            guard let handle = state.handle else { throw NativeEngineError.closed }
            return try body(handle)
        }
    }

    func makeTensor(
        _ body: @escaping @Sendable (OpaquePointer, inout OpaquePointer?) -> Int32
    ) throws -> Tensor {
        let handle = try call { device in
            var result: OpaquePointer?
            try checkStatus(body(device, &result))
            guard let result else { throw NativeEngineError.missingHandle }
            return TensorHandle(pointer: result)
        }
        return Tensor(device: self, handle: handle)
    }

    func release(_ handle: TensorHandle) throws {
        try call { _ in
            try checkStatus(otx_free(handle.pointer))
        }
    }
}
