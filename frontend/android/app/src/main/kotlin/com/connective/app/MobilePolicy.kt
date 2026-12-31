package com.connective.app

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.VpnService
import android.net.wifi.WifiManager
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Local device preferences only. Never send SSIDs or key material to the engine. */
object MobilePolicy {
    fun prefs(c: Context) = c.getSharedPreferences("vpn-policy", Context.MODE_PRIVATE)
    const val RESUME = "com.connective.app.RESUME"
    const val AUTO = "com.connective.app.AUTO"

    @Suppress("DEPRECATION")
    fun uplink(c: Context): Network? {
        val cm = c.getSystemService(ConnectivityManager::class.java)
        return (listOfNotNull(cm.activeNetwork) + cm.allNetworks).firstOrNull {
            val caps = cm.getNetworkCapabilities(it) ?: return@firstOrNull false
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) && !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
        }
    }

    fun mtu(c: Context, network: Network? = uplink(c)) =
        network?.let { c.getSystemService(ConnectivityManager::class.java).getLinkProperties(it)?.mtu } ?: 0

    @Suppress("DEPRECATION")
    fun allowed(c: Context): Boolean {
        val p = prefs(c)
        if (p.getLong("until", 0) > System.currentTimeMillis()) return false
        val network = uplink(c) ?: return false
        val caps = c.getSystemService(ConnectivityManager::class.java).getNetworkCapabilities(network) ?: return false
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) && !p.getBoolean("cellular", true)) return false
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
            if (!p.getBoolean("wifi", true)) return false
            val trusted = p.getString("trusted", "").orEmpty().lines().filter { it.isNotBlank() }
            if (trusted.isNotEmpty()) {
                val ssid = runCatching { c.applicationContext.getSystemService(WifiManager::class.java).connectionInfo.ssid.removeSurrounding("\"") }.getOrNull()
                // An unreadable SSID is not evidence of a trusted network.
                if (ssid != WifiManager.UNKNOWN_SSID && ssid in trusted) return false
            }
        }
        return true
    }

    fun schedule(c: Context, until: Long) {
        val alarm = c.getSystemService(AlarmManager::class.java)
        val intent = PendingIntent.getBroadcast(c, 7, Intent(c, VpnStartup::class.java).setAction(RESUME), PendingIntent.FLAG_IMMUTABLE)
        if (until == 0L) alarm.cancel(intent)
        else alarm.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, until, intent)
        prefs(c).edit().putLong("until", until).apply()
    }

    // Wrap the portable backup password using a non-exportable, app-specific key.
    @Synchronized fun backupKey(c: Context, op: String, value: String?): String {
        val alias = "ConnectiveScheduledBackup"
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val prefs = prefs(c)
        if (op == "clear") {
            ks.deleteEntry(alias)
            check(prefs.edit().remove("wrapped").commit())
            return ""
        }
        if (op == "store" && !ks.containsAlias(alias)) {
            KeyGenerator.getInstance("AES", "AndroidKeyStore").apply {
                init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
                generateKey()
            }
        }
        val key = ks.getKey(alias, null) as SecretKey
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        if (op == "store") {
            cipher.init(Cipher.ENCRYPT_MODE, key)
            val wrapped = cipher.iv + cipher.doFinal(requireNotNull(value).toByteArray())
            check(prefs.edit().putString("wrapped", Base64.encodeToString(wrapped, Base64.NO_WRAP)).commit())
            return ""
        }
        require(op == "lookup")
        val data = Base64.decode(prefs.getString("wrapped", ""), Base64.NO_WRAP)
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, data, 0, 12))
        return String(cipher.doFinal(data, 12, data.size - 12), Charsets.UTF_8)
    }
}

class VpnStartup : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val policy = MobilePolicy.prefs(context)
        val until = policy.getLong("until", 0)
        if (intent.action == Intent.ACTION_BOOT_COMPLETED) {
            if (until > System.currentTimeMillis()) {
                MobilePolicy.schedule(context, until)
                return
            }
            if (!policy.getBoolean("boot", false) && until == 0L) return
        } else if (intent.action != MobilePolicy.RESUME || until == 0L || until > System.currentTimeMillis()) return
        MobilePolicy.schedule(context, 0)
        if (VpnService.prepare(context) != null) return
        // Android can restrict background starts. Never launch a consent UI here.
        runCatching {
            context.startForegroundService(Intent(context, ConnectiveVpnService::class.java).setAction(MobilePolicy.AUTO))
        }.onFailure { DebugLog.w("Kotlin", "Automatic VPN start unavailable") }
    }
}
