package com.connective.app

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.net.VpnService
import android.os.Build
import android.provider.Settings
import android.util.Base64
import android.util.Log
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * Flutter entry activity. Owns the MethodChannel/EventChannel pair
 * ("connective/backend", "connective/events") and the system VPN
 * consent flow. It never owns VPN state itself: the VpnService owns
 * the session, the Go engine owns business truth.
 *
 * Lifecycle contract (prototype requirement):
 * - backgrounding / activity recreation: nothing happens to the VPN;
 * - explicit "Close app": [closeApp] disconnects, stops the service,
 *   removes the task;
 * - reboot connections are separately opted into in Mobile settings.
 */
class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val TAG = "Connective"
        private const val METHODS = "connective/backend"
        private const val EVENTS = "connective/events"
        private const val CONSENT_REQUEST = 0xC0
        private const val WIFI_PERMISSION = 312
        var connectFromTile = false
    }

    private var actions: MethodChannel? = null
    private var wifiPermissionResult: MethodChannel.Result? = null

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != WIFI_PERMISSION) return
        val pending = wifiPermissionResult ?: return
        wifiPermissionResult = null
        val fine = permissions.indexOf(android.Manifest.permission.ACCESS_FINE_LOCATION)
        pending.success(grantResults.getOrNull(fine) == PackageManager.PERMISSION_GRANTED)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        actions?.invokeMethod("incoming", null)
    }

    private fun consumeAction(): String? {
        if (intent?.component?.className == "$packageName.WidgetLaunch") {
            setIntent(Intent())
            return "widget"
        }
        if (connectFromTile) {
            connectFromTile = false
            return "connect"
        }
        val action = when (intent?.action) {
            Intent.ACTION_SEND -> intent.getStringExtra(Intent.EXTRA_TEXT)?.take(65536)?.let { "share:$it" }
            "com.connective.app.SERVERS" -> "servers"
            "com.connective.app.OPEN" -> "open"
            else -> null
        }
        if (action != null) setIntent(Intent())
        return action
    }

    private val background = Executors.newCachedThreadPool()

    // backend.call must execute in arrival order: on the cached pool a
    // slow connect could still be running when a fast disconnect
    // overtook it and the two finished reversed. A single thread
    // serializes engine calls exactly as the Dart side sent them
    // (the Go engine itself also assumes one caller at a time).
    private val backend = Executors.newSingleThreadExecutor()

    // Urgent read-only calls (ping/state/stats/logs) run on the
    // cached pool instead: serializing them behind a 120s connect
    // made the Dart side report transport death for a healthy
    // engine (head-of-line blocking, bug40). These methods only
    // take the engine's short internal locks (mu/statsMu/log ring)
    // and never connMu-held connect state, so concurrency is safe;
    // everything mutating stays on the serialized `backend` thread.
    private val urgentMethods = setOf("ping", "state.get", "stats.get", "logs.get")

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        actions = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "connective/actions").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "take" -> result.success(consumeAction())
                    "allowAuto" -> result.success(MobilePolicy.allowed(this@MainActivity))
                    "trustedPermission" -> {
                        val fine = android.Manifest.permission.ACCESS_FINE_LOCATION
                        if (checkSelfPermission(fine) == PackageManager.PERMISSION_GRANTED) {
                            result.success(true)
                        } else if (wifiPermissionResult != null) {
                            result.error("busy", "Location permission request pending", null)
                        } else {
                            wifiPermissionResult = result
                            requestPermissions(arrayOf(android.Manifest.permission.ACCESS_COARSE_LOCATION, fine), WIFI_PERMISSION)
                        }
                    }
                    "vibrate" -> {
                        @Suppress("DEPRECATION")
                        getSystemService(android.os.Vibrator::class.java).vibrate(android.os.VibrationEffect.createOneShot(90, android.os.VibrationEffect.DEFAULT_AMPLITUDE))
                        result.success(null)
                    }
                    "backupKey" -> background.execute {
                        try {
                            result.success(MobilePolicy.backupKey(applicationContext, call.argument<String>("op").orEmpty(), call.argument("value")))
                        } catch (_: Exception) { result.error("keystore", "Secure storage unavailable", null) }
                    }
                    "pause" -> backend.execute {
                        try {
                            val minutes = call.argument<Int>("minutes") ?: 0
                            if (minutes == 0) MobilePolicy.schedule(applicationContext, 0)
                            else {
                                require(minutes in listOf(5, 15, 30, 60))
                                val engine = EngineHolder.ensure(applicationContext)
                                check(org.json.JSONObject(engine.handle("state.get", "{}")).optString("state") == "connected")
                                MobilePolicy.schedule(applicationContext, System.currentTimeMillis() + minutes * 60000L)
                                try { engine.disconnect() } catch (e: Exception) {
                                    MobilePolicy.schedule(applicationContext, 0)
                                    throw e
                                }
                            }
                            result.success(null)
                        } catch (_: Exception) { result.error("pause", "Cannot pause VPN", null) }
                    }
                    "pauseUntil" -> result.success(MobilePolicy.prefs(this@MainActivity).getLong("until", 0))
                    "state" -> {
                        val secure = android.view.WindowManager.LayoutParams.FLAG_SECURE
                        if (call.argument<Boolean>("secure") == true) window.addFlags(secure) else window.clearFlags(secure)
                        MobilePolicy.prefs(this@MainActivity).edit()
                            .putBoolean("boot", call.argument<Boolean>("boot") == true)
                            .putBoolean("wifi", call.argument<Boolean>("wifi") != false)
                            .putBoolean("cellular", call.argument<Boolean>("cellular") != false)
                            .putString("trusted", call.argument<String>("trusted"))
                            .putString("tile", call.argument<String>("tile"))
                            .putBoolean("details", call.argument<Boolean>("details") == true && call.argument<Boolean>("secure") != true)
                            .apply()
                        ConnectionWidget.refresh(this@MainActivity, call.argument<Boolean>("connected") == true, call.argument<String>("name") ?: "")
                        ConnectiveVpnService.instance?.updateDetails(call.argument<String>("status").orEmpty(), call.argument<String>("name").orEmpty())
                        result.success(null)
                    }
                    "batteryStatus" -> {
                        val power = getSystemService(android.os.PowerManager::class.java)
                        result.success(mapOf("optimized" to !power.isIgnoringBatteryOptimizations(packageName), "saving" to power.isPowerSaveMode))
                    }
                    "battery" -> {
                        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        DebugLog.init(this)
        DebugLog.i("Flutter-Activity", "configureFlutterEngine (channels binding)")

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENTS)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(args: Any?, events: EventChannel.EventSink) {
                    DebugLog.i("Kotlin", "EventChannel listener attached")
                    EngineHolder.attachSink(events)
                }

                override fun onCancel(args: Any?) {
                    DebugLog.i("Kotlin", "EventChannel listener detached")
                    EngineHolder.detachSink()
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHODS)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "backend.ping" -> {
                        // ensure() loads libgojni + opens the engine:
                        // never on the main (channel) thread.
                        background.execute {
                            try {
                                EngineHolder.ensure(this)
                                runOnUiThread { result.success(mapOf("version" to "1")) }
                            } catch (e: Exception) {
                                DebugLog.e("Kotlin", "backend.ping FAILED err=${e.message}", e)
                                runOnUiThread { result.error("UNAVAILABLE", e.message, null) }
                            }
                        }
                    }
                    "backend.call" -> {
                        val method = call.argument<String>("method")
                        @Suppress("UNCHECKED_CAST")
                        val payload = call.argument<Map<String, Any?>>("payload")
                        if (method == null) {
                            result.error("BAD_ARGS", "missing method", null)
                            return@setMethodCallHandler
                        }
                        if (method !in noisyMethods) {
                            DebugLog.d("Kotlin", "backend.call $method keys=${payload?.keys?.toList()}")
                        }
                        // The engine performs real network I/O (tests,
                        // subscription fetch, traffic verification) — never
                        // on the UI thread. Replies may arrive later; the
                        // Dart side budgets per-method timeouts. Mutating
                        // calls run on the serialized `backend` executor
                        // so they cannot overtake each other; urgent
                        // read-only calls take the cached pool (bug40).
                        val interrupt = if (method == "connection.disconnect") interruptConnect() else null
                        val executor = if (method in urgentMethods) background else backend
                        executor.execute {
                            val t0 = System.currentTimeMillis()
                            try {
                                interrupt?.get()
                                val engine = EngineHolder.ensure(this)
                                if (method == "connection.connect") {
                                    MobilePolicy.schedule(this, 0)
                                    engine.setUplinkMTU(MobilePolicy.mtu(this))
                                }
                                val out = engine.handle(method, toJson(payload))
                                val dt = System.currentTimeMillis() - t0
                                if (method !in noisyMethods) {
                                    DebugLog.d("Kotlin", "backend.call $method ok in ${dt}ms outBytes=${out.length}")
                                }
                                runOnUiThread {
                                    result.success(mapOf("payload" to fromJson(out)))
                                }
                            } catch (e: Exception) {
                                // Engine errors are application errors (bad
                                // link, no servers, core failure): surface
                                // the message, never fake success.
                                DebugLog.w(
                                    "Kotlin",
                                    "backend.call $method FAILED in ${System.currentTimeMillis() - t0}ms " +
                                        "err=${DebugLog.redact(e.message ?: e.toString())}",
                                )
                                runOnUiThread {
                                    result.success(mapOf("error" to (e.message ?: e.toString())))
                                }
                            }
                        }
                    }
                    "vpn.prepare" -> {
                        val intent = VpnService.prepare(this)
                        if (intent == null) {
                            // Consent already granted: make sure the
                            // service object exists for engine calls.
                            DebugLog.i("Kotlin", "vpn.prepare: consent already granted")
                            ConnectiveVpnService.ensureRunning(this)
                            result.success(mapOf("granted" to true, "consentRequired" to false))
                        } else {
                            DebugLog.i("Kotlin", "vpn.prepare: consent REQUIRED (system dialog needed)")
                            result.success(mapOf("granted" to false, "consentRequired" to true))
                        }
                    }
                    "vpn.requestConsent" -> {
                        val intent = VpnService.prepare(this)
                        if (intent == null) {
                            DebugLog.i("Kotlin", "vpn.requestConsent: already granted, no dialog")
                            ConnectiveVpnService.ensureRunning(this)
                            EngineHolder.emit("event.vpnConsent", mapOf("granted" to true))
                            result.success(true)
                        } else {
                            try {
                                DebugLog.i("Kotlin", "vpn.requestConsent: launching system consent activity")
                                @Suppress("DEPRECATION")
                                startActivityForResult(intent, CONSENT_REQUEST)
                                result.success(true)
                            } catch (e: Exception) {
                                DebugLog.e("Kotlin", "vpn.requestConsent FAILED err=${e.message}", e)
                                result.error("CONSENT", e.message, null)
                            }
                        }
                    }
                    "android.install" -> {
                        val info = packageManager.getPackageInfo(packageName, 0)
                        val hasData = listOf("settings", "servers", "subscriptions", "selection", "ui_state").any {
                            java.io.File(filesDir, "connective/$it.json").exists()
                        }
                        result.success(mapOf("fresh" to (info.firstInstallTime == info.lastUpdateTime && !hasData), "sdk" to Build.VERSION.SDK_INT))
                    }
                    "android.apps" -> {
                        // Icon rasterization for ~100 apps belongs off
                        // the platform (main) thread.
                        background.execute {
                            try {
                                val apps = installedLaunchableApps()
                                DebugLog.i("Kotlin", "android.apps: ${apps.size} launchable apps listed")
                                runOnUiThread { result.success(apps) }
                            } catch (e: Exception) {
                                DebugLog.e("Kotlin", "android.apps FAILED err=${e.message}", e)
                                runOnUiThread { result.error("APPS", e.message, null) }
                            }
                        }
                    }
                    "android.appinfo" -> {
                        val pkg = call.argument<String>("packageName")
                        background.execute {
                            try {
                                val info = if (pkg.isNullOrEmpty()) null else appInfoOrNull(pkg)
                                runOnUiThread { result.success(info) }
                            } catch (e: Exception) {
                                DebugLog.e("Kotlin", "android.appinfo FAILED err=${e.message}", e)
                                runOnUiThread { result.error("APPINFO", e.message, null) }
                            }
                        }
                    }
                    "system.vpnSettings" -> {
                        try {
                            DebugLog.i("Kotlin", "opening system VPN settings (Always-on lockdown is OS-controlled)")
                            startActivity(Intent(Settings.ACTION_VPN_SETTINGS))
                            result.success(true)
                        } catch (e: Exception) {
                            DebugLog.e("Kotlin", "system.vpnSettings FAILED err=${e.message}", e)
                            result.error("SETTINGS", e.message, null)
                        }
                    }
                    "app.close" -> {
                        DebugLog.i("Kotlin", "app.close requested (explicit full close)")
                        closeApp()
                        result.success(true)
                    }
                    "update.filesDir" -> {
                        result.success(filesDir.absolutePath)
                    }
                    "system.openUrl" -> {
                        val url = call.argument<String>("url")
                        try {
                            if (url == null || !url.startsWith("https://")) {
                                result.error("BAD_URL", "only https URLs are opened", null)
                            } else {
                                startActivity(
                                    Intent(Intent.ACTION_VIEW, Uri.parse(url))
                                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                                )
                                result.success(true)
                            }
                        } catch (e: Exception) {
                            DebugLog.e("Kotlin", "system.openUrl FAILED err=${e.message}", e)
                            result.error("OPEN_URL", e.message, null)
                        }
                    }
                    "update.installApk" -> {
                        val path = call.argument<String>("path")
                        val expectedVersion = call.argument<String>("expectedVersion")
                        // APK parse + signature check is real I/O/CPU:
                        // off the main thread (installer intent uses
                        // FLAG_ACTIVITY_NEW_TASK, safe from bg).
                        background.execute {
                            try {
                                val opened = installApk(path, expectedVersion)
                                runOnUiThread { result.success(opened) }
                            } catch (e: Exception) {
                                DebugLog.e("Kotlin", "update.installApk FAILED err=${e.message}", e)
                                runOnUiThread { result.error("INSTALL_APK", e.message, null) }
                            }
                        }
                    }
                    "debug.info" -> {
                        background.execute {
                            try {
                                val info = debugInfo()
                                runOnUiThread { result.success(info) }
                            } catch (e: Exception) {
                                DebugLog.e("Kotlin", "debug.info FAILED err=${e.message}", e)
                                runOnUiThread { result.error("DEBUG_INFO", e.message, null) }
                            }
                        }
                    }
                    "debug.logpath" -> {
                        DebugLog.flush()
                        result.success(
                            mapOf(
                                "session" to DebugLog.sessionPath(),
                                "rolling" to DebugLog.rollingPath(),
                            ),
                        )
                    }
                    "debug.recent" -> {
                        val n = (call.argument<Int>("n") ?: 300).coerceIn(1, 2000)
                        background.execute {
                            val entries = DebugLog.recent(n).map { DebugLog.entryToMap(it) }
                            runOnUiThread { result.success(entries) }
                        }
                    }
                    "debug.export" -> {
                        background.execute {
                            try {
                                val dest = exportDebugLog()
                                runOnUiThread { result.success(mapOf("path" to dest)) }
                            } catch (e: Exception) {
                                DebugLog.e("Kotlin", "debug.export FAILED err=${e.message}", e)
                                runOnUiThread { result.error("EXPORT", e.message, null) }
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onResume() {
        super.onResume()
        DebugLog.i("Flutter-Activity", "onResume (app foregrounded)")
    }

    override fun onPause() {
        DebugLog.i("Flutter-Activity", "onPause (app backgrounded; VPN keeps running)")
        DebugLog.flush()
        super.onPause()
    }

    override fun onDestroy() {
        wifiPermissionResult?.success(false)
        wifiPermissionResult = null
        DebugLog.i("Flutter-Activity", "onDestroy (activity destroyed; VPN session owned by service, unaffected)")
        DebugLog.flush()
        super.onDestroy()
    }

    @Deprecated("Activity result for VPN consent")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == CONSENT_REQUEST) {
            // RESULT_OK alone is not proof: another VPN may have
            // taken over between dialog and result. Recheck prepare.
            val granted = resultCode == RESULT_OK && VpnService.prepare(this) == null
            DebugLog.i("Kotlin", "vpn consent result granted=$granted resultCode=$resultCode")
            if (granted) ConnectiveVpnService.ensureRunning(this)
            EngineHolder.emit("event.vpnConsent", mapOf("granted" to granted))
        }
    }

    /** Channel chatter excluded from per-call DEBUG lines. */
    private val noisyMethods = setOf("stats.get", "state.get", "ping", "logs.get")

    /** Build/runtime identification for `debug.info`. Engine fields
     * come from Go (debug.info); the rest is runtime truth. */
    private fun debugInfo(): Map<String, Any?> {
        val engineInfo: Map<String, Any?> = try {
            val raw = EngineHolder.ensure(this).debugInfo()
            org.json.JSONObject(raw).toMapAny()
        } catch (e: Exception) {
            DebugLog.w("Kotlin", "debug.info: engine meta unavailable err=${e.message}")
            mapOf("engineError" to (e.message ?: e.toString()))
        }
        val pm = packageManager
        val pkg = try {
            if (android.os.Build.VERSION.SDK_INT >= 33) {
                pm.getPackageInfo(packageName, android.content.pm.PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(packageName, 0)
            }
        } catch (_: Exception) {
            null
        }
        val vpnPrepared = try {
            VpnService.prepare(this) == null
        } catch (_: Exception) {
            false
        }
        val (libboxVersion, libboxGo) = try {
            connective.libbox.Libbox.version() to connective.libbox.Libbox.goVersion()
        } catch (_: Exception) {
            "unknown" to "unknown"
        }
        // longVersionCode is API 28+; minSdk is 26.
        val versionCode: Long = if (pkg == null) {
            -1L
        } else if (android.os.Build.VERSION.SDK_INT >= 28) {
            pkg.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            pkg.versionCode.toLong()
        }
        return mapOf(
            "package" to packageName,
            "versionName" to (pkg?.versionName ?: "?"),
            "versionCode" to versionCode,
            "appVersion" to DebugMeta.APP_VERSION,
            "flavor" to DebugMeta.FLAVOR,
            "gitCommit" to DebugMeta.GIT_COMMIT,
            "buildTime" to DebugMeta.BUILD_TIME,
            "flutter" to DebugMeta.FLUTTER,
            "agp" to DebugMeta.AGP,
            "singBoxPinned" to DebugMeta.SINGBOX,
            "libboxVersion" to libboxVersion,
            "libboxGo" to libboxGo,
            "engine" to engineInfo,
            "androidApi" to android.os.Build.VERSION.SDK_INT,
            "androidRelease" to android.os.Build.VERSION.RELEASE,
            "device" to "${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL}",
            "abi" to (android.os.Build.SUPPORTED_ABIS.firstOrNull() ?: "?"),
            "abis" to android.os.Build.SUPPORTED_ABIS.toList(),
            "vpnPrepared" to vpnPrepared,
            "serviceAlive" to (ConnectiveVpnService.instance != null),
        )
    }

    /** Copies the session log to shared storage so it survives
     * uninstall-adjacent flows and plain `adb pull /sdcard/...`.
     * Returns the destination display path. */
    private fun exportDebugLog(): String {
        DebugLog.flush()
        val src = DebugLog.sessionPath() ?: error("no session log yet")
        val name = java.io.File(src).name
        return if (android.os.Build.VERSION.SDK_INT >= 29) {
            val values = android.content.ContentValues().apply {
                put(android.provider.MediaStore.Downloads.DISPLAY_NAME, name)
                put(android.provider.MediaStore.Downloads.MIME_TYPE, "text/plain")
                put(android.provider.MediaStore.Downloads.RELATIVE_PATH, "Download/Connective")
            }
            val uri = contentResolver.insert(
                android.provider.MediaStore.Downloads.EXTERNAL_CONTENT_URI, values,
            ) ?: error("MediaStore insert failed")
            contentResolver.openOutputStream(uri)?.use { out ->
                java.io.File(src).inputStream().use { it.copyTo(out) }
            } ?: error("MediaStore write failed")
            DebugLog.i("Kotlin", "debug.export ok -> Download/Connective/$name")
            "Download/Connective/$name"
        } else {
            // API 26-28: public Downloads needs WRITE_EXTERNAL_STORAGE,
            // which this app does not hold (and should not request just
            // to export a log). The app-specific external files dir is
            // writable without any permission; the returned path is
            // surfaced to the user verbatim.
            @Suppress("DEPRECATION")
            val dl = getExternalFilesDir(android.os.Environment.DIRECTORY_DOWNLOADS)
                ?: java.io.File(filesDir, "debug-export")
            val dir = java.io.File(dl, "Connective").apply { mkdirs() }
            val dest = java.io.File(dir, name)
            java.io.File(src).copyTo(dest, overwrite = true)
            DebugLog.i("Kotlin", "debug.export ok -> ${dest.absolutePath}")
            dest.absolutePath
        }
    }

    /** Launchable apps only: no QUERY_ALL_PACKAGES, no broad
     * visibility. Manual package entry covers the rest. */
    private fun installedLaunchableApps(): List<Map<String, String?>> {
        val pm = packageManager
        val intent = Intent(Intent.ACTION_MAIN, null).addCategory(Intent.CATEGORY_LAUNCHER)
        val resolve = if (Build.VERSION.SDK_INT >= 33) {
            pm.queryIntentActivities(intent, PackageManager.ResolveInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            pm.queryIntentActivities(intent, 0)
        }
        return resolve
            .mapNotNull {
                val pkg = it.activityInfo?.packageName ?: return@mapNotNull null
                val label = it.loadLabel(pm).toString()
                mapOf(
                    "packageName" to pkg,
                    "label" to label,
                    "icon" to iconPngBase64(it.loadIcon(pm)),
                )
            }
            .distinctBy { it["packageName"] }
            .sortedBy { (it["label"] ?: "").lowercase() }
    }

    /** Label + icon for one package (split-picker rows for manually
     * added packages that the launchable query did not return).
     * Null when the package is not installed/visible. */
    private fun appInfoOrNull(pkg: String): Map<String, String?>? {
        val pm = packageManager
        val info = try {
            pm.getApplicationInfo(pkg, 0)
        } catch (_: PackageManager.NameNotFoundException) {
            return null
        }
        return mapOf(
            "packageName" to pkg,
            "label" to pm.getApplicationLabel(info).toString(),
            "icon" to iconPngBase64(info.loadIcon(pm)),
        )
    }

    /** Downscaled PNG (96px) of an app icon, base64 for the picker.
     * Null on any failure (row falls back to a generic glyph). */
    private fun iconPngBase64(drawable: Drawable?): String? {
        if (drawable == null) return null
        return try {
            val size = 96
            val bmp = if (drawable is BitmapDrawable && drawable.bitmap != null) {
                Bitmap.createScaledBitmap(drawable.bitmap, size, size, true)
            } else {
                val b = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
                val canvas = Canvas(b)
                drawable.setBounds(0, 0, size, size)
                drawable.draw(canvas)
                b
            }
            val out = java.io.ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.PNG, 100, out)
            Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
        } catch (e: Exception) {
            DebugLog.w("Kotlin", "icon encode FAILED err=${e.message}")
            null
        }
    }

    /** Hand a downloaded APK (staged under filesDir/updates/) to the
     * system installer. Without the "install unknown apps" grant
     * (API 26+) the settings screen is opened instead and false is
     * returned so the UI can tell the user to allow it and retry. */
    private fun installApk(path: String?, expectedVersion: String? = null): Boolean {
        if (path.isNullOrEmpty()) return false
        val file = java.io.File(path)
        if (!file.exists()) return false
        // Only install APKs we staged ourselves under filesDir/updates
        // (the Dart updater writes there and nowhere else), and only
        // when the APK is signed with this app's own key — Android
        // requires the same signature for an update anyway, so a
        // mismatch can only mean a foreign/tampered package.
        val updatesDir = java.io.File(filesDir, "updates").canonicalFile
        val canonical = file.canonicalFile
        if (canonical.parentFile != updatesDir ||
            !canonical.name.lowercase().endsWith(".apk")
        ) {
            DebugLog.w("Kotlin", "update.installApk refused: path outside updates staging: ${file.name}")
            return false
        }
        if (!apkSignedLikeUs(canonical)) {
            DebugLog.w("Kotlin", "update.installApk refused: signature mismatch for ${file.name}")
            return false
        }
        // Identity + version gates (signature alone is not intent: a
        // same-key APK for a DIFFERENT package, or a stale/same
        // version, must never reach the installer prompt).
        val archiveInfo = try {
            packageManager.getPackageArchiveInfo(canonical.absolutePath, 0)
        } catch (e: Exception) {
            DebugLog.w("Kotlin", "update.installApk refused: archive parse FAILED err=${e.message}")
            null
        }
        if (archiveInfo == null) {
            DebugLog.w("Kotlin", "update.installApk refused: unparseable archive ${file.name}")
            return false
        }
        if (archiveInfo.packageName != packageName) {
            DebugLog.w("Kotlin", "update.installApk refused: package ${archiveInfo.packageName} != $packageName")
            return false
        }
        val theirVc: Long = if (Build.VERSION.SDK_INT >= 28) {
            archiveInfo.longVersionCode
        } else {
            @Suppress("DEPRECATION") archiveInfo.versionCode.toLong()
        }
        val ourVc: Long = try {
            val ours = packageManager.getPackageInfo(packageName, 0)
            if (Build.VERSION.SDK_INT >= 28) ours.longVersionCode else {
                @Suppress("DEPRECATION") ours.versionCode.toLong()
            }
        } catch (_: Exception) {
            0L
        }
        if (theirVc <= ourVc) {
            DebugLog.w("Kotlin", "update.installApk refused: versionCode $theirVc not newer than installed $ourVc")
            return false
        }
        if (!expectedVersion.isNullOrEmpty()) {
            val theirVn = archiveInfo.versionName ?: ""
            // Android hotfix tags (6.0.4-android.1) ship a bare
            // versionName (6.0.4): accept the core-stripped form too.
            val expectedCore = expectedVersion.substringBefore("-android")
            if (theirVn != expectedVersion && theirVn != expectedCore) {
                DebugLog.w("Kotlin", "update.installApk refused: versionName $theirVn != expected $expectedVersion")
                return false
            }
        }
        if (Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) {
            DebugLog.w("Kotlin", "update.installApk: install permission missing, opening settings")
            startActivity(
                Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:$packageName"),
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            return false
        }
        val uri = androidx.core.content.FileProvider.getUriForFile(
            this,
            "$packageName.fileprovider",
            file,
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(intent)
        DebugLog.i("Kotlin", "update.installApk: installer launched for ${file.name}")
        return true
    }

    /** True when [apk] carries the same signing certificate(s) as the
     * running app. SHA-256 digests are compared, never raw bytes. */
    private fun apkSignedLikeUs(apk: java.io.File): Boolean {
        fun certDigests(info: android.content.pm.PackageInfo): Set<String> {
            val sigs: Array<android.content.pm.Signature>? = if (Build.VERSION.SDK_INT >= 28) {
                val si = info.signingInfo
                if (si == null) {
                    null
                } else if (si.hasMultipleSigners()) {
                    si.apkContentsSigners
                } else {
                    si.signingCertificateHistory
                }
            } else {
                @Suppress("DEPRECATION")
                info.signatures
            }
            if (sigs.isNullOrEmpty()) return emptySet()
            val md = java.security.MessageDigest.getInstance("SHA-256")
            return sigs.map { s -> md.digest(s.toByteArray()).joinToString("") { "%02x".format(it) } }.toSet()
        }
        return try {
            val flags = if (Build.VERSION.SDK_INT >= 28) {
                PackageManager.GET_SIGNING_CERTIFICATES
            } else {
                @Suppress("DEPRECATION") PackageManager.GET_SIGNATURES or PackageManager.GET_META_DATA
            }
            val theirs = packageManager.getPackageArchiveInfo(apk.absolutePath, flags)
                ?: return false
            val ours = if (Build.VERSION.SDK_INT >= 33) {
                packageManager.getPackageInfo(
                    packageName,
                    PackageManager.PackageInfoFlags.of(flags.toLong()),
                )
            } else {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo(packageName, flags)
            }
            val theirsDigests = certDigests(theirs)
            theirsDigests.isNotEmpty() && theirsDigests == certDigests(ours)
        } catch (e: Exception) {
            DebugLog.w("Kotlin", "update.installApk signature check FAILED err=${e.message}")
            false
        }
    }

    // Only cancel the outstanding network I/O out of band. The actual
    // disconnect stays ordered with all other mutations on `backend`.
    private fun interruptConnect() = background.submit {
        try {
            EngineHolder.peek()?.handle("connection.cancelPending", "{}")
        } catch (e: Exception) {
            DebugLog.w("Kotlin", "cancel pending connect failed: ${e.message}")
        }
    }

    /** Explicit full-close path (the ONLY exit that tears down the
     * VPN): engine disconnect (backgrounded — core stop takes seconds),
     * then stop service and remove task on the UI thread. */
    private fun closeApp() {
        MobilePolicy.schedule(this, 0)
        val interrupt = interruptConnect()
        // Serialized with backend.call on purpose: a disconnect issued
        // here must not overtake (or be overtaken by) a queued connect.
        backend.execute {
            val t0 = System.currentTimeMillis()
            try {
                interrupt.get()
                val st = EngineHolder.ensure(this).handle("connection.disconnect", "{}")
                DebugLog.i("Kotlin", "app.close engine disconnect ok in ${System.currentTimeMillis() - t0}ms -> $st")
            } catch (e: Exception) {
                DebugLog.e("Kotlin", "app.close engine disconnect FAILED err=${e.message}", e)
                Log.w(TAG, "closeApp disconnect: ${e.message}")
            }
            DebugLog.flush()
            DebugLog.close()
            runOnUiThread {
                stopService(Intent(this, ConnectiveVpnService::class.java))
                if (Build.VERSION.SDK_INT >= 21) finishAndRemoveTask() else finish()
            }
        }
    }

    private fun toJson(payload: Map<String, Any?>?): String {
        if (payload == null) return "{}"
        return org.json.JSONObject(payload as Map<String, *>).toString()
    }

    private fun fromJson(raw: String): Any? {
        val t = raw.trim()
        if (t.isEmpty()) return null
        if (t == "true" || t == "false") return t.toBoolean()
        return try {
            if (t.startsWith("[")) org.json.JSONArray(t).toListAny()
            else org.json.JSONObject(t).toMapAny()
        } catch (e: Exception) {
            t
        }
    }

    // StandardMessageCodec accepts only Map/List/String/numbers —
    // org.json types must be converted DEEPLY (nested objects/arrays
    // too), or result.success() throws IllegalArgumentException.
    private fun jsonToAny(v: Any?): Any? = when (v) {
        is org.json.JSONObject -> v.toMapAny()
        is org.json.JSONArray -> v.toListAny()
        org.json.JSONObject.NULL -> null
        else -> v
    }

    private fun org.json.JSONArray.toListAny(): List<Any?> =
        (0 until length()).map { jsonToAny(get(it)) }

    private fun org.json.JSONObject.toMapAny(): Map<String, Any?> {
        val out = mutableMapOf<String, Any?>()
        val it = keys()
        while (it.hasNext()) {
            val k = it.next()
            out[k] = jsonToAny(get(k))
        }
        return out
    }
}
