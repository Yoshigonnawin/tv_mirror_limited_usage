import CoreServices

precondition(ControlWindowPresentation.isLoginLaunch(eventID: kAEOpenApplication, launchProperty: keyAELaunchedAsLogInItem))
precondition(!ControlWindowPresentation.isLoginLaunch(eventID: kAEOpenApplication, launchProperty: nil))
precondition(!ControlWindowPresentation.isLoginLaunch(eventID: kAEReopenApplication, launchProperty: keyAELaunchedAsLogInItem))
precondition(!ControlWindowPresentation.isLoginLaunch(eventID: nil, launchProperty: nil))

var interactive = ControlWindowPresentation()
precondition(interactive.finishLaunching(atLogin: false, incompleteCleanup: false))
precondition(interactive.reopen())

var atLogin = ControlWindowPresentation()
precondition(!atLogin.finishLaunching(atLogin: true, incompleteCleanup: false))
precondition(atLogin.reopen(), "Finder can reopen after a silent launch")
precondition(atLogin.observeAudioWarning(true))
precondition(!atLogin.observeAudioWarning(true), "do not reopen on every poll")
precondition(!atLogin.observeAudioWarning(false))
precondition(atLogin.observeAudioWarning(true), "a new warning can reopen a closed window")

var needsAudio = ControlWindowPresentation()
precondition(!needsAudio.observeAudioWarning(true), "wait for launch to finish")
precondition(needsAudio.finishLaunching(atLogin: true, incompleteCleanup: false))

var incomplete = ControlWindowPresentation()
precondition(incomplete.finishLaunching(atLogin: true, incompleteCleanup: true))

var earlyRequest = ControlWindowPresentation()
precondition(!earlyRequest.reopen())
precondition(earlyRequest.finishLaunching(atLogin: true, incompleteCleanup: false))
print("ControlWindow: manual/reopen → show, login → silent, pending reopen/audio/cleanup warning → show")
