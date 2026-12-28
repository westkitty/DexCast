package com.westkitty.dexcast.tablet

/**
 * What one share (the screen or the camera) is doing right now, for the app's own screens to show.
 * See ShareService.screen and ShareService.cam. Written by that share's service, read from anywhere.
 */
class ShareState {
    @Volatile var running = false
    /** v7.2: started from the Phone-and-tablet screen. */
    @Volatile var forPeer = false
    /** True while the camera (not the screen) is being shared. Drives every on-screen indicator. */
    @Volatile var cameraOn = false
    @Volatile var cameraFacing = ""
    /** v8.1: the camera is actually capturing right now (a viewer is connected). */
    @Volatile var cameraLive = false
    /** The last share was ended by Android, not by a person pressing Stop here. */
    @Volatile var endedByAndroid = false
    @Volatile var pairCode = ""
    @Volatile var status = "Stopped"
    @Volatile var detail = ""
    @Volatile var viewerName: String? = null
    /** Name of the Android device watching right now, or null (the Mac, or nobody). */
    @Volatile var peerViewer: String? = null
    @Volatile var activeServer: ShareServer? = null
    @Volatile var viewerStats = ""
    @Volatile var lastFile = ""
    @Volatile var audioNote = ""
    /** The microphone is open and sending to the viewer (camera only). */
    @Volatile var micLive = false
    @Volatile var micNote = ""
    @Volatile var autoNote = ""
    @Volatile var recording = false
    @Volatile var recordNote = ""
    /** Sound to the viewer paused from the toolbar/notification (capture keeps running). */
    @Volatile var muted = false
    @Volatile var overlayNote = ""
}
