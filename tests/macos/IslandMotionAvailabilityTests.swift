import XCTest
@testable import AmmoMac

final class IslandMotionAvailabilityTests: XCTestCase {
    func testAnimationDisablesWhenSleepingLockedOccludedResizingHiddenOrLowPower() {
        let active = IslandMotionConditions(
            islandEnabled: true,
            sleeping: false,
            screensAsleep: false,
            screenLocked: false,
            resizing: false,
            panelVisible: true,
            panelOccluded: false,
            lowPowerMode: false
        )
        XCTAssertTrue(active.allowsAnimation)

        var disabled = active; disabled.islandEnabled = false
        XCTAssertFalse(disabled.allowsAnimation)

        var sleeping = active; sleeping.sleeping = true
        XCTAssertFalse(sleeping.allowsAnimation)

        var displayAsleep = active; displayAsleep.screensAsleep = true
        XCTAssertFalse(displayAsleep.allowsAnimation)

        var locked = active; locked.screenLocked = true
        XCTAssertFalse(locked.allowsAnimation)

        var resizing = active; resizing.resizing = true
        XCTAssertFalse(resizing.allowsAnimation)

        var hidden = active; hidden.panelVisible = false
        XCTAssertFalse(hidden.allowsAnimation)

        var occluded = active; occluded.panelOccluded = true
        XCTAssertFalse(occluded.allowsAnimation)

        var lowPower = active; lowPower.lowPowerMode = true
        XCTAssertFalse(lowPower.allowsAnimation)
    }
}
