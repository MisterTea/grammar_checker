package com.mistertea.grammarchecker

/**
 * Restarts the overlay service so it picks up the test's engine. Slow CI
 * emulators sometimes never bind the service after a settings change, so the
 * off/on cycle is retried.
 */
internal fun reconnectOverlayService(service: String, shell: (String) -> Unit) {
    repeat(ATTEMPTS) {
        shell("settings put secure enabled_accessibility_services null")
        waitUntil(DISCONNECT_TIMEOUT) { GrammarOverlayAccessibilityService.connected == null }
        shell("settings put secure enabled_accessibility_services $service")
        shell("settings put secure accessibility_enabled 1")
        if (waitUntil(CONNECT_TIMEOUT) { GrammarOverlayAccessibilityService.connected != null }) return
    }
    throw AssertionError("Timed out waiting for the service to connect")
}

private fun waitUntil(timeout: Long, condition: () -> Boolean): Boolean {
    val deadline = System.currentTimeMillis() + timeout
    while (!condition()) {
        if (System.currentTimeMillis() > deadline) return false
        Thread.sleep(100)
    }
    return true
}

private const val ATTEMPTS = 3
private const val DISCONNECT_TIMEOUT = 10_000L
private const val CONNECT_TIMEOUT = 15_000L
