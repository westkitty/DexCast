package com.westkitty.dexcast.tablet

/** Shares the camera. A service of its own, so it runs, stops and is watched independently of the screen. */
class CameraShareService : ShareService() {
    override val state: ShareState get() = ShareService.cam
}
