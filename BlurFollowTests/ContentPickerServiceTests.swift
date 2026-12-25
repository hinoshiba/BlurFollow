import XCTest
import ScreenCaptureKit
@testable import BlurFollow

@MainActor
final class ContentPickerServiceTests: XCTestCase {
    func testReturnTargetActivatesApplicationBeforeOrderingWindowFront() {
        var events: [String] = []
        let target = AppWindowReturnTarget(
            activateApplication: { events.append("activate") },
            orderWindowFront: { events.append("front") }
        )

        target.restore()

        XCTAssertEqual(events, ["activate", "front"])
    }

    func testSystemSettingsRecoveryAppearsOnlyAfterDenialInCurrentSession() {
        let permission = ScreenCapturePermission(
            preflightScreenCaptureAccess: { false }
        )

        XCTAssertFalse(permission.isAuthorized)
        XCTAssertFalse(permission.shouldOfferSystemSettings)

        permission.recordDenial()

        XCTAssertTrue(permission.shouldOfferSystemSettings)
        let freshSession = ScreenCapturePermission(preflightScreenCaptureAccess: { false })
        XCTAssertFalse(freshSession.shouldOfferSystemSettings)
    }

    func testPickerAuthorizationClearsSystemSettingsRecovery() {
        let permission = ScreenCapturePermission(
            preflightScreenCaptureAccess: { false }
        )
        permission.recordDenial()

        permission.recordPickerAuthorization()

        XCTAssertFalse(permission.shouldOfferSystemSettings)
    }

    func testLegacyDenialStopsBeforePickerAndOffersSystemSettings() {
        let permission = ScreenCapturePermission(
            preflightScreenCaptureAccess: { false }
        )
        var presentationCount = 0
        var result: Result<PickedWindow, ContentPickerError>?
        let picker = ContentPickerService(
            presentPicker: { presentationCount += 1 },
            preflightScreenCaptureAccess: { false },
            requestScreenCaptureAccess: { false },
            requiresLegacyScreenCaptureAccess: { true },
            onLegacyAccessRequestCompleted: { permission.recordLegacyRequestResult($0) }
        )

        let request = picker.pickWindow { result = $0 }

        XCTAssertNil(request)
        XCTAssertEqual(presentationCount, 0)
        XCTAssertTrue(permission.shouldOfferSystemSettings)
        guard case .failure(let error)? = result, case .legacyPermissionDenied = error else {
            return XCTFail("A declined legacy request must return the denial-specific error")
        }
    }

    func testLegacyGrantRequiresRestartWithoutOfferingSystemSettings() {
        let permission = ScreenCapturePermission(
            preflightScreenCaptureAccess: { false }
        )
        var result: Result<PickedWindow, ContentPickerError>?
        let picker = ContentPickerService(
            presentPicker: { XCTFail("The picker must wait for the required reopen") },
            preflightScreenCaptureAccess: { false },
            requestScreenCaptureAccess: { true },
            requiresLegacyScreenCaptureAccess: { true },
            onLegacyAccessRequestCompleted: { permission.recordLegacyRequestResult($0) }
        )

        let request = picker.pickWindow { result = $0 }

        XCTAssertNil(request)
        XCTAssertFalse(permission.isAuthorized)
        XCTAssertFalse(permission.shouldOfferSystemSettings)
        guard case .failure(let error)? = result,
              case .legacyPermissionGrantedRestartRequired = error else {
            return XCTFail("A newly granted legacy request must ask only for an app reopen")
        }
    }

    func testPickerUserDeclinedErrorEnablesRecovery() async {
        var accessWasDenied = false
        var result: Result<PickedWindow, ContentPickerError>?
        let picker = ContentPickerService(
            presentPicker: {},
            requiresLegacyScreenCaptureAccess: { false },
            onAccessDenied: { accessWasDenied = true }
        )
        XCTAssertNotNil(picker.pickWindow { result = $0 })
        let error = NSError(
            domain: SCStreamErrorDomain,
            code: SCStreamError.Code.userDeclined.rawValue
        )

        picker.contentSharingPickerStartDidFailWithError(error)
        for _ in 0..<5 where result == nil {
            await Task.yield()
        }

        XCTAssertTrue(accessWasDenied)
        guard case .failure(let pickerError)? = result,
              case .pickerPermissionDenied = pickerError else {
            return XCTFail("A system-picker denial must return the denial-specific error")
        }
    }

    func testPickerCancellationDoesNotEnableRecovery() async {
        var accessWasDenied = false
        var result: Result<PickedWindow, ContentPickerError>?
        let picker = ContentPickerService(
            presentPicker: {},
            requiresLegacyScreenCaptureAccess: { false },
            onAccessDenied: { accessWasDenied = true }
        )
        XCTAssertNotNil(picker.pickWindow { result = $0 })

        picker.contentSharingPicker(SCContentSharingPicker.shared, didCancelFor: nil)
        for _ in 0..<5 where result == nil {
            await Task.yield()
        }

        XCTAssertFalse(accessWasDenied)
        guard case .failure(let pickerError)? = result, case .cancelled = pickerError else {
            return XCTFail("Cancelling the system picker must remain a non-denial outcome")
        }
    }

    func testBusyRequestCompletesWithoutReplacingActiveOwner() {
        var presentationCount = 0
        let picker = makePicker {
            presentationCount += 1
        }
        var ownerResult: Result<PickedWindow, ContentPickerError>?

        let owner = picker.pickWindow { ownerResult = $0 }

        XCTAssertNotNil(owner)
        XCTAssertEqual(presentationCount, 1)
        XCTAssertTrue(picker.isPicking)

        var busyResult: Result<PickedWindow, ContentPickerError>?
        let rejected = picker.pickWindow { busyResult = $0 }

        XCTAssertNil(rejected)
        XCTAssertEqual(presentationCount, 1)
        XCTAssertNil(ownerResult)
        guard case .failure(let error)? = busyResult, case .busy = error else {
            return XCTFail("A concurrent picker request must complete with the generic busy error")
        }
        XCTAssertEqual(
            error.localizedDescription,
            String(localized: "Another window selection is already in progress.")
        )
    }

    func testOnlyOwningTokenCanCancelActiveRequest() async {
        let picker = makePicker()
        var ownerResult: Result<PickedWindow, ContentPickerError>?
        let owner = picker.pickWindow { ownerResult = $0 }
        let unrelatedRequest = ContentPickerRequestToken()

        XCTAssertNotNil(owner)
        XCTAssertFalse(picker.cancelRequest(unrelatedRequest))
        XCTAssertNil(ownerResult)
        XCTAssertTrue(picker.isPicking)

        XCTAssertTrue(picker.cancelRequest(owner!))
        guard case .failure(let error)? = ownerResult, case .cancelled = error else {
            return XCTFail("The owning request must receive cancellation")
        }
        // ScreenCaptureKit has no programmatic dismiss API, so the service intentionally keeps the
        // picker slot occupied until Apple's eventual callback isolates that late generation.
        XCTAssertTrue(picker.isPicking)

        picker.contentSharingPicker(SCContentSharingPicker.shared, didCancelFor: nil)
        for _ in 0..<5 where picker.isPicking {
            await Task.yield()
        }
        XCTAssertFalse(picker.isPicking)

        var replacementResult: Result<PickedWindow, ContentPickerError>?
        XCTAssertNotNil(picker.pickWindow { replacementResult = $0 })
        XCTAssertNil(replacementResult)
    }

    func testUnownedCallbacksCannotCancelOrDenyANewRequest() async throws {
        var denied = false
        var completed = 0
        let picker = ContentPickerService(
            presentPicker: {}, requiresLegacyScreenCaptureAccess: { false },
            onAccessDenied: { denied = true }
        )
        picker.contentSharingPickerStartDidFailWithError(NSError(
            domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue
        ))
        picker.contentSharingPicker(SCContentSharingPicker.shared, didCancelFor: nil)
        let token = try XCTUnwrap(picker.pickWindow { _ in completed += 1 })
        await Task { @MainActor in }.value
        XCTAssertFalse(denied)
        XCTAssertEqual(completed, 0)
        XCTAssertTrue(picker.isPicking)
        XCTAssertNil(picker.lastError)
        XCTAssertTrue(picker.cancelRequest(token))
    }

    func testQueuedCancellationBelongsToTheOriginalPickerRequest() async throws {
        let picker = makePicker()
        let owner = ContentPickerRequestToken()
        var secondToken: ContentPickerRequestToken?
        var firstCalls = 0
        var secondCalls = 0
        XCTAssertNotNil(picker.pickWindow(requestToken: owner) { _ in
            firstCalls += 1
            secondToken = picker.pickWindow(requestToken: owner) { _ in secondCalls += 1 }
        })
        // Both callbacks arrived before the first completion opened the second picker.
        picker.contentSharingPicker(SCContentSharingPicker.shared, didCancelFor: nil)
        picker.contentSharingPicker(SCContentSharingPicker.shared, didCancelFor: nil)
        await Task { @MainActor in }.value
        XCTAssertEqual(firstCalls, 1)
        XCTAssertEqual(secondCalls, 0)
        XCTAssertTrue(picker.isPicking)
        XCTAssertTrue(picker.cancelRequest(try XCTUnwrap(secondToken)))
        XCTAssertEqual(secondCalls, 1)
    }

    private func makePicker(present: @escaping () -> Void = {}) -> ContentPickerService {
        ContentPickerService(
            presentPicker: present,
            preflightScreenCaptureAccess: { true },
            requestScreenCaptureAccess: { true }
        )
    }
}
