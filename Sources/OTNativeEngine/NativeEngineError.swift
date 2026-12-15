// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import CTTNN

public enum NativeEngineError: Error, CustomStringConvertible {
    case shim(status: Int32, message: String)
    case invalidRegionSize
    case missingHandle
    case closed
    case wrongDevice

    public var description: String {
        switch self {
        case .shim(_, let message): message
        case .invalidRegionSize: "device region sizes must be nonnegative"
        case .missingHandle: "the shim returned success without a handle"
        case .closed: "the device is closed"
        case .wrongDevice: "tensor inputs must belong to this device"
        }
    }
}

func checkStatus(_ status: Int32) throws {
    if status != 0 {
        throw NativeEngineError.shim(status: status, message: String(cString: otx_last_error()))
    }
}
