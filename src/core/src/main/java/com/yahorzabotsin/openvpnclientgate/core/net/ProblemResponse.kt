package com.yahorzabotsin.openvpnclientgate.core.net

import com.google.gson.JsonParser
import okhttp3.Response

private const val MAX_PROBLEM_BYTES = 16L * 1024

/** The `code` member of an `application/problem+json` refusal, or null. The body stays readable. */
internal fun Response.refusalCode(): String? {
    if (code != 403 && code != 404) return null
    val type = body?.contentType() ?: return null
    if (!type.subtype.equals("problem+json", ignoreCase = true)) return null
    return runCatching {
        JsonParser.parseString(peekBody(MAX_PROBLEM_BYTES).string())
            .asJsonObject.get("code").asString
    }.getOrNull()
}
