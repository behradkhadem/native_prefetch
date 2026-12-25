package dev.nativeprefetch.native_prefetch

import kotlin.test.Test
import kotlin.test.assertEquals

internal class NativePrefetchPluginTest {
    @Test
    fun retryAfterParserHandlesDeltaSecondsImfFixdateAndCaps() {
        val now = 1_700_000_000_000L
        assertEquals(60L, NativePrefetchEngine.parseRetryAfterSeconds(null, now))
        assertEquals(45L, NativePrefetchEngine.parseRetryAfterSeconds("45", now))
        assertEquals(3600L, NativePrefetchEngine.parseRetryAfterSeconds("99999", now))
        assertEquals(1L, NativePrefetchEngine.parseRetryAfterSeconds("0", now))
    }
}
