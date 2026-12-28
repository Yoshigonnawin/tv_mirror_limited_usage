import CoreServices

/// Kept separate from AppKit so launch/reopen and warning decisions can be tested without a window.
struct ControlWindowPresentation {
    private var ready = false
    private var pendingOpen = false
    private var audioWarning = false

    static func isLoginLaunch(eventID: AEEventID?, launchProperty: OSType?) -> Bool {
        eventID == kAEOpenApplication && launchProperty == keyAELaunchedAsLogInItem
    }

    mutating func finishLaunching(atLogin: Bool, incompleteCleanup: Bool) -> Bool {
        ready = true
        return !atLogin || incompleteCleanup || audioWarning || pendingOpen
    }

    mutating func reopen() -> Bool {
        if ready { return true }
        pendingOpen = true
        return false
    }

    mutating func observeAudioWarning(_ value: Bool) -> Bool {
        let shouldShow = ready && value && !audioWarning
        audioWarning = value
        return shouldShow
    }
}
