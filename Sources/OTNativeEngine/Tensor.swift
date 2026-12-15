// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import CTTNN

// The handle is passed across threads as a token and used only on its device thread.
struct TensorHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

public struct Tensor: ~Copyable, Sendable {
    let device: Device
    private var storage: TensorHandle?

    var handle: TensorHandle { storage! }

    init(device: Device, handle: TensorHandle) {
        self.device = device
        storage = handle
    }

    deinit {
        if let storage {
            try? device.release(storage)
        }
    }

    public consuming func free() throws {
        let handle = handle
        storage = nil
        try device.release(handle)
    }

    public borrowing func toFloat32() throws -> [Float] {
        try read(as: otx_dtype(OTX_FLOAT32), element: Float.self)
    }

    public borrowing func toUInt32() throws -> [UInt32] {
        try read(as: otx_dtype(OTX_UINT32), element: UInt32.self)
    }

    private borrowing func read<Element: Sendable>(as dtype: otx_dtype, element: Element.Type) throws -> [Element] {
        try device.call { [handle] _ in
            var count = 0
            try checkStatus(otx_to_host(handle.pointer, dtype, nil, 0, &count))
            return try Array(unsafeUninitializedCapacity: count) { buffer, initialized in
                try checkStatus(otx_to_host(handle.pointer, dtype, buffer.baseAddress, buffer.count, &initialized))
            }
        }
    }
}
