package com.westkitty.dexcast.tablet

import android.content.Intent
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.os.Build

/**
 * Android's screen capture consent prompt, limited to the whole screen on Android 14+.
 * Without the config, Android can start on "share one app", and that capture ends when the app closes.
 * The user still has to approve every capture.
 */
fun MediaProjectionManager.wholeScreenCaptureIntent(): Intent =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
        createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
    else createScreenCaptureIntent()
