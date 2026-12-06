// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

import Foundation

package struct ForecastFeatureUnavailable: LocalizedError {
    private let installedVersion: String

    package init(installedVersion: String) {
        self.installedVersion = installedVersion
    }

    package var errorDescription: String? {
        "Chronos-3 forecasts require a version of tensix-runner whose hello.features includes 'forecast'. Installed version is \(installedVersion)."
    }
}
