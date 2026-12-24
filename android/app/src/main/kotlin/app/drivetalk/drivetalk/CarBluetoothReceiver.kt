package app.drivetalk.drivetalk

import android.bluetooth.BluetoothDevice
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * The car's Bluetooth connected / disconnected → trip started / ended (only
 * the cars the user picked, and only with automatic availability turned on).
 */
class CarBluetoothReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val store = DrivingStore(context)
        val cars = store.carAddresses
        if (!store.enabled || cars.isEmpty()) return
        @Suppress("DEPRECATION")
        val device: BluetoothDevice? = intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
        val address = try { device?.address } catch (e: SecurityException) { null }
        if (address == null || cars.none { it.equals(address, ignoreCase = true) }) return
        when (intent.action) {
            BluetoothDevice.ACTION_ACL_CONNECTED -> {
                store.carOffAt = 0L
                DrivingReceiver.onVehicle(context, true, "car bluetooth")
            }
            // Not available from this moment, whatever turned it on — the
            // trip, a routine or a button (owner, 2026-12-24).
            BluetoothDevice.ACTION_ACL_DISCONNECTED -> {
                // Another of my chosen devices (some cars show two) is still
                // connected: still in the car.
                if (CarLink.connected(context, except = address) == true) return
                DrivingService.carOff(context, "car bluetooth off", DrivingReceiver.finishOnce(goAsync()))
            }
        }
    }
}
