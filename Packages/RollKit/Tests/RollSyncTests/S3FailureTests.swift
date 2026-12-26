import Foundation
import XCTest
@testable import RollSync

final class S3FailureTests: XCTestCase {
    func testResumeStateWithoutRestartFieldDecodesAsNoRestart() throws {
        // State saved before `restartRequired` existed.
        let legacy = Data(#"{"parts":{"1":"\"a\""},"uploadID":"u-1"}"#.utf8)
        let state = try S3ResumeState.decode(legacy)
        XCTAssertEqual(state, S3ResumeState(uploadID: "u-1", parts: [1: "\"a\""]))
        XCTAssertFalse(state.restartRequired)
        // A state without a restart keeps the old encoding.
        XCTAssertFalse(String(decoding: try state.encoded(), as: UTF8.self).contains("restartRequired"))
    }

    func testRestartRequiredRoundTrips() throws {
        let state = S3ResumeState(uploadID: "u-2", parts: [1: "\"a\"", 2: "\"b\""], restartRequired: true)
        let decoded = try S3ResumeState.decode(state.encoded())
        XCTAssertEqual(decoded, state)
        XCTAssertTrue(decoded.restartRequired)
    }

    func testChecksumRefusalsAreDefiniteMismatches() {
        XCTAssertEqual(S3Failure.classify(code: "BadDigest", status: 400, message: nil), .definite(.verificationMismatch))
        XCTAssertEqual(
            S3Failure.classify(code: "XAmzContentChecksumMismatch", status: 400, message: nil),
            .definite(.verificationMismatch))
        XCTAssertEqual(
            S3Failure.classify(code: "InvalidRequest", status: 400, message: "Checksum Type mismatch occurred"),
            .definite(.verificationMismatch))
    }

    func testInvalidPartOnCompleteIsDefinite() {
        guard case .definite(.unreachable) = S3Failure.classify(code: "InvalidPart", status: 400, message: "x") else {
            return XCTFail("InvalidPart is a definite refusal")
        }
        guard case .definite(.unreachable) = S3Failure.classify(code: "EntityTooSmall", status: 400, message: nil) else {
            return XCTFail("EntityTooSmall is a definite refusal")
        }
    }

    func testAuthenticationAndConfigurationErrors() {
        XCTAssertEqual(S3Failure.classify(code: "AccessDenied", status: 403, message: nil), .definite(.authenticationFailed))
        XCTAssertEqual(S3Failure.classify(code: "Whatever", status: 401, message: nil), .definite(.authenticationFailed))
        guard case .definite(.misconfigured) = S3Failure.classify(code: "NoSuchBucket", status: 404, message: nil) else {
            return XCTFail("NoSuchBucket is a configuration error")
        }
    }

    func testTransientErrorsAreRetried() {
        for (code, status) in [("SlowDown", 503), ("InternalError", 500), ("RequestTimeout", 400),
                               ("Unknown", 429), ("Unknown", 502), ("NoSuchUpload", 404)] {
            guard case .transient = S3Failure.classify(code: code, status: status, message: nil) else {
                return XCTFail("\(code) \(status) must be transient")
            }
        }
        guard case .transient = S3Failure.classify(code: "Unknown", status: nil, message: nil) else {
            return XCTFail("an error without a status is transient")
        }
    }
}
