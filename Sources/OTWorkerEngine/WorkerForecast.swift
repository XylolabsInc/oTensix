// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import OTEngine

struct WorkerForecast: Sendable {
    enum Receiver: Sendable {
        case caller(CheckedContinuation<ForecastResult, any Error>)
        case canceled
    }

    let number: UInt64
    let seriesCount: Int
    let horizon: Int
    var receiver: Receiver
    var cancelSent = false

    var id: String { "r\(number)" }
}
