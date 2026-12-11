package com.appshub.bettbox.plugins

import android.os.Handler
import android.os.Looper
import android.util.Log
import com.appshub.bettbox.ColdStart
import com.appshub.bettbox.GlobalState
import com.appshub.bettbox.RunState
import com.appshub.bettbox.models.VpnOptions
import com.appshub.bettbox.rootproxy.RootProxyManager
import com.google.gson.Gson
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.CopyOnWriteArrayList

class ServicePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {

    private lateinit var channel: MethodChannel

    companion object {
        private val activeChannels = CopyOnWriteArrayList<MethodChannel>()
        private val mainHandler = Handler(Looper.getMainLooper())
        private val gson = Gson()
        private const val TAG = "ServicePlugin"

        private fun notify(method: String, arguments: Any? = null) {
            mainHandler.post {
                activeChannels.forEach { ch ->
                    runCatching { ch.invokeMethod(method, arguments) }
                        .onFailure { Log.e(TAG, "$method notify error: ${it.message}") }
                }
            }
        }

        fun appWarn(tag: String, message: String) {
            Log.w(tag, message)
            notify("log", mapOf("level" to "warn", "message" to message))
        }

        fun appError(tag: String, message: String) {
            Log.e(tag, message)
            notify("log", mapOf("level" to "error", "message" to message))
        }

        fun notifyNetworkChanged() = notify("networkChanged")

        /** Forward root-proxy start/download stage events to Dart. */
        fun notifyRootProxyProgress(progress: RootProxyManager.Progress) {
            notify(
                "rootProxyProgress",
                mapOf(
                    "stage" to progress.stage,
                    "percent" to progress.percent,
                    "downloaded" to progress.downloaded,
                    "total" to progress.total,
                    "message" to progress.message,
                ),
            )
        }
        fun notifyVpnStartFailed() = notify("vpnStartFailed")
        fun notifyScreenStateChanged(isOn: Boolean) = notify("screenStateChanged", isOn)
        fun notifyRunStateChanged(state: RunState) {
            mainHandler.post {
                activeChannels.forEach { ch ->
                    runCatching { ch.invokeMethod("runStateChanged", state.name) }
                        .onFailure { Log.e(TAG, "runStateChanged notify error: ${it.message}") }
                }
            }
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "service").apply {
            setMethodCallHandler(this@ServicePlugin)
        }
        activeChannels.add(channel)
        RootProxyManager.progressListener = { notifyRootProxyProgress(it) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        activeChannels.remove(channel)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "startVpn" -> handleStartVpn(call, result)
            "stopVpn" -> {
                VpnPlugin.handleStop(force = true)
                result.success(true)
            }
            "resumeCore" -> {
                Thread {
                    VpnPlugin.resumeCore()
                    mainHandler.post { result.success(true) }
                }.start()
            }
            "isSmartStopped" -> result.success(GlobalState.isSmartStopped)
            "requestSmartAutoStopCheck" -> {
                VpnPlugin.requestSmartAutoStopCheck()
                result.success(true)
            }
            "getLocalIpAddresses" -> result.success(VpnPlugin.getLocalIpAddresses())
            "getLocalGateways" -> result.success(VpnPlugin.getLocalGateways())
            "getNetworkInfo" -> result.success(VpnPlugin.getNetworkInfo())
            "getCurrentDns" -> result.success(VpnPlugin.getCurrentDns())
            "requestNotificationsPermission" -> {
                GlobalState.getCurrentAppPlugin()?.requestNotificationsPermission()
                result.success(true)
            }
            "syncColdStart" -> {
                ColdStart.save(
                    call.argument<String>("data") ?: "",
                    call.argument<String>("scriptProfile"),
                    call.argument<String>("scriptPath"),
                )
                result.success(true)
            }
            "coldStartReady" -> {
                ColdStart.onBuilt()
                result.success(true)
            }
            "status" -> result.success(GlobalState.currentRunState == RunState.START)
            "updateNotificationSpeed" -> {
                VpnPlugin.handleUpdateNotificationSpeed(
                    call.argument<String>("profileName") ?: "",
                    call.argument<String>("speedInfo") ?: ""
                )
                result.success(true)
            }
            "restoreNotification" -> {
                GlobalState.isSpeedNotificationEnabled = false
                VpnPlugin.restoreNotification()
                result.success(true)
            }
            "setHighPriorityNotification" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                VpnPlugin.setHighPriorityNotification(enabled)
                result.success(true)
            }
            "rootProxyStart" -> rootProxyAsync(result) {
                val bypass = RootProxyManager.uidsForPackages(
                    call.argument<List<String>>("bypassPackages") ?: emptyList(),
                )
                val only = RootProxyManager.uidsForPackages(
                    call.argument<List<String>>("onlyPackages") ?: emptyList(),
                )
                val conf = buildProxyConf(
                    redirPort = call.argument<Int>("redirPort") ?: 0,
                    tproxyPort = call.argument<Int>("tproxyPort") ?: 0,
                    mixedPort = call.argument<Int>("mixedPort") ?: 7890,
                    controllerPort = call.argument<Int>("controllerPort") ?: 9090,
                    bypassUids = bypass,
                    onlyUids = only,
                    onlyMode = call.argument<Boolean>("onlyMode") ?: false,
                    enableIpv6 = call.argument<Boolean>("enableIpv6") ?: true,
                )
                val r = RootProxyManager.start(
                    call.argument<String>("config") ?: "",
                    conf,
                    call.argument<String>("homeDir"),
                    call.argument<Int>("mixedPort") ?: 7890,
                )
                mapOf(
                    "ok" to r.ok, "message" to r.message, "code" to r.code,
                    "controllerPort" to r.controllerPort, "mixedPort" to r.mixedPort,
                )
            }
            "rootProxyStop" -> rootProxyAsync(result) {
                val r = RootProxyManager.stop()
                mapOf("ok" to r.ok, "message" to r.message, "code" to r.code)
            }
            "rootProxyStatus" -> rootProxyAsync(result) {
                val status = RootProxyManager.status()
                val (controller, mixed) = RootProxyManager.actualPorts()
                mapOf(
                    "status" to status,
                    "controllerPort" to controller,
                    "mixedPort" to mixed,
                )
            }
            "rootProxyCheck" -> rootProxyAsync(result) {
                mapOf("report" to RootProxyManager.checkKernelSupport())
            }
            "rootProxySetAutostart" -> rootProxyAsync(result) {
                val enabled = call.argument<Boolean>("enabled") ?: false
                val bypass = RootProxyManager.uidsForPackages(
                    call.argument<List<String>>("bypassPackages") ?: emptyList(),
                )
                val only = RootProxyManager.uidsForPackages(
                    call.argument<List<String>>("onlyPackages") ?: emptyList(),
                )
                val conf = buildProxyConf(
                    redirPort = call.argument<Int>("redirPort") ?: 0,
                    tproxyPort = call.argument<Int>("tproxyPort") ?: 0,
                    mixedPort = call.argument<Int>("mixedPort") ?: 7890,
                    controllerPort = call.argument<Int>("controllerPort") ?: 9090,
                    bypassUids = bypass,
                    onlyUids = only,
                    onlyMode = call.argument<Boolean>("onlyMode") ?: false,
                    enableIpv6 = call.argument<Boolean>("enableIpv6") ?: true,
                )
                val r = RootProxyManager.setAutostart(
                    enabled,
                    call.argument<String>("config"),
                    conf,
                    call.argument<String>("homeDir"),
                )
                mapOf("ok" to r.ok, "message" to r.message, "code" to r.code)
            }
            "rootProxyReload" -> rootProxyAsync(result) {
                val bypass = RootProxyManager.uidsForPackages(
                    call.argument<List<String>>("bypassPackages") ?: emptyList(),
                )
                val only = RootProxyManager.uidsForPackages(
                    call.argument<List<String>>("onlyPackages") ?: emptyList(),
                )
                val conf = buildProxyConf(
                    redirPort = call.argument<Int>("redirPort") ?: 0,
                    tproxyPort = call.argument<Int>("tproxyPort") ?: 0,
                    mixedPort = call.argument<Int>("mixedPort") ?: 7890,
                    controllerPort = call.argument<Int>("controllerPort") ?: 9090,
                    bypassUids = bypass,
                    onlyUids = only,
                    onlyMode = call.argument<Boolean>("onlyMode") ?: false,
                    enableIpv6 = call.argument<Boolean>("enableIpv6") ?: true,
                )
                val r = RootProxyManager.reload(
                    call.argument<String>("config") ?: "",
                    conf,
                    call.argument<String>("homeDir"),
                    call.argument<String>("secret") ?: "",
                )
                mapOf(
                    "ok" to r.ok, "message" to r.message, "code" to r.code,
                    "controllerPort" to r.controllerPort, "mixedPort" to r.mixedPort,
                )
            }
            "rootProxyStartupLog" -> rootProxyAsync(result) {
                mapOf("log" to RootProxyManager.readStartupLog(call.argument<Int>("lines") ?: 200))
            }
            "rootProxyClearStartupLog" -> rootProxyAsync(result) {
                val r = RootProxyManager.clearStartupLog()
                mapOf("ok" to r.ok, "message" to r.message, "code" to r.code)
            }
            "rootProxyReadLog" -> rootProxyAsync(result) {
                mapOf(
                    "log" to RootProxyManager.readLog(
                        call.argument<String>("source") ?: "mihomo",
                        call.argument<Int>("lines") ?: 500,
                    ),
                )
            }
            "rootProxyClearLog" -> rootProxyAsync(result) {
                val r = RootProxyManager.clearLog(call.argument<String>("source") ?: "mihomo")
                mapOf("ok" to r.ok, "message" to r.message, "code" to r.code)
            }
            "rootProxyCleanup" -> rootProxyAsync(result) {
                val r = RootProxyManager.cleanupAll()
                mapOf("ok" to r.ok, "message" to r.message, "code" to r.code)
            }
            "rootProxyGetAutostart" -> rootProxyAsync(result) {
                mapOf("enabled" to RootProxyManager.getAutostart())
            }
            "kernelCurrentVersion" -> rootProxyAsync(result) {
                mapOf("version" to RootProxyManager.currentKernelVersion())
            }
            "kernelCheckUpdate" -> rootProxyAsync(result) {
                val mixedPort = call.argument<Int>("mixedPort") ?: 7890
                val current = RootProxyManager.currentKernelVersion()
                val latest = RootProxyManager.latestKernelVersion(mixedPort)
                mapOf(
                    "ok" to latest.ok,
                    "current" to current,
                    "latest" to if (latest.ok) latest.message else "",
                    "hasUpdate" to (latest.ok &&
                        RootProxyManager.compareVersions(latest.message, current) > 0),
                    "message" to if (latest.ok) "" else latest.message,
                )
            }
            "kernelStatus" -> rootProxyAsync(result) {
                val (installed, version, source) = RootProxyManager.kernelStatus()
                mapOf("installed" to installed, "version" to version, "source" to source)
            }
            "kernelImport" -> rootProxyAsync(result) {
                val r = RootProxyManager.importKernel(call.argument<String>("path") ?: "")
                mapOf(
                    "ok" to r.ok,
                    "message" to r.message,
                    "code" to r.code,
                    "version" to RootProxyManager.currentKernelVersion(),
                )
            }
            "kernelDelete" -> rootProxyAsync(result) {
                val r = RootProxyManager.deleteKernel()
                mapOf("ok" to r.ok, "message" to r.message, "code" to r.code)
            }
            "kernelUpdate" -> rootProxyAsync(result) {
                val mixedPort = call.argument<Int>("mixedPort") ?: 7890
                val r = RootProxyManager.updateKernel(mixedPort)
                mapOf(
                    "ok" to r.ok,
                    "message" to r.message,
                    "code" to r.code,
                    "version" to RootProxyManager.currentKernelVersion(),
                )
            }
            else -> result.notImplemented()
        }
    }

    private fun buildProxyConf(
        redirPort: Int,
        tproxyPort: Int,
        mixedPort: Int,
        controllerPort: Int = 9090,
        bypassUids: List<Int>,
        onlyUids: List<Int>,
        onlyMode: Boolean = false,
        enableIpv6: Boolean,
    ): String = buildString {
        appendLine("REDIR_PORT=$redirPort")
        appendLine("TPROXY_PORT=$tproxyPort")
        appendLine("DNS_PORT=${RootProxyManager.DNS_PORT}")
        appendLine("MIXED_PORT=$mixedPort")
        appendLine("CONTROLLER_PORT=$controllerPort")
        appendLine("APP_UID=${RootProxyManager.appUid()}")
        appendLine("BYPASS_UIDS=\"${bypassUids.joinToString(" ")}\"")
        appendLine("ONLY_UIDS=\"${onlyUids.joinToString(" ")}\"")
        appendLine("ONLY_MODE=${if (onlyMode) 1 else 0}")
        appendLine("ENABLE_IPV6=${if (enableIpv6) 1 else 0}")
        appendLine("ROUTING_MARK=666")
    }

    private fun rootProxyAsync(
        result: MethodChannel.Result,
        block: () -> Map<String, Any?>,
    ) {
        Thread {
            val value = runCatching { block() }
            mainHandler.post {
                value.onSuccess { result.success(it) }
                    .onFailure { result.error("ROOT_PROXY_ERROR", it.message, null) }
            }
        }.start()
    }

    private fun handleStartVpn(call: MethodCall, result: MethodChannel.Result) {
        val data = call.argument<String>("data")
        if (data.isNullOrBlank() || data == "null") {
            result.error("INVALID_ARGUMENT", "options data is null", null)
            return
        }
        runCatching { gson.fromJson(data, VpnOptions::class.java) }
            .onSuccess { options ->
                VpnPlugin.handleStart(options)
                result.success(true)
            }
            .onFailure { result.error("PARSE_ERROR", it.message, null) }
    }
}
