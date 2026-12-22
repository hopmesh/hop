package sh.hopme.bearers.meshtastic

/** Shared by selection updates and the actual discovery-to-connect callback. */
internal class MeshRadioSelection {
    private val lock = Any()
    private var selected: String? = null
    fun get(): String? = synchronized(lock) { selected }
    fun set(id: String?): Boolean = synchronized(lock) {
        if (selected == id) false else { selected = id; true }
    }
    fun discovered(id: String, bonded: Boolean, requireBonded: Boolean, inventory: Boolean, connect: () -> Unit) {
        synchronized(lock) {
            if (!inventory && selected != null && id.equals(selected, ignoreCase = true) && (!requireBonded || bonded)) connect()
        }
    }
}
