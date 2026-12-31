package com.yahorzabotsin.openvpnclientgate.core.net

class InMemoryServerWaitStore : ServerWaitStore {
    private val entries = mutableMapOf<String, ServerWaitEntry>()
    override fun read(route: String) = entries[route]
    override fun write(route: String, entry: ServerWaitEntry) {
        entries[route] = entry
    }

    override fun remove(route: String) {
        entries.remove(route)
    }
}
