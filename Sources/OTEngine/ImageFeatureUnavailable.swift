// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xylolabs

import Foundation

package struct ImageFeatureUnavailable: LocalizedError {
    private let installedVersion: String

    package init(installedVersion: String) {
        self.installedVersion = installedVersion
    }

    package var errorDescription: String? {
        "Image prompts require a version of tensix-runner whose hello.features includes 'image'. Installed version is \(installedVersion)."
    }
}
