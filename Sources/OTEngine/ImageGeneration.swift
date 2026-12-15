// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
import Foundation

public enum ImageModelFamily: String, Sendable {
    case zImageTurbo = "z_image_turbo"
    case flux2Klein4B = "flux2_klein_4b"

    private var defaultSteps: Int {
        switch self {
        case .zImageTurbo: 9
        case .flux2Klein4B: 4
        }
    }

    private var guidance: Int {
        switch self {
        case .zImageTurbo: 0
        case .flux2Klein4B: 1
        }
    }

    package func loadOptions(deviceID: Int) -> LoadOptions {
        LoadOptions(maxSeq: 512, deviceID: deviceID, imageFamily: self)
    }

    package func resolve(_ options: ImageGenerationOptions) throws -> ImageGenerationParams {
        if let supplied = options.guidance, supplied != guidance {
            throw ImageGenerationError.invalid("Field 'guidance' must be \(guidance) for \(rawValue).", param: "guidance")
        }
        return ImageGenerationParams(
            prompt: options.prompt, width: options.width, height: options.height,
            steps: options.steps ?? defaultSteps, guidance: Double(guidance),
            seed: options.seed ?? UInt32.random(in: UInt32.min...UInt32.max)
        )
    }
}

package struct ImageGenerationOptions: Sendable {
    let prompt: String
    let width: Int
    let height: Int
    let steps: Int?
    let guidance: Int?
    let seed: UInt32?

    package init(prompt: String, size: String?, steps: Int?, guidance: Int?, seed: UInt32?) throws {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.unicodeScalars.count <= 32_000 else {
            throw ImageGenerationError.invalid("Field 'prompt' requires 1 to 32,000 Unicode scalars of nonblank text.",
                                               param: "prompt")
        }
        let dimensions = (size ?? "1024x1024").split(separator: "x", omittingEmptySubsequences: false)
        guard dimensions.count == 2, dimensions.allSatisfy({ part in
            part.utf8.allSatisfy { (48...57).contains($0) }
        }), let width = Int(dimensions[0]), let height = Int(dimensions[1]),
              (256...1536).contains(width), (256...1536).contains(height),
              width.isMultiple(of: 32), height.isMultiple(of: 32), width * height <= 1_572_864 else {
            throw ImageGenerationError.invalid(
                "Field 'size' requires WIDTHxHEIGHT with sides from 256 to 1536 divisible by 32 and at most 1,572,864 pixels.",
                param: "size"
            )
        }
        if let steps, !(2...100).contains(steps) {
            throw ImageGenerationError.invalid("Field 'steps' must be an integer from 2 to 100.", param: "steps")
        }
        self.prompt = prompt
        self.width = width
        self.height = height
        self.steps = steps
        self.guidance = guidance
        self.seed = seed
    }

    /// Compare the decimal literal before rounding or underflow can change its value.
    package static func exactGuidance(_ literal: String, json: Bool = false) throws -> Int {
        let invalid = ImageGenerationError.invalid("Field 'guidance' must be the number 0 or 1.", param: "guidance")
        guard !literal.isEmpty else { throw invalid }
        let number = literal.utf8.split(maxSplits: 1, omittingEmptySubsequences: false) { $0 == 69 || $0 == 101 }
        var mantissa = number[0]
        let negative = mantissa.first == 45
        if negative || (!json && mantissa.first == 43) { mantissa = mantissa.dropFirst() }
        guard !mantissa.isEmpty else { throw invalid }
        let parts = mantissa.split(maxSplits: 1, omittingEmptySubsequences: false) { $0 == 46 }
        let fractionDigits = parts.count == 2 ? parts[1].count : 0
        let digits = Array(parts.joined())
        func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
        guard !digits.isEmpty, digits.allSatisfy(isDigit) else { throw invalid }
        if json {
            guard !parts[0].isEmpty, parts[0].count == 1 || parts[0].first != 48,
                  parts.count == 1 || fractionDigits > 0 else { throw invalid }
        }
        let exponent: Int?
        if number.count == 2 {
            let raw = number[1]
            let digits = raw.first == 43 || raw.first == 45 ? raw.dropFirst() : raw
            guard !digits.isEmpty, digits.allSatisfy(isDigit) else { throw invalid }
            exponent = Int(String(decoding: raw, as: UTF8.self))
        } else {
            exponent = 0
        }
        guard let first = digits.firstIndex(where: { $0 != 48 }) else { return 0 }
        let trailing = digits.suffix(from: first + 1)
        guard !negative, digits[first] == 49, trailing.allSatisfy({ $0 == 48 }),
              exponent == fractionDigits - trailing.count else { throw invalid }
        return 1
    }
}

public struct ImageGenerationParams: Sendable {
    public let prompt: String
    public let width: Int
    public let height: Int
    public let steps: Int
    public let guidance: Double
    public let seed: UInt32
}

public struct ImageGenerationResult: Sendable {
    package static let maxPNGBytes = 8_388_608
    public let png: Data
    public let seed: UInt32

    public init(png: Data, seed: UInt32) {
        self.png = png
        self.seed = seed
    }
}

public enum ImageGenerationError: Error, Sendable, CustomStringConvertible {
    case invalid(String, param: String)
    case outputTooLarge(String)

    public var description: String {
        switch self {
        case .invalid(let message, _), .outputTooLarge(let message): message
        }
    }
}
