package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MixerControlTest {
    @Test fun allCommandsRoundTrip() {
        for (command in listOf(
            MixerCommand("setLayout", layout = "pip"), MixerCommand("makeMain", slot = 0),
            MixerCommand("toggleHide", slot = 8), MixerCommand("setZoomOutput", enabled = false),
            MixerCommand("setPrivacy", enabled = true),
        )) assertEquals(command, MixerControl.parseCommand(MixerControl.command(command)))
    }

    @Test fun rejectsInvalidOrMissingCommandArguments() {
        assertNull(MixerControl.parseCommand(MixerControl.command(MixerCommand("makeMain", slot = 9))))
        assertNull(MixerControl.parseCommand(MixerControl.command(MixerCommand("setZoomOutput"))))
        assertNull(MixerControl.parseCommand(MixerControl.command(MixerCommand("setLayout", layout = "unknown"))))
        assertNull(MixerControl.parseCommand(JSONObject("""{"type":"select","stream":1}""")))
    }

    @Test fun stateIsIndependentOfMonitorSelection() {
        val state = MixerControl.parseState(JSONObject("""{"type":"mixerState","stream":1,
            "mixerState":{"available":true,"layout":"grid","program":2,"slots":[{"index":2,"hidden":true}]}}"""))!!
        assertEquals(2, state.program)
        assertTrue(state.slots.single().hidden)
        assertNull(state.zoomOutput)
        assertNull(state.layout)
    }

    @Test fun privacyAndOutputAreReadWhenPresentAndNullForOlderMixers() {
        val s = MixerControl.parseState(JSONObject("""{"type":"mixerState","mixerState":{"available":true,"layout":"pip",
            "privacy":true,"output":"Privacy on: the call sees a plain card"}}"""))!!
        assertEquals(true, s.privacy)
        assertEquals("Privacy on: the call sees a plain card", s.output)
        val old = MixerControl.parseState(JSONObject("""{"type":"mixerState","mixerState":{"available":true}}"""))!!
        assertNull(old.privacy); assertNull(old.output)
        assertNull(MixerControl.parseCommand(MixerControl.command(MixerCommand("setPrivacy"))))
    }

    @Test fun deckScenesMarkersAndAcks() {
        for (c in listOf(MixerCommand("recallScene", scene = "abc", id = "d1"), MixerCommand("addMarker", id = "d2"),
                         MixerCommand("addMarker", name = "Intro"))) {
            assertEquals(c, MixerControl.parseCommand(MixerControl.command(c)))
        }
        assertNull(MixerControl.parseCommand(MixerControl.command(MixerCommand("recallScene"))))
        assertNull(MixerControl.parseCommand(MixerControl.command(MixerCommand("addMarker", name = "x".repeat(81)))))
        val state = MixerControl.parseState(JSONObject("""{"type":"mixerState","mixerState":{"available":true,"layout":"pip",
            "scenes":[{"id":"1","name":"Desk"},{"id":"1","name":"dup"},{"id":"","name":"bad"}],"liveScene":"1","recording":true,"ack":"d1"}}"""))!!
        assertEquals(listOf(MixerSceneRef("1", "Desk")), state.scenes)
        assertEquals("1", state.liveScene)
        assertEquals(true, state.recording)
        assertEquals("d1", state.ack)
        val old = MixerControl.parseState(JSONObject("""{"type":"mixerState","mixerState":{"available":true}}"""))!!
        assertTrue(old.scenes.isEmpty()); assertNull(old.recording)
    }
}
