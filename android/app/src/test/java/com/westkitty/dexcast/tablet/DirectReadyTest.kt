package com.westkitty.dexcast.tablet

import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayInputStream

class DirectReadyTest {
    private val token = "a".repeat(64)
    private val nonce = "b".repeat(64)

    @Test fun knownHmacAndRejectWrongNonceOrToken() {
        val proof = DirectReadyAuth.proof(token, nonce)
        assertEquals("a3218459564b03d6974b60259799fbd81f3f618900ad37090b3b075be8fb4171", proof)
        assertTrue(DirectReadyAuth.valid(proof, nonce, listOf("c".repeat(64), token)))
        assertFalse(DirectReadyAuth.valid(proof, "c".repeat(64), listOf(token)))
        assertFalse(DirectReadyAuth.valid(proof, nonce, listOf("c".repeat(64))))
        assertFalse(DirectReadyAuth.valid(proof, nonce, emptyList()))
        assertFalse(DirectReadyAuth.valid(token, nonce, listOf(token)))
    }

    @Test fun requestLengthIsStrict() {
        fun read(s: String) = DirectReadyAuth.readLine(ByteArrayInputStream(s.toByteArray()))
        assertEquals(nonce, read(nonce + "\n"))
        assertNull(read(nonce))
        assertNull(read(nonce + "c\n"))
        assertNull(read("short\n"))
    }
}
