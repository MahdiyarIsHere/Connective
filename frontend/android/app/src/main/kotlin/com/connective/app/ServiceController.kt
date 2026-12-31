package com.connective.app

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.ParcelFileDescriptor
import connective.mobile.Controller

/**
 * Go-engine Controller implementation. Delegates data-plane calls to
 * the running [ConnectiveVpnService] and fails loudly when it is not
 * running — the engine must never observe fake success.
 *
 * Debug build: every call is timed and logged with outcome, so the
 * report shows exactly which side of the Go/Kotlin boundary failed.
 */
class ServiceController(appContext: Context) : Controller {
    private val app = appContext

    private fun service(): ConnectiveVpnService {
        // Self-start when absent (e.g. engine recovery after the
        // service died): consent persists system-wide until revoked,
        // and openTun re-checks prepare() loudly if it does not. The
        // service does not use START_STICKY resurrection.
        ConnectiveVpnService.ensureRunning(app)
        // Consent granted != service ready: onCreate/libbox setup is
        // async. Wait (bounded, Go calling thread, never UI) instead
        // of failing the first connect tap spuriously.
        if (!ConnectiveVpnService.awaitReady(15_000)) {
            throw IllegalStateException("vpn service not ready")
        }
        return ConnectiveVpnService.instance
            ?: throw IllegalStateException("vpn service not running")
    }

    /** Ready-or-throw for the bypass-ready ops: instance existence
     * during the setup window (before libbox is up) must fail loudly
     * instead of dereferencing a half-built service. */
    private fun readyService(op: String): ConnectiveVpnService {
        val s = ConnectiveVpnService.instance
            ?: throw IllegalStateException("vpn service not running ($op)")
        if (!ConnectiveVpnService.ready) {
            throw IllegalStateException("vpn service not ready ($op)")
        }
        return s
    }

    override fun startCore(configJSON: String?) {
        val t0 = System.currentTimeMillis()
        DebugLog.i("Kotlin", "Controller.startCore begin configBytes=${configJSON?.length ?: 0}")
        try {
            service().startCore(configJSON ?: "")
            DebugLog.i(
                "Kotlin",
                "Controller.startCore ok in ${System.currentTimeMillis() - t0}ms " +
                    "(libbox running, TUN handed over)",
            )
        } catch (e: Exception) {
            DebugLog.e(
                "Kotlin",
                "Controller.startCore FAILED after ${System.currentTimeMillis() - t0}ms " +
                    "serviceAlive=${ConnectiveVpnService.instance != null} err=${e.message}",
                e,
            )
            throw e
        }
    }

    override fun stopCore() {
        val t0 = System.currentTimeMillis()
        DebugLog.i("Kotlin", "Controller.stopCore begin")
        try {
            val inst = ConnectiveVpnService.instance
            if (inst == null) {
                // Nothing to stop: libbox lives inside the service,
                // so an absent service means no live core (truthful
                // idempotent no-op, not a fake success over a core).
                DebugLog.w("Kotlin", "Controller.stopCore: service already absent")
            } else {
                // Revoke and notification disconnect deliberately clear
                // readiness before asking Go to stop. Waiting for it here
                // would time out on the very service we need to close.
                inst.stopCore()
            }
            DebugLog.i("Kotlin", "Controller.stopCore ok in ${System.currentTimeMillis() - t0}ms")
        } catch (e: Exception) {
            DebugLog.e("Kotlin", "Controller.stopCore FAILED err=${e.message}", e)
            throw e
        }
    }

    // Go int32 maps to Java int in gomobile bindings.
    override fun protectFd(fd: Int) {
        val s = readyService("protectFd")
        if (!s.protect(fd)) {
            // A refused bypass must fail loudly: swallowing it made the
            // engine believe control-plane sockets bypass the TUN when
            // they actually traverse it (matching sing-box, whose own
            // outbound then cannot be told apart and can loop).
            DebugLog.e("Kotlin", "Controller.protectFd($fd) refused by VpnService")
            throw IllegalStateException("protectFd($fd) refused")
        } else {
            DebugLog.d("Kotlin", "Controller.protectFd($fd) ok")
        }
    }

    override fun bindVPNFd(fd: Int) {
        readyService("bindVPNFd")
        val cm = app.getSystemService(ConnectivityManager::class.java)
        val network = checkNotNull(cm.activeNetwork) { "No active network" }
        check(cm.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true) {
            "No active VPN for subscription refresh"
        }
        // Duplicate before binding: the Go dialer still owns the original fd.
        ParcelFileDescriptor.fromFd(fd).use { network.bindSocket(it.fileDescriptor) }
    }

    override fun fetchStats(): String {
        val s = readyService("fetchStats")
        try {
            val out = s.fetchStats()
            DebugLog.d("Kotlin", "Controller.fetchStats ok bytes=${out.length}")
            return out
        } catch (e: Exception) {
            DebugLog.w("Kotlin", "Controller.fetchStats FAILED err=${e.message}")
            throw e
        }
    }
}
