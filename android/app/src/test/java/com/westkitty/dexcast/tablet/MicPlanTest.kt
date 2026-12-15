package com.westkitty.dexcast.tablet


class MicPlanTest {
    @org.junit.Test fun microphoneOpensOnlyWhenEveryConditionHolds() {
        org.junit.Assert.assertTrue(MicPlan.shouldCapture(true, true, true, true, true))
        // Any single missing condition keeps it closed.
        org.junit.Assert.assertFalse(MicPlan.shouldCapture(false, true, true, true, true))   // screen sharing, not camera
        org.junit.Assert.assertFalse(MicPlan.shouldCapture(true, false, true, true, true))   // person didn't turn it on
        org.junit.Assert.assertFalse(MicPlan.shouldCapture(true, true, false, true, true))   // no Android permission
        org.junit.Assert.assertFalse(MicPlan.shouldCapture(true, true, true, false, true))   // nobody connected
        org.junit.Assert.assertFalse(MicPlan.shouldCapture(true, true, true, true, false))   // Mac didn't ask
    }
    @org.junit.Test fun labelsSayWhatIsHappening() {
        org.junit.Assert.assertEquals("Microphone: not sent (off)", MicPlan.label(false, true, false, false, "Mac"))
        org.junit.Assert.assertEquals("● MIC ON — sending to Mac", MicPlan.label(true, true, true, false, "Mac"))
        org.junit.Assert.assertEquals("Microphone muted on this device", MicPlan.label(true, true, true, true, "Mac"))
        org.junit.Assert.assertTrue(MicPlan.label(true, false, false, false, null).contains("allow"))
    }
}
