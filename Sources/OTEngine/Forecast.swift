// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

import Foundation

public enum ForecastLimits {
    public static let maxSeries = 1024
    public static let maxSeriesLength = 8192
    public static let maxHorizon = 1024
    public static let maxFP32 = Double(Float.greatestFiniteMagnitude)
}

public struct ForecastParams: Sendable, Equatable {
    public let series: [[Double?]]
    public let horizon: Int

    public init(series: [[Double?]], horizon: Int) {
        self.series = series
        self.horizon = horizon
    }
}

public struct ForecastResult: Sendable, Equatable {
    public let levels: [Double]
    public let quantiles: [[[Double]]]
    public let mean: [[Double]]
    public let seconds: Double

    public init(levels: [Double], quantiles: [[[Double]]], mean: [[Double]], seconds: Double) {
        self.levels = levels
        self.quantiles = quantiles
        self.mean = mean
        self.seconds = seconds
    }
}

public func formatQuantileLevel(_ level: Double) -> String {
    String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), level)
}
