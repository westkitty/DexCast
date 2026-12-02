package com.westkitty.dexcast.tablet

/**
 * When to try again after the connection drops. Pure logic so it can be unit-tested.
 * - A host `reject` (wrong code, lockout, wrong protocol) is never retried automatically:
 *   retrying a wrong code would only extend the host's 30 s lockout.
 * - The user pressing Disconnect stops retries.
 * - Once a session has been established, retries continue indefinitely with backoff
 *   (0.5 s, 1 s, 2 s, 4 s, then every 5 s), so a Wi-Fi blip or a Mac sleep/wake recovers by itself.
 * - If the very first attempt never got a `welcome` (bad IP, host not running), give up after
 *   [firstTryAttempts] tries so a typo doesn't loop forever.
 */
class ReconnectPolicy(private val firstTryAttempts: Int = 3) {
    enum class Cause { NETWORK, REJECTED, USER }

    private var everConnected = false
    var attempt = 0; private set

    fun onConnected() { everConnected = true; attempt = 0 }
    fun reset() { everConnected = false; attempt = 0 }

    /** Delay before the next try in ms, or null to stop and show the connect screen. */
    fun nextDelayMs(cause: Cause): Long? {
        if (cause != Cause.NETWORK) return null
        if (!everConnected && attempt >= firstTryAttempts - 1) return null
        val d = when (attempt) { 0 -> 500L; 1 -> 1000L; 2 -> 2000L; 3 -> 4000L; else -> 5000L }
        attempt++
        return d
    }
}

/** Classifies a finished two-finger drag as a screen switch. Pure, for unit tests. */
object SwipeClassifier {
    enum class Result { PREVIOUS, NEXT, NONE }

    /**
     * dx/dy: movement of the two fingers' midpoint in pixels; minPx: threshold (about 90 dp).
     * Mostly-horizontal swipes only, so a slow two-finger scroll up/down never switches screens.
     * Swiping left (content moves left) reveals the NEXT screen, like turning a page.
     */
    fun classify(dx: Float, dy: Float, minPx: Float): Result {
        val ax = kotlin.math.abs(dx); val ay = kotlin.math.abs(dy)
        if (ax < minPx || ax < ay * 1.5f) return Result.NONE
        return if (dx < 0) Result.NEXT else Result.PREVIOUS
    }
}

/** Parses the manual address field: "10.0.0.42", "10.0.0.42:47100", "mac.local", "[fe80::1]:47100". */
object HostAddress {
    fun parse(input: String, defaultPort: Int = Wire.DEFAULT_CONTROL_PORT): Pair<String, Int>? {
        val s = input.trim()
        if (s.isEmpty()) return null
        if (s.startsWith("[")) {
            val end = s.indexOf(']'); if (end < 0) return null
            val host = s.substring(1, end)
            val rest = s.substring(end + 1)
            val port = if (rest.startsWith(":")) rest.drop(1).toIntOrNull() ?: return null else defaultPort
            return if (host.isEmpty() || port !in 1..65535) null else host to port
        }
        // A bare IPv6 address has several colons and no port.
        if (s.count { it == ':' } > 1) return s to defaultPort
        val host = s.substringBefore(":")
        val portText = s.substringAfter(":", "")
        val port = if (portText.isEmpty()) defaultPort else portText.toIntOrNull() ?: return null
        if (host.isEmpty() || port !in 1..65535 || host.any { it.isWhitespace() }) return null
        return host to port
    }

    fun validPairCode(code: String) = code.length == 6 && code.all { it in '0'..'9' }
}
