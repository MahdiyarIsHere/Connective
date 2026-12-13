package com.connective.app

import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import androidx.annotation.RequiresApi
import connective.libbox.InterfaceUpdateListener

/**
 * Underlying-network monitor. Tracks the physical default network
 * (never the VPN interface itself) for three consumers:
 *
 * - [AndroidLocalDNS]: system DNS must be asked on the underlying
 *   network, or queries loop into the TUN;
 * - libbox default-interface monitor (auto_detect_interface):
 *   interface updates are forwarded to the registered
 *   InterfaceUpdateListener;
 * - the Go engine: loss/gain of the underlying network drives
 *   reconnecting/recovery (no polling).
 *
 * Registration mirrors the upstream client (DefaultNetworkListener):
 * listen-mode callbacks (registerNetworkCallback) deliver ALL
 * matching networks — including this app's own VPN once the TUN is
 * up — which poisons "default network" with the tunnel itself
 * (underlying DNS then queries via the VPN, local resolution loops
 * through the TUN/proxy it is trying to reach, and libbox is told
 * the tunnel is the default interface). Upstream therefore uses
 * registerBestMatchingNetworkCallback (API 31+) / requestNetwork
 * (API 28-30) / registerDefaultNetworkCallback (API 26-27). On top
 * of that, every callback here also explicitly ignores
 * TRANSPORT_VPN networks (defense in depth, and the API 26-27
 * default callback can still surface the VPN on some builds).
 */
class NetworkMonitor(private val service: ConnectiveVpnService) {
    private val connectivity: ConnectivityManager =
        service.getSystemService(ConnectivityManager::class.java)

    /** Current underlying default network (null when offline). */
    @Volatile
    var defaultNetwork: Network? = null
        private set

    @Volatile private var libboxListener: InterfaceUpdateListener? = null
    @Volatile
    private var registered = false
    private var callbackThread: HandlerThread? = null

    private fun isVpn(network: Network?): Boolean {
        if (network == null) return false
        // Unknown capabilities (null) must treat the network as
        // VPN-suspect, not as a safe underlying network: returning
        // false let a capability-less VPN network poison the
        // "default underlying" pick.
        val caps = connectivity.getNetworkCapabilities(network) ?: return true
        return caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
    }

    /** Best underlying candidate: active network if it isn't the VPN,
     * else the first non-VPN network with INTERNET. */
    private fun pickUnderlying(lost: Network? = null): Network? {
        val active = connectivity.activeNetwork
        if (active != null && active != lost && !isVpn(active)) return active
        for (n in connectivity.allNetworks) {
            if (n == lost || isVpn(n)) continue
            val caps = connectivity.getNetworkCapabilities(n) ?: continue
            if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) return n
        }
        return null
    }

    private fun updateUnderlying(network: Network?) {
        if (!registered || network == defaultNetwork) return
        defaultNetwork = network
        // Notify the engine before interface discovery, which can lag
        // the callback. Report replacements even when there was no gap.
        service.onUnderlyingNetworkChanged(network != null)
        pushInterfaceUpdate()
    }

    private val callback = object : ConnectivityManager.NetworkCallback() {
        private var pending: Network? = null

        override fun onAvailable(network: Network) {
            // Capabilities may only arrive in onCapabilitiesChanged.
            pending = network
            if (!isVpn(network)) {
                pending = null
                updateUnderlying(network)
            }
        }

        override fun onLost(network: Network) {
            if (network == pending) pending = null
            // Lost networks usually have null capabilities. Identity is
            // authoritative here, and a late loss must spare the new link.
            if (network == defaultNetwork) updateUnderlying(pickUnderlying(lost = network))
        }

        override fun onCapabilitiesChanged(
            network: Network,
            caps: NetworkCapabilities,
        ) {
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return
            if (network == defaultNetwork) {
                DebugLog.d("Kotlin", "network capabilities changed")
                pushInterfaceUpdate()
            } else if ((network == pending || defaultNetwork == null) &&
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            ) {
                pending = null
                updateUnderlying(network)
            }
        }

        override fun onLinkPropertiesChanged(network: Network, props: android.net.LinkProperties) {
            if (network == defaultNetwork && !isVpn(network)) {
                DebugLog.d("Kotlin", "network link properties changed")
                pushInterfaceUpdate()
            }
        }
    }

    fun start() {
        if (registered) return
        registered = true
        DebugLog.i("Kotlin", "network monitor start")
        val thread = HandlerThread("network-callback").apply { start() }
        callbackThread = thread
        val handler = Handler(thread.looper)
        defaultNetwork = pickUnderlying()
        val req = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
            .build()
        try {
            when {
                Build.VERSION.SDK_INT >= 31 ->
                    connectivity.registerBestMatchingNetworkCallback(req, callback, handler)
                Build.VERSION.SDK_INT >= 28 ->
                    connectivity.requestNetwork(req, callback, handler)
                else ->
                    connectivity.registerDefaultNetworkCallback(callback, handler)
            }
        } catch (e: Exception) {
            // Never let network tracking kill the service: fall back
            // to listen-mode (the VPN filter in the callbacks above
            // still keeps the tunnel out of defaultNetwork).
            DebugLog.w("Kotlin", "network callback registration FAILED (${e.message}); listen-mode fallback")
            connectivity.registerNetworkCallback(req, callback, handler)
        }
        DebugLog.i("Kotlin", "network monitor started defaultPresent=${defaultNetwork != null}")
    }

    fun stop() {
        if (!registered) return
        registered = false
        DebugLog.i("Kotlin", "network monitor stop")
        try {
            connectivity.unregisterNetworkCallback(callback)
        } catch (e: Exception) {
            DebugLog.w("Kotlin", "network monitor unregister FAILED err=${e.message}")
        }
        callbackThread?.quitSafely()
        callbackThread = null
        defaultNetwork = null
    }

    fun setListener(listener: InterfaceUpdateListener?) {
        libboxListener = listener
        if (listener != null) pushInterfaceUpdate()
    }

    /** Interface type mapping identical to the upstream client. */
    fun interfaceType(network: Network): Int {
        val caps = connectivity.getNetworkCapabilities(network)
            ?: return connective.libbox.Libbox.InterfaceTypeOther
        return when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ->
                connective.libbox.Libbox.InterfaceTypeWIFI
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) ->
                connective.libbox.Libbox.InterfaceTypeCellular
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ->
                connective.libbox.Libbox.InterfaceTypeEthernet
            else -> connective.libbox.Libbox.InterfaceTypeOther
        }
    }

    private fun pushInterfaceUpdate() {
        val listener = libboxListener ?: return
        val network = defaultNetwork
        if (network == null || isVpn(network)) {
            // Honest "no underlying interface" (libbox treats -1 as
            // unknown/lost) instead of silently keeping a stale one.
            try {
                listener.updateDefaultInterface("", -1, false, false)
            } catch (e: Exception) {
                DebugLog.w("Kotlin", "updateDefaultInterface(lost) FAILED err=${e.message}")
            }
            return
        }
        try {
            val caps = connectivity.getNetworkCapabilities(network)
            // Interface name/index can lag the callback (upstream
            // retries 10x100ms); pushing index 0 would make libbox
            // fail find-by-index and keep a stale default interface.
            var ifName: String? = null
            var index = 0
            for (attempt in 0 until 10) {
                val props = connectivity.getLinkProperties(network)
                val name = props?.interfaceName
                val ni = try {
                    if (name != null) java.net.NetworkInterface.getByName(name) else null
                } catch (_: Exception) {
                    null
                }
                if (name != null && ni != null) {
                    ifName = name
                    index = ni.index
                    break
                }
                Thread.sleep(100)
            }
            if (network != defaultNetwork || listener !== libboxListener) return
            if (ifName == null) {
                DebugLog.w("Kotlin", "interface update skipped: no interface name/index after retries")
                return
            }
            val expensive = caps?.hasCapability(
                NetworkCapabilities.NET_CAPABILITY_NOT_METERED,
            ) != true
            val constrained = caps?.hasCapability(
                NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED,
            ) != true
            try {
                listener.updateDefaultInterface(ifName, index, expensive, constrained)
                DebugLog.d("Kotlin", "interface update -> libbox if=$ifName idx=$index")
            } catch (e: Exception) {
                DebugLog.w("Kotlin", "updateDefaultInterface FAILED err=${e.message}")
                Log.w(TAG, "updateDefaultInterface: ${e.message}")
            }
        } catch (e: Exception) {
            DebugLog.w("Kotlin", "pushInterfaceUpdate FAILED err=${e.message}")
            Log.w(TAG, "pushInterfaceUpdate: ${e.message}")
        }
    }

    companion object {
        private const val TAG = "ConnectiveNet"
    }
}
