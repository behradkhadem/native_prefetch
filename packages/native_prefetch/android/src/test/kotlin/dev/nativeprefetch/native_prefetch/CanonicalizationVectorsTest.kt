package dev.nativeprefetch.native_prefetch

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

internal class CanonicalizationVectorsTest {
    private fun locateVectorsFile(): File {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").absoluteFile
        repeat(8) {
            val candidate = File(dir, "spec/canonicalization_vectors.json")
            if (candidate.exists()) return candidate
            dir = dir?.parentFile
        }
        error("Could not locate spec/canonicalization_vectors.json from ${System.getProperty("user.dir")}")
    }

    @Test
    fun allCanonicalizationVectorsMatchBitForBit() {
        val file = locateVectorsFile()
        val root = JsonParser.parseObject(file.readText(Charsets.UTF_8))
        val vectors = root.arrayOrNull("vectors")?.items
            ?: error("Missing 'vectors' array in canonicalization_vectors.json")

        assertTrue(vectors.size >= 80, "Expected at least 80 conformance vectors, got ${vectors.size}")

        for (item in vectors) {
            val vec = item as JsonValue.JsonObject
            val id = vec.stringOrNull("id") ?: error("Vector missing id")
            val input = vec.objectOrNull("input") ?: error("Vector $id missing input")
            val expected = vec.objectOrNull("expected") ?: error("Vector $id missing expected")

            val method = input.stringOrNull("method") ?: "GET"
            val url = input.stringOrNull("url") ?: error("Vector $id missing url")
            val contentType = input.stringOrNull("contentType")
            val userId = input.stringOrNull("userId")

            val varyHeaders = input.arrayOrNull("varyHeaders")
                ?.items
                ?.mapNotNull { (it as? JsonValue.JsonString)?.value }
                ?: emptyList()

            val requestHeaders = LinkedHashMap<String, String>()
            input.objectOrNull("requestHeaders")?.entries?.forEach { (k, v) ->
                if (v is JsonValue.JsonString) requestHeaders[k] = v.value
            }

            val bodyNode = input["body"]
            val body: Any? = when (bodyNode) {
                null, JsonValue.JsonNull -> null
                is JsonValue.JsonString -> bodyNode.value
                else -> bodyNode
            }

            val actual = RequestCanonicalizer.canonicalize(
                method = method,
                url = url,
                body = body,
                contentType = contentType,
                varyHeaders = varyHeaders,
                requestHeaders = requestHeaders,
                userId = userId,
            )

            assertEquals(expected.stringOrNull("method"), actual.method, "[$id] method mismatch")
            assertEquals(expected.stringOrNull("normalizedUrl"), actual.normalizedUrl, "[$id] normalizedUrl mismatch")
            assertEquals(expected.stringOrNull("bodySha256"), actual.bodySha256, "[$id] bodySha256 mismatch")
            assertEquals(expected.stringOrNull("varyString"), actual.varyString, "[$id] varyString mismatch")
            assertEquals(expected.stringOrNull("userScope"), actual.userScope, "[$id] userScope mismatch")
            assertEquals(expected.stringOrNull("canonicalString"), actual.canonicalString, "[$id] canonicalString mismatch")
            assertEquals(expected.stringOrNull("cacheKey"), actual.cacheKey, "[$id] cacheKey mismatch")

            val expectedJcs = expected.stringOrNull("jcsCanonicalBody")
            if (expectedJcs != null) {
                assertEquals(expectedJcs, actual.jcsCanonicalBody, "[$id] jcsCanonicalBody mismatch")
            }
        }
    }

    @Test
    fun invalidJcsInputsAreRejected() {
        val file = locateVectorsFile()
        val root = JsonParser.parseObject(file.readText(Charsets.UTF_8))
        val invalidInputs = root.arrayOrNull("invalid_jcs_json_inputs")?.items
            ?: error("Missing invalid_jcs_json_inputs")

        assertTrue(invalidInputs.isNotEmpty())
        for (item in invalidInputs) {
            val raw = (item as JsonValue.JsonString).value
            assertFailsWith<JcsFormatException>("Expected JcsFormatException for: $raw") {
                JcsSerializer.canonicalizeJsonString(raw)
            }
        }
    }
}
