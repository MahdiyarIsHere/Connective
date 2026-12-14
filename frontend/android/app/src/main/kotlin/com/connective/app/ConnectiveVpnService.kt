package com.connective.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.util.Log
import androidx.annotation.RequiresApi
import connective.libbox.BridgeOptions
import connective.libbox.BridgeSession
import connective.libbox.CommandServer
import connective.libbox.CommandServerHandler
import connective.libbox.ConnectionOwner
import connective.libbox.InterfaceUpdateListener
import connective.libbox.Libbox
import connective.libbox.LocalDNSTransport
import connective.libbox.NeighborUpdateListener
import connective.libbox.NetworkInterfaceIterator
import connective.libbox.OverrideOptions
import connective.libbox.PlatformInterface
import connective.libbox.PlatformUser
import connective.libbox.ShellSession
import connective.libbox.StringIterator
import connective.libbox.SystemProxyStatus
import connective.libbox.TunOptions
import connective.libbox.WIFIState
import java.net.NetworkInterface
import java.util.concurrent.Executors

/**
 * Real Android VpnService owning the VPN session.
 *
 * Data plane (verified against sing-box 1.14.1 experimental/libbox +
 * the official sing-box-for-android client):
 * - libbox CommandServer bound to this service + this PlatformInterface;
 * - [openTun] builds VpnService.Builder from TunOptions, calls
 *   establish(), returns the raw fd to libbox (the core never creates
 *   interfaces itself — no connective0, no ip/netsh, no auto_route
 *   host manipulation);
 * - per-app membership via include/exclude_package →
 *   addAllowed/DisallowedApplication (package names, never
 *   process_name);
 * - no bypass allowed while connected (setAllowBypass is never
 *   enabled); system-wide lockdown ("Block connections without VPN")
 *   stays OS-controlled and is surfaced honestly, never faked.
 *
 * Lifecycle contract:
 * - backgrounding / activity recreation: service (and VPN) keep
 *   running — the service is started, not bound;
 * - onRevoke (system took the VPN): engine notified, core stopped,
 *   state reported honestly;
 * - explicit full-close: MainActivity app.close → engine disconnect
 *   → stopCore → stopSelf;
 * - no boot receiver, no auto-connect: the service never starts
 *   itself.
 */
class ConnectiveVpnService :
    VpnService(),
    PlatformInterface,
    CommandServerHandler {

    companion object {
        private const val TAG = "ConnectiveVpn"
        private const val CHANNEL_ID = "connective-vpn"
        private const val NOTIF_ID = 1

        const val ACTION_START = "com.connective.app.START"
        const val ACTION_STOP = "com.connective.app.STOP"

        @Volatile
        var instance: ConnectiveVpnService? = null
            private set

        // Readiness is separate from existence: instance is published
        // at onCreate start, but libbox setup finishes later (or
        // fails). Consent granted must never be treated as ready.
        private val readyLock = Object()
        @Volatile
        var ready: Boolean = false
            private set

        fun setReady(v: Boolean) {
            synchronized(readyLock) {
                ready = v
                readyLock.notifyAll()
            }
        }

        /** Reset at a new instance's onCreate entry: a successor must
         * never inherit a predecessor's ready=true. */
        fun resetReady() {
            synchronized(readyLock) {
                ready = false
                readyLock.notifyAll()
            }
        }

        /** Generation-guarded clear: only the CURRENT instance may
         * clear readiness. A dying predecessor's onDestroy/onRevoke
         * racing a successor's onCreate previously clobbered the new
         * instance's ready=true, stranding callers in awaitReady. */
        fun clearReadyFor(owner: ConnectiveVpnService) {
            synchronized(readyLock) {
                if (instance === owner) {
                    ready = false
                    readyLock.notifyAll()
                }
            }
        }

        /** Bounded wait for libbox setup; called off the UI thread. */
        fun awaitReady(timeoutMs: Long): Boolean {
            val deadline = System.currentTimeMillis() + timeoutMs
            synchronized(readyLock) {
                while (!ready) {
                    val left = deadline - System.currentTimeMillis()
                    if (left <= 0) return false
                    try {
                        readyLock.wait(left)
                    } catch (_: InterruptedException) {
                        return ready
                    }
                }
                return true
            }
        }

        fun ensureRunning(context: android.content.Context) {
            // Check-then-start under the ready lock: two racing
            // callers (engine recover + UI connect) must not both
            // fire startForegroundService for one successor.
            synchronized(readyLock) {
                if (instance == null) EngineHolder.startVpnService(context)
            }
        }
    }

    private lateinit var networkMonitor: NetworkMonitor
    private lateinit var localDNS: AndroidLocalDNS

    // Cross-thread service state (main lifecycle thread, Go engine
    // goroutines via gomobile, libbox TUN thread, Kotlin pollers):
    // commandServer/tunFd are published volatile and mutated under
    // tunLock; stats sampling under statsLock; stopCore serialized
    // by stopLock. Plain vars here previously raced (double-close,
    // lost fd assignment, torn stats reads).
    @Volatile
    private var commandServer: CommandServer? = null

    @Volatile
    private var tunFd: ParcelFileDescriptor? = null

    private val tunLock = Any()
    private val statsLock = Any()
    private val stopLock = Any()
    @Volatile private var coreNeedsClose = false

    // Revoke handling must never block the main thread (onRevoke is
    // a main-thread lifecycle callback; the Go stop path blocks on
    // connMu + JNI closeService). Daemon thread, single-flight queue.
    private val bgExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "vpn-revoke").apply { isDaemon = true }
    }

    @Volatile
    private var myInterfaceName: String? = null

    @Volatile
    private var activeConfig: String? = null

    // Clash-API sampling for real traffic numbers.
    private var lastUpTotal = 0L
    private var lastDownTotal = 0L
    private var lastStatsAt = 0L

    // IFF_* without hidden-API reflection (values are stable ABI).
    private object Iff {
        const val UP = 0x1
        const val RUNNING = 0x40
        const val LOOPBACK = 0x8
        const val POINTOPOINT = 0x10
        const val MULTICAST = 0x1000
    }

    override fun onCreate() {
        super.onCreate()
        DebugLog.init(this)
        resetReady()
        instance = this
        DebugLog.i("Kotlin", "VpnService onCreate sdk=${Build.VERSION.SDK_INT} abi=${Build.SUPPORTED_ABIS.firstOrNull()}")
        createChannel()
        networkMonitor = NetworkMonitor(this)
        networkMonitor.start()
        localDNS = AndroidLocalDNS(networkMonitor)
        val t0 = System.currentTimeMillis()
        try {
            val base = filesDir.absolutePath + "/libbox"
            val setup = connective.libbox.SetupOptions()
            setup.basePath = "$base"
            setup.workingPath = "$base/work"
            setup.tempPath = "$cacheDir/libbox"
            setup.fixAndroidStack = true
            // Required for sing-box's own log lines to reach
            // writeDebugMessage (daemon forwards only when debug):
            // without it outbound/DNS errors are invisible in the
            // session log and "TUN up, no traffic" is undiagnosable.
            setup.debug = true
            setup.appVersion = BuildConfig.VERSION_NAME
            DebugLog.i("Kotlin", "Libbox.setup begin base=$base")
            Libbox.setup(setup)
            val libboxVersion = try {
                Libbox.version()
            } catch (_: Exception) {
                "unknown"
            }
            DebugLog.i("Kotlin", "Libbox.setup ok libboxVersion=$libboxVersion")
            val server = Libbox.newCommandServer(this, this)
            server.start()
            commandServer = server
            if (instance === this) setReady(true)
            DebugLog.i("Kotlin", "libbox CommandServer started in ${System.currentTimeMillis() - t0}ms")
            Log.i(TAG, "libbox command server started")
        } catch (e: Exception) {
            DebugLog.e("Kotlin", "libbox setup FAILED after ${System.currentTimeMillis() - t0}ms err=${e.message}", e)
            Log.e(TAG, "libbox setup failed", e)
            EngineHolder.emit(
                "event.log",
                mapOf("level" to 3, "message" to "VPN core failed to initialize: ${e.message}"),
            )
            // Never leave a fake-alive instance: ensureRunning must
            // be able to retry on the next connect tap.
            if (instance === this) {
                setReady(false)
                instance = null
            }
            stopSelf()
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        DebugLog.i("Kotlin", "VpnService onStartCommand action=${intent?.action} flags=$flags startId=$startId")
        when (intent?.action) {
            ACTION_STOP -> {
                clearReadyFor(this)
                bgExecutor.execute {
                    try {
                        if (instance === this) EngineHolder.peek()?.disconnect()
                    } catch (e: Exception) {
                        DebugLog.w("Kotlin", "notification disconnect failed: ${e.message}")
                    } finally {
                        stopVpn("service stop requested")
                        stopSelf(startId)
                    }
                }
                return START_NOT_STICKY
            }
        }
        goForeground("Connective VPN is starting…")
        // START_NOT_STICKY on purpose: after a crash the system must
        // NOT resurrect the VPN by itself — that would be boot-style
        // auto-connect through the back door.
        return START_NOT_STICKY
    }

    override fun onRevoke() {
        clearReadyFor(this)
        DebugLog.e("Kotlin", "VPN REVOKED by system (unexpected failure, not user action)")
        Log.w(TAG, "VPN revoked by system")
        // Event first (cheap, main thread), then ALL blocking work
        // (Go connMu + StopCore JNI) on the background executor:
        // previously onRevoke blocked the main thread for the whole
        // engine stop and then stopped the core a SECOND time via
        // stopVpn — freeze/ANR risk on every revoke.
        EngineHolder.emit("event.vpnRevoked", mapOf("reason" to "revoked"))
        bgExecutor.execute {
            try {
                EngineHolder.peek()?.onVpnRevoked()
                DebugLog.i("Kotlin", "engine OnVpnRevoked notified")
            } catch (e: Exception) {
                DebugLog.e("Kotlin", "engine OnVpnRevoked FAILED err=${e.message}", e)
                Log.w(TAG, "onVpnRevoked: ${e.message}")
            }
            stopVpn("revoked")
            stopSelf()
        }
    }

    override fun onDestroy() {
        DebugLog.i("Kotlin", "VpnService onDestroy")
        if (instance === this) ConnectionWidget.refresh(this, false)
        clearReadyFor(this)
        if (instance === this) instance = null
        stopVpn("service destroyed")
        try {
            networkMonitor.stop()
        } catch (e: Exception) {
            DebugLog.w("Kotlin", "networkMonitor.stop FAILED err=${e.message}")
        }
        try {
            commandServer?.close()
            DebugLog.i("Kotlin", "libbox CommandServer closed")
        } catch (e: Exception) {
            DebugLog.e("Kotlin", "CommandServer.close FAILED err=${e.message}", e)
        }
        commandServer = null
        bgExecutor.shutdown()
        if (instance === this) instance = null
        DebugLog.flush()
        super.onDestroy()
    }

    // --- engine Controller surface (called from Go) ---

    /** Hands config JSON to libbox. Throws on any failure — the engine
     * turns it into an error state, never fake "Connected". */
    fun startCore(configJSON: String) {
        val server = commandServer
            ?: throw IllegalStateException("libbox command server not initialized")
        DebugLog.i("Kotlin", "startCore begin configBytes=${configJSON.length} summary=[${configSummary(configJSON)}]")
        goForeground("Connective VPN is starting…")
        activeConfig = configJSON
        synchronized(statsLock) {
            lastUpTotal = 0; lastDownTotal = 0; lastStatsAt = 0
        }
        val override = OverrideOptions()
        // Append-only semantics upstream (daemon appends OverrideOptions
        // to the tun inbound lists): in include mode our own package
        // must ride the VPN or the engine's own probes + stats fetches
        // break. Config lists from the Go engine stay authoritative.
        val include = tunPackages(configJSON, "include_package")
        if (include != null) {
            val effective = include + packageName
            DebugLog.i("Kotlin", "startCore include-mode packages=${effective.size} (own package appended)")
            override.includePackage = BoxStringArray(effective)
        } else {
            val exclude = tunPackages(configJSON, "exclude_package")
            DebugLog.i("Kotlin", "startCore split packages include=none exclude=${exclude?.size ?: 0}")
        }
        val t0 = System.currentTimeMillis()
        try {
            coreNeedsClose = true
            server.startOrReloadService(configJSON, override)
        } catch (e: Exception) {
            activeConfig = null
            DebugLog.e(
                "Kotlin",
                "startOrReloadService FAILED after ${System.currentTimeMillis() - t0}ms " +
                    "(config rejected, outbound failed, or openTun threw) err=${e.message}",
                e,
            )
            throw e
        }
        DebugLog.i("Kotlin", "startOrReloadService ok in ${System.currentTimeMillis() - t0}ms (TUN established via openTun below, if logged)")
        goForeground("Connective VPN is active")
    }

    /** One safe line about the config: outbound types, TUN/DNS/route
     * posture, split counts. Never raw JSON (secrets by construction). */
    private fun configSummary(configJSON: String): String {
        return try {
            val root = org.json.JSONObject(configJSON)
            val outbounds = root.optJSONArray("outbounds")
            val types = mutableMapOf<String, Int>()
            if (outbounds != null) {
                for (i in 0 until outbounds.length()) {
                    val t = outbounds.optJSONObject(i)?.optString("type", "?") ?: "?"
                    types[t] = (types[t] ?: 0) + 1
                }
            }
            val exp = root.optJSONObject("experimental")?.optJSONObject("clash_api")
            "outbounds=$types clashApi=${exp != null}"
        } catch (e: Exception) {
            "unparsable(${configJSON.length}b)"
        }
    }

    fun stopCore() {
        // Serialized: Go disconnect, revoke-bg and lifecycle stops
        // can arrive concurrently; closeService twice raced before.
        synchronized(stopLock) {
            DebugLog.i("Kotlin", "stopCore begin")
            activeConfig = null
            var failure: Exception? = null
            try {
                if (coreNeedsClose) {
                    commandServer?.closeService()
                    coreNeedsClose = false
                }
                DebugLog.i("Kotlin", "libbox closeService ok")
            } catch (e: Exception) {
                DebugLog.e("Kotlin", "closeService FAILED err=${e.message}", e)
                Log.w(TAG, "closeService: ${e.message}")
                failure = e
            }
            closeTun()
            stopForeground(STOP_FOREGROUND_REMOVE)
            ConnectionWidget.refresh(this, false)
            DebugLog.i("Kotlin", "stopCore done (TUN closed, foreground removed)")
            // Surface a failed closeService to the engine caller instead
            // of reporting a clean stop over a possibly-live core.
            // Lifecycle callers go through stopVpn below, which catches.
            failure?.let { throw it }
        }
    }

    private fun stopVpn(reason: String) {
        Log.i(TAG, "stopVpn: $reason")
        try {
            stopCore()
        } catch (e: Exception) {
            // Service lifecycle (onDestroy/onRevoke) must never crash
            // on a failed core close; the TUN is already closed above.
            DebugLog.w("Kotlin", "stopVpn($reason) stopCore FAILED err=${e.message} (contained)")
        }
    }

    /** Real clash-API totals over loopback (never routed into the TUN
     * on Android). Returns JSON {up,down,upTotal,downTotal} with rates
     * computed from real deltas — nothing estimated. */
    fun fetchStats(): String {
        val cfg = activeConfig
            ?: throw IllegalStateException("not connected")
        val (port, secret) = clashEndpoint(cfg)
            ?: throw IllegalStateException("stats unavailable (no clash api)")
        DebugLog.d("Kotlin", "fetchStats begin clash=127.0.0.1:$port")
        val url = java.net.URL("http://127.0.0.1:$port/connections")
        val conn = url.openConnection(java.net.Proxy.NO_PROXY) as java.net.HttpURLConnection
        try {
            conn.instanceFollowRedirects = false
            conn.connectTimeout = 4000
            conn.readTimeout = 4000
            // NOTE: the real secret goes on the wire here; it is never
            // logged (only the port appears in diagnostics).
            if (secret.isNotEmpty()) conn.setRequestProperty("Authorization", "Bearer $secret")
            if (conn.responseCode != 200) {
                DebugLog.w("Kotlin", "fetchStats clash api HTTP ${conn.responseCode} (control-plane failure, not traffic)")
                throw IllegalStateException("clash api: ${conn.responseCode}")
            }
            val body = conn.inputStream.bufferedReader().readText()
            val json = org.json.JSONObject(body)
            val up = json.optLong("uploadTotal", 0)
            val down = json.optLong("downloadTotal", 0)
            val now = android.os.SystemClock.elapsedRealtime()
            var upRate = 0L
            var downRate = 0L
            // Rate state is mutated by the health goroutine AND the
            // UI stats poll concurrently: compute+store atomically.
            synchronized(statsLock) {
                check(activeConfig === cfg) { "stats session ended" }
                if (lastStatsAt > 0 && now > lastStatsAt) {
                    val dt = (now - lastStatsAt) / 1000.0
                    if (dt > 0) {
                        upRate = ((up - lastUpTotal) / dt).toLong().coerceAtLeast(0)
                        downRate = ((down - lastDownTotal) / dt).toLong().coerceAtLeast(0)
                    }
                }
                lastUpTotal = up; lastDownTotal = down; lastStatsAt = now
            }
            return org.json.JSONObject()
                .put("up", upRate).put("down", downRate)
                .put("upTotal", up).put("downTotal", down)
                .toString()
        } finally {
            conn.disconnect()
        }
    }

    private fun clashEndpoint(configJSON: String): Pair<Int, String>? {
        return try {
            val exp = org.json.JSONObject(configJSON)
                .optJSONObject("experimental")?.optJSONObject("clash_api") ?: return null
            val controller = exp.optString("external_controller", "")
            val port = controller.substringAfterLast(":").toIntOrNull() ?: return null
            port to exp.optString("secret", "")
        } catch (_: Exception) {
            null
        }
    }

    private fun tunPackages(configJSON: String, key: String): List<String>? {
        return try {
            val inbounds = org.json.JSONObject(configJSON).optJSONArray("inbounds") ?: return null
            for (i in 0 until inbounds.length()) {
                val inbound = inbounds.optJSONObject(i) ?: continue
                if (inbound.optString("type") != "tun") continue
                if (!inbound.has(key)) return null
                val arr = inbound.optJSONArray(key) ?: return null
                return (0 until arr.length()).map { arr.optString(it) }
            }
            null
        } catch (_: Exception) {
            null
        }
    }

    fun onUnderlyingNetworkChanged(available: Boolean) {
        DebugLog.i("Kotlin", "underlying network changed available=$available")
        try {
            val st = EngineHolder.peek()?.onNetworkChanged(available)
            DebugLog.d("Kotlin", "engine onNetworkChanged -> $st")
        } catch (e: Exception) {
            DebugLog.e("Kotlin", "engine onNetworkChanged FAILED err=${e.message}", e)
            Log.w(TAG, "onNetworkChanged: ${e.message}")
        }
        EngineHolder.emit("event.network", mapOf("available" to available))
    }

    // --- notification ---

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < 26) return
        val mgr = getSystemService(NotificationManager::class.java)
        mgr.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID, "Connective VPN",
                NotificationManager.IMPORTANCE_LOW,
            ),
        )
    }

    private fun goForeground(text: String) {
        val stopIntent = PendingIntent.getService(
            this, 0,
            Intent(this, ConnectiveVpnService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        // getLaunchIntentForPackage is nullable; fall back to an
        // explicit MainActivity intent so the notification always opens.
        val launchTarget = packageManager.getLaunchIntentForPackage(packageName)
            ?: Intent(this, MainActivity::class.java)
        val openIntent = PendingIntent.getActivity(
            this, 0,
            launchTarget,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notif = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("Connective")
            .setContentText(text)
            .setSmallIcon(android.R.drawable.ic_lock_lock)
            .setContentIntent(openIntent)
            .addAction(android.R.drawable.ic_menu_view, "Servers", PendingIntent.getActivity(this, 2,
                Intent(this, MainActivity::class.java).setAction("com.connective.app.SERVERS"), PendingIntent.FLAG_IMMUTABLE))
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Disconnect", stopIntent)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(
                NOTIF_ID, notif,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
        } else {
            @Suppress("DEPRECATION")
            startForeground(NOTIF_ID, notif)
        }
    }

    private fun closeTun() {
        synchronized(tunLock) {
            val fd = tunFd ?: return
            DebugLog.i("Kotlin", "TUN fd closing")
            try {
                fd.close()
            } catch (e: Exception) {
                DebugLog.w("Kotlin", "TUN fd close FAILED err=${e.message}")
            }
            tunFd = null
        }
    }

    // --- libbox PlatformInterface ---

    /** Strips an IPv6 zone id ("fe80::1%wlan0" → "fe80::1"). The
     * core parses these strings with netip.ParsePrefix, which rejects
     * zones with a Go panic that aborts the whole process (2026-10-02
     * on-device SIGABRT in libbox NetworkInterfaces). Zone ids are
     * meaningless to the core — it only needs address/prefix. */
    private fun stripZone(host: String?): String? {
        if (host == null) return null
        val bare = host.substringBefore('%')
        return bare.ifEmpty { null }
    }

    override fun localDNSTransport(): LocalDNSTransport = localDNS

    override fun usePlatformAutoDetectInterfaceControl(): Boolean = true

    override fun autoDetectInterfaceControl(fd: Int) {
        // Core sockets must not re-enter the TUN or handshakes loop
        // forever. A refused protect() (not prepared/revoked) must
        // fail this dial loudly — logging only left a live-looking
        // tunnel whose every core socket looped into itself ("TUN up
        // but no traffic"). Mirrors ServiceController.protectFd.
        if (!protect(fd)) {
            DebugLog.e("Kotlin", "autoDetectInterfaceControl: protect($fd) refused — failing dial")
            EngineHolder.emit(
                "event.log",
                mapOf("level" to 3, "message" to "VPN socket protection refused (protect($fd)); connection cannot establish"),
            )
            throw IllegalStateException("android: protect($fd) refused")
        }
    }

    /**
     * Builds the VPN interface from TunOptions and hands the raw fd to
     * libbox — the verified upstream mechanism. Adds 0.0.0.0/0 + ::/0
     * (or explicit ranges), the core's DNS, and per-app
     * allow/disallow lists. Never enables bypass: while connected no
     * app may route around the TUN. Throws loudly on any failure.
     */
    override fun openTun(options: TunOptions): Int {
        DebugLog.i("Kotlin", "openTun begin (libbox requests TUN fd)")
        if (VpnService.prepare(this) != null) {
            DebugLog.e("Kotlin", "openTun FAILED: missing vpn permission")
            error("android: missing vpn permission")
        }
        val t0 = System.currentTimeMillis()
        // MTU: never pass the raw TunOptions value to the builder.
        // 0/absent means the safe default (1500, settings.DefaultMTU);
        // clamp into the supported 1280..9000 range so a bogus value
        // cannot make establish() fail obscurely or black-hole large
        // packets over a 1500-byte physical path when left at 9000
        // by a stale config — the logged effective value is the truth.
        val effectiveMtu = when {
            options.mtu <= 0 -> 1500
            options.mtu < 1280 -> 1280
            options.mtu > 9000 -> 9000
            else -> options.mtu
        }
        // Pin the TUN to the current underlying (non-VPN) network:
        // without setUnderlyingNetworks there is no guarantee the
        // system keeps the tunnel's egress off the VPN itself, and
        // with no underlying network at all establish() must fail
        // loudly instead of creating a black hole. Handover to a
        // replacement network is surfaced by NetworkMonitor and the
        // engine's health/recover path then restarts the core onto
        // the new underlying network.
        val underlying = networkMonitor.defaultNetwork ?: run {
            DebugLog.e("Kotlin", "openTun FAILED: no underlying network (offline?)")
            error("android: no underlying network")
        }
        val builder = Builder()
            .setSession("Connective")
            .setMtu(effectiveMtu)
            .setUnderlyingNetworks(arrayOf(underlying))

        if (Build.VERSION.SDK_INT >= 29) {
            // Metered follows the REAL underlying network, not a
            // hardcoded false: claiming "unmetered" over a cellular
            // link tricks apps/system updates into burning data.
            val cm = getSystemService(ConnectivityManager::class.java)
            val metered = !(cm.getNetworkCapabilities(underlying)
                ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) == true)
            builder.setMetered(metered)
        }

        // Builder.addAddress shares the same check() as the route
        // methods ("Bad address" for loopback/any-local). Our TUN
        // addresses (172.19.0.1/30, fdfe:dcba:9876::1/126) are safe;
        // guard per-address anyway so a future config change degrades
        // one family loudly instead of aborting establish() entirely
        // (with zero valid addresses establish() still fails below).
        val addrs4 = mutableListOf<String>()
        val v4 = options.inet4Address
        while (v4.hasNext()) {
            val a = v4.next()
            try {
                builder.addAddress(a.address(), a.prefix().toInt())
                addrs4.add("${a.address()}/${a.prefix()}")
            } catch (e: IllegalArgumentException) {
                DebugLog.w("Kotlin", "openTun: skipping inet4 address ${a.address()}/${a.prefix()} (${e.message})")
            }
        }
        val addrs6 = mutableListOf<String>()
        val v6 = options.inet6Address
        while (v6.hasNext()) {
            val a = v6.next()
            try {
                builder.addAddress(a.address(), a.prefix().toInt())
                addrs6.add("${a.address()}/${a.prefix()}")
            } catch (e: IllegalArgumentException) {
                DebugLog.w("Kotlin", "openTun: skipping inet6 address ${a.address()}/${a.prefix()} (${e.message})")
            }
        }

        val dnsServers = mutableListOf<String>()
        var routes4 = 0
        var routes6 = 0
        val allowed = mutableListOf<String>()
        var includeRequested = false
        val disallowed = mutableListOf<String>()
        if (options.autoRoute) {
            if (options.dnsMode?.value != Libbox.DNSModeDisabled) {
                val dns = options.dnsServerAddress
                while (dns.hasNext()) {
                    val d = dns.next()
                    try {
                        // Builder.addDnsServer throws
                        // IllegalArgumentException("Bad address") for
                        // loopback/any-local servers; one bad DNS entry
                        // must not abort the whole TUN establishment.
                        builder.addDnsServer(d)
                        dnsServers.add(d)
                    } catch (e: IllegalArgumentException) {
                        DebugLog.w("Kotlin", "openTun: skipping DNS server $d (${e.message})")
                    }
                }
            }
            if (Build.VERSION.SDK_INT >= 33) {
                // VpnService.Builder routes through check(), which
                // throws IllegalArgumentException("Bad address") for
                // any loopback prefix address (127.0.0.0/8, ::1) —
                // surfaced by gomobile/libbox bare as "configure
                // tun interface: Bad address" (2026-12-09 on-device).
                // Loopback never enters the TUN (and the core's route
                // rules already send it direct), so skip loopback
                // routes/exclusions per-item instead of aborting
                // establish(). The Go layers filter these too; this
                // is defense in depth for anything they miss.
                fun routePrefixOrNull(pfx: connective.libbox.RoutePrefix, what: String): android.net.IpPrefix? {
                    val ip = toIpPrefix(pfx)
                    if (ip.address.isLoopbackAddress) {
                        DebugLog.w("Kotlin", "openTun: skipping loopback $what route ${pfx.address()}/${pfx.prefix()}")
                        return null
                    }
                    return ip
                }
                val r4 = options.inet4RouteAddress
                if (r4.hasNext()) {
                    while (r4.hasNext()) {
                        val pfx = r4.next()
                        val p = routePrefixOrNull(pfx, "inet4") ?: continue
                        try {
                            builder.addRoute(p)
                            routes4++
                        } catch (e: IllegalArgumentException) {
                            DebugLog.w("Kotlin", "openTun: skipping inet4 route ${pfx.address()}/${pfx.prefix()} (${e.message})")
                        }
                    }
                } else if (addrs4.isNotEmpty()) {
                    routes4++
                    builder.addRoute("0.0.0.0", 0)
                }
                val r6 = options.inet6RouteAddress
                if (r6.hasNext()) {
                    while (r6.hasNext()) {
                        val pfx = r6.next()
                        val p = routePrefixOrNull(pfx, "inet6") ?: continue
                        try {
                            builder.addRoute(p)
                            routes6++
                        } catch (e: IllegalArgumentException) {
                            DebugLog.w("Kotlin", "openTun: skipping inet6 route ${pfx.address()}/${pfx.prefix()} (${e.message})")
                        }
                    }
                } else if (addrs6.isNotEmpty()) {
                    routes6++
                    builder.addRoute("::", 0)
                }
                val e4 = options.inet4RouteExcludeAddress
                while (e4.hasNext()) {
                    val pfx = e4.next()
                    val p = routePrefixOrNull(pfx, "inet4 exclude") ?: continue
                    try {
                        builder.excludeRoute(p)
                    } catch (e: IllegalArgumentException) {
                        DebugLog.w("Kotlin", "openTun: skipping inet4 exclude ${pfx.address()}/${pfx.prefix()} (${e.message})")
                    }
                }
                val e6 = options.inet6RouteExcludeAddress
                while (e6.hasNext()) {
                    val pfx = e6.next()
                    val p = routePrefixOrNull(pfx, "inet6 exclude") ?: continue
                    try {
                        builder.excludeRoute(p)
                    } catch (e: IllegalArgumentException) {
                        DebugLog.w("Kotlin", "openTun: skipping inet6 exclude ${pfx.address()}/${pfx.prefix()} (${e.message})")
                    }
                }
            } else {
                // API 26-32 has no Builder.excludeRoute: route exclusions
                // cannot be expressed. Documented, not hidden — the real
                // anti-loop mechanism is socket-level protect() via
                // autoDetectInterfaceControl, which works on all APIs.
                DebugLog.d("Kotlin", "openTun: route exclusions unsupported below API 33 (relying on socket protect)")
                // Route ranges are the auto-route CIDR decomposition
                // with exclusions subtracted; a piece can still start
                // on a loopback address (e.g. excluding a 127/8 server
                // leaves 127.0.0.2/31), which Builder.addRoute rejects
                // with "Bad address". Skip such pieces per-item:
                // loopback space stays local by design.
                val r4 = options.inet4RouteRange
                if (r4.hasNext()) {
                    while (r4.hasNext()) {
                        val a = r4.next()
                        try {
                            builder.addRoute(a.address(), a.prefix().toInt())
                            routes4++
                        } catch (e: IllegalArgumentException) {
                            DebugLog.w("Kotlin", "openTun: skipping inet4 range route ${a.address()}/${a.prefix()} (${e.message})")
                        }
                    }
                }
                val r6 = options.inet6RouteRange
                if (r6.hasNext()) {
                    while (r6.hasNext()) {
                        val a = r6.next()
                        try {
                            builder.addRoute(a.address(), a.prefix().toInt())
                            routes6++
                        } catch (e: IllegalArgumentException) {
                            DebugLog.w("Kotlin", "openTun: skipping inet6 range route ${a.address()}/${a.prefix()} (${e.message})")
                        }
                    }
                }
            }

            if (routes4 == 0 && addrs4.isNotEmpty()) {
                DebugLog.w("Kotlin", "openTun: no inet4 routes, adding default route")
                builder.addRoute("0.0.0.0", 0)
                routes4++
            }
            if (routes6 == 0 && addrs6.isNotEmpty()) {
                DebugLog.w("Kotlin", "openTun: no inet6 routes, adding default route")
                builder.addRoute("::", 0)
                routes6++
            }

            val include = options.includePackage
            if (include.hasNext()) {
                includeRequested = true
                while (include.hasNext()) {
                    val pkg = include.next()
                    try {
                        builder.addAllowedApplication(pkg)
                        allowed.add(pkg)
                    } catch (e: Exception) {
                        DebugLog.w("Kotlin", "addAllowedApplication($pkg) FAILED err=${e.message}")
                        Log.w(TAG, "addAllowedApplication($pkg): ${e.message}")
                    }
                }
            }
            val exclude = options.excludePackage
            if (exclude.hasNext()) {
                while (exclude.hasNext()) {
                    val pkg = exclude.next()
                    // Own package must always ride the VPN (probes).
                    if (pkg == packageName) continue
                    try {
                        builder.addDisallowedApplication(pkg)
                        disallowed.add(pkg)
                    } catch (e: Exception) {
                        DebugLog.w("Kotlin", "addDisallowedApplication($pkg) FAILED err=${e.message}")
                        Log.w(TAG, "addDisallowedApplication($pkg): ${e.message}")
                    }
                }
            }
        }
        DebugLog.i(
            "Kotlin",
            "openTun builder mtu=$effectiveMtu addrs4=$addrs4 addrs6=$addrs6 " +
                "dns=$dnsServers routes=${routes4 + routes6} routes4=$routes4 routes6=$routes6 allowed=${allowed.size} disallowed=${disallowed.size}",
        )

        if (addrs4.isEmpty() && addrs6.isEmpty()) {
            error("android: TUN has no addresses")
        }
        if (options.autoRoute && routes4 + routes6 == 0) {
            error("android: TUN has no routes")
        }
        // A TUN with no DNS servers (empty list, DNS mode disabled is
        // the only legitimate absence, or every entry filtered as
        // loopback above) leaves every app on the VPN resolving via
        // fallbacks that may loop or fail silently. Refuse to
        // establish instead of reporting a DNS-broken tunnel as up.
        if (options.autoRoute && options.dnsMode?.value != Libbox.DNSModeDisabled && dnsServers.isEmpty()) {
            error("android: TUN has no DNS servers")
        }
        // Include mode where every selected package failed (uninstalled
        // or invalid) would silently capture only ourselves while the
        // UI claims the selected apps are protected. Fail loudly.
        if (includeRequested && allowed.none { it != packageName }) {
            error("android: split only mode: no selected app could be allowed")
        }
        val pfd = try {
            builder.establish()
        } catch (e: Exception) {
            DebugLog.e("Kotlin", "openTun establish() THREW after ${System.currentTimeMillis() - t0}ms err=${e.message}", e)
            throw e
        } ?: run {
            DebugLog.e("Kotlin", "openTun establish() returned null (not prepared or revoked)")
            error("android: the application is not prepared or is revoked")
        }
        synchronized(tunLock) {
            tunFd?.close()
            tunFd = pfd
        }
        DebugLog.i("Kotlin", "openTun establish() SUCCEEDED fd=${pfd.fd} in ${System.currentTimeMillis() - t0}ms (fd handed to libbox)")
        return pfd.fd
    }

    // IpPrefix ctor is API 21+; only *called* on the API 33+ path.
    @RequiresApi(33)
    private fun toIpPrefix(p: connective.libbox.RoutePrefix): android.net.IpPrefix {
        return android.net.IpPrefix(
            java.net.InetAddress.getByName(p.address()),
            p.prefix().toInt(),
        )
    }

    override fun useProcFS(): Boolean = Build.VERSION.SDK_INT < Build.VERSION_CODES.Q

    override fun findConnectionOwner(
        ipProtocol: Int,
        sourceAddress: String?,
        sourcePort: Int,
        destinationAddress: String?,
        destinationPort: Int,
    ): ConnectionOwner {
        // Only needed for process-aware route rules, which the Android
        // config never generates. API 29+ could answer via
        // getConnectionOwnerUid; fail loudly instead of guessing.
        throw UnsupportedOperationException("connection owner lookup unsupported (no process rules on Android)")
    }

    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener?) {
        networkMonitor.setListener(listener)
    }

    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener?) {
        networkMonitor.setListener(null)
    }

    override fun getInterfaces(): NetworkInterfaceIterator {
        val cm = getSystemService(ConnectivityManager::class.java)
        val out = mutableListOf<connective.libbox.NetworkInterface>()
        val mine = myInterfaceName
        for (network in cm.allNetworks) {
            val props = cm.getLinkProperties(network) ?: continue
            val caps = cm.getNetworkCapabilities(network) ?: continue
            // Never report any VPN transport (ours by name below, or
            // another app's) as an underlying interface: libbox would
            // treat the tunnel as the default egress (see
            // NetworkMonitor for the full failure mode).
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
            val name = props.interfaceName ?: continue
            if (name == mine) continue // never report our own TUN
            val ni = try {
                NetworkInterface.getByName(name)
            } catch (_: Exception) {
                null
            } ?: continue
            val box = connective.libbox.NetworkInterface()
            box.name = name
            box.dnsServer = BoxStringArray(
                props.dnsServers.mapNotNull { stripZone(it.hostAddress) },
            )
            // NOTE: no DNS search-domain field exists on this libbox
            // version's NetworkInterface; resolvers use dnsServer only.
            box.gateway = BoxStringArray(
                props.routes.filter { it.destination?.prefixLength == 0 }
                    .mapNotNull { it.gateway }
                    .filterNot { it.isAnyLocalAddress }
                    .mapNotNull { stripZone(it.hostAddress) },
            )
            box.type = networkMonitor.interfaceType(network)
            box.index = ni.index
            try {
                box.mtu = ni.mtu
            } catch (e: Exception) {
                Log.w(TAG, "mtu($name): ${e.message}")
            }
            box.addresses = BoxStringArray(
                ni.interfaceAddresses.mapNotNull { ia ->
                    val host = stripZone(ia.address?.hostAddress) ?: return@mapNotNull null
                    "$host/${ia.networkPrefixLength}"
                },
            )
            var flags = 0
            if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) {
                flags = flags or Iff.UP or Iff.RUNNING
            }
            if (ni.isLoopback) flags = flags or Iff.LOOPBACK
            if (ni.isPointToPoint) flags = flags or Iff.POINTOPOINT
            try {
                if (ni.supportsMulticast()) flags = flags or Iff.MULTICAST
            } catch (_: Exception) {
            }
            box.flags = flags
            box.metered = !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            out.add(box)
        }
        return object : NetworkInterfaceIterator {
            private val it = out.iterator()
            override fun hasNext(): Boolean = it.hasNext()
            override fun next(): connective.libbox.NetworkInterface = it.next()
        }
    }

    override fun underNetworkExtension(): Boolean = false

    override fun includeAllNetworks(): Boolean = false

    override fun readWIFIState(): WIFIState? = null // wifi-aware routing unconfigured

    override fun clearDNSCache() {}

    override fun sendNotification(notification: connective.libbox.Notification?) {
        val body = notification?.body ?: return
        goForeground(body)
    }

    override fun cancelNotification(identifier: String?, typeID: Int) {}

    override fun startNeighborMonitor(listener: NeighborUpdateListener?) {
        // Neighbor resolution needs privileges the sandbox lacks and
        // no generated config uses it. No-op by design, not by omission.
    }

    override fun closeNeighborMonitor(listener: NeighborUpdateListener?) {}

    override fun registerMyInterface(name: String?) {
        DebugLog.i("Kotlin", "libbox registered TUN interface name=$name")
        myInterfaceName = name
    }

    override fun usePlatformShell(): Boolean = false

    override fun checkPlatformShell() {
        throw UnsupportedOperationException("shell unsupported")
    }

    override fun openShellSession(
        user: PlatformUser?,
        command: String?,
        environ: StringIterator?,
        term: String?,
        rows: Int,
        cols: Int,
    ): ShellSession {
        throw UnsupportedOperationException("shell unsupported")
    }

    override fun lookupUser(username: String?): PlatformUser {
        throw UnsupportedOperationException("user lookup unsupported")
    }

    override fun lookupSFTPServer(): String {
        throw UnsupportedOperationException("sftp unsupported")
    }

    override fun readSystemSSHHostKey(): String {
        throw UnsupportedOperationException("ssh unsupported")
    }

    override fun tailscaleHostname(): String = ""

    override fun usePlatformBridge(): Boolean = false

    override fun createBridge(options: BridgeOptions?): BridgeSession {
        throw UnsupportedOperationException("bridge unsupported")
    }

    // --- libbox CommandServerHandler ---

    override fun serviceStop() {
        DebugLog.w("Kotlin", "libbox requested service stop")
        stopVpn("libbox requested stop")
        stopSelf()
    }

    override fun serviceReload() {
        throw UnsupportedOperationException("reload unsupported (reconnect instead)")
    }

    override fun getSystemProxyStatus(): SystemProxyStatus? = null // system proxy out of scope

    override fun setSystemProxyEnabled(enabled: Boolean) {
        throw UnsupportedOperationException("system proxy unsupported on Android prototype")
    }

    override fun triggerNativeCrash() {
        throw UnsupportedOperationException("crash reporting unsupported")
    }

    override fun writeDebugMessage(message: String?) {
        // sing-box's own voice, captured into the session file. This is
        // the only log output the libbox API offers; there is no
        // separate sing-box log stream to subscribe to.
        DebugLog.d("libbox", message ?: "")
        Log.d(TAG, message ?: "")
    }

    override fun connectSSHAgent(): Int {
        throw UnsupportedOperationException("ssh agent unsupported")
    }
}
