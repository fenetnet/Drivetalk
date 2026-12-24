package app.drivetalk.drivetalk

import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.Context

/**
 * Is one of my chosen cars connected by Bluetooth right now? Android tells
 * when a car disconnects, but that message can be missed (battery saving, a
 * restart of the app) — so while available the service also looks itself.
 */
object CarLink {
    /** true / false, or null when the phone can't tell (never guess "gone"). */
    fun connected(context: Context, except: String? = null): Boolean? {
        val cars = DrivingStore(context).carAddresses.filterNot { it.equals(except, ignoreCase = true) }
        if (cars.isEmpty()) return null
        return try {
            val adapter = (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)
                ?.adapter ?: return null
            if (!adapter.isEnabled) return false
            val mine = adapter.bondedDevices.orEmpty()
                .filter { d -> cars.any { it.equals(d.address, ignoreCase = true) } }
            if (mine.isEmpty()) return null
            mine.any { isConnected(it) }
        } catch (e: Exception) {
            // No Bluetooth permission, or this Android doesn't say.
            null
        }
    }

    // Public in the system, just not in the SDK; throws where it's missing.
    private fun isConnected(device: BluetoothDevice): Boolean =
        device.javaClass.getMethod("isConnected").invoke(device) as Boolean
}
