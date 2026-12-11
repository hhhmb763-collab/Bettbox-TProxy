package com.appshub.bettbox.rootproxy

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import com.appshub.bettbox.BettboxApplication
import com.appshub.bettbox.R
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.URL
import java.util.zip.GZIPInputStream

/**
 * Root transparent-proxy daemon manager (Bettbox-TProxy).
 *
 * The mihomo daemon runs as root from /data/adb/bettbox, detached from the
 * app process (see assets/rootproxy/bettbox-proxy.sh), so it survives the
 * app being swiped away from recents. The app only installs files, writes
 * the generated config and drives start/stop/autostart/kernel updates.
 *
 * All functions are blocking and must be called off the main thread.
 */
object RootProxyManager {
    private const val TAG = "RootProxy"
    const val BASE = "/data/adb/bettbox"
    const val SERVICE_D_SCRIPT = "/data/adb/service.d/bettbox.sh"
    // REDIR/TPROXY ports are recognized from the user's config
    // (redir-port/tproxy-port) and passed in via proxy.conf; never
    // hardcoded here. 0 means that takeover mode is not configured.
    const val DNS_PORT = 1053

    /**
     * [code] classifies failures for user-facing alerts:
     * rootDenied | rootTimeout | noSu | downloadFailed | rulesFailed |
     * portInUse | configError | daemonExited | kernelMissing | generic.
     */
    data class Result(
        val ok: Boolean,
        val message: String,
        val code: String = "",
        // Actual daemon listener ports after occupancy fallback in the
        // script (0 = unknown); the app persists these so its
        // controller calls target the port the daemon really uses.
        val controllerPort: Int = 0,
        val mixedPort: Int = 0,
    )

    /** Start/update stage event pushed to the UI (never silent waits). */
    data class Progress(
        val stage: String,
        val percent: Int = -1,
        val downloaded: Long = -1,
        val total: Long = -1,
        val message: String = "",
    )

    @Volatile
    var progressListener: ((Progress) -> Unit)? = null

    fun emitProgress(
        stage: String,
        percent: Int = -1,
        downloaded: Long = -1,
        total: Long = -1,
        message: String = "",
    ) {
        runCatching {
            progressListener?.invoke(Progress(stage, percent, downloaded, total, message))
        }
    }

    private val context: Context get() = BettboxApplication.getAppContext()

    // ------------------------------------------------------------ su ----
    data class SuResult(val code: Int, val output: String, val failure: String = "")

    /**
     * Run a shell script as root. [failure] distinguishes a missing su
     * binary (noSu) and a grant-dialog timeout (rootTimeout) from a plain
     * non-zero exit; [onLine] receives output lines in real time.
     */
    fun suExecRaw(
        script: String,
        timeoutSec: Long = 60,
        onLine: ((String) -> Unit)? = null,
    ): SuResult {
        val process = try {
            ProcessBuilder("su", "-c", script).redirectErrorStream(true).start()
        } catch (e: Exception) {
            Log.e(TAG, "suExec failed to spawn su", e)
            return SuResult(-1, "su failed: ${e.message}", "noSu")
        }
        val output = StringBuilder()
        val reader = Thread {
            runCatching {
                process.inputStream.bufferedReader().forEachLine { line ->
                    synchronized(output) { output.appendLine(line) }
                    onLine?.invoke(line)
                }
            }
        }
        reader.start()
        val finished = process.waitFor(timeoutSec, java.util.concurrent.TimeUnit.SECONDS)
        if (!finished) {
            process.destroyForcibly()
            reader.join(1000)
            return SuResult(
                -1,
                "su command timed out after ${timeoutSec}s\n$output",
                "rootTimeout",
            )
        }
        reader.join(2000)
        return SuResult(process.exitValue(), output.toString().trim())
    }

    /** Run a shell script as root; returns exit code to combined output. */
    fun suExec(script: String, timeoutSec: Long = 60): Pair<Int, String> {
        val r = suExecRaw(script, timeoutSec)
        return r.code to r.output
    }

    /**
     * Explicit root-grant step so a denied/timed-out grant is reported as
     * such instead of surfacing as a generic start failure. Emits the
     * requestingRoot stage and logs the outcome to startup.log.
     */
    fun requestRoot(timeoutSec: Long = 60): Result {
        emitProgress("requestingRoot")
        val r = suExecRaw("id -u", timeoutSec)
        val uid = r.output.lineSequence().lastOrNull { it.trim().all { c -> c.isDigit() } }
            ?.trim()?.toIntOrNull()
        return when {
            r.failure == "noSu" -> {
                appendEventBestEffort("FAILED: no su binary (device not rooted?)")
                Result(false, "No su binary found. This device may not be rooted.", "noSu")
            }
            r.failure == "rootTimeout" -> {
                Result(
                    false,
                    "Root authorization timed out after ${timeoutSec}s. " +
                        "The KernelSU/Magisk grant dialog may not have been answered.",
                    "rootTimeout",
                )
            }
            r.code == 0 && uid == 0 -> Result(true, "root granted")
            else -> Result(
                false,
                "Root authorization was denied (su exit=${r.code}: ${r.output}).",
                "rootDenied",
            )
        }
    }

    /** Log without assuming root (used before grant succeeds). */
    private fun appendEventBestEffort(message: String) {
        // Writing under /data/adb needs root, and retrying su here would
        // pop a second grant dialog; the UI alert is the primary signal.
        Log.w(TAG, message)
    }

    private fun stageDir(): File =
        File(context.cacheDir, "rootproxy-stage").apply { mkdirs() }

    private fun stageAsset(name: String): File {
        val out = File(stageDir(), name)
        context.assets.open("rootproxy/$name").use { input ->
            FileOutputStream(out).use { input.copyTo(it) }
        }
        return out
    }

    /**
     * Install scripts (+ config/proxy.conf when given) into /data/adb/bettbox.
     * The APK does NOT bundle a mihomo core: the binary at $BASE/mihomo is
     * installed only by an explicit user action (in-app download or local
     * import, see [updateKernel]/[importKernel]) and is never touched here.
     * Callers that pass a config (start/autostart/reload) get a
     * kernelMissing result when no core is installed yet, after the
     * scripts/config have been synced so an import can validate against
     * the current config. Probe-only callers (config == null) just sync
     * the scripts.
     */
    fun installFiles(
        configYaml: String?,
        proxyConf: String?,
        homeDir: String? = null,
        mixedPort: Int = 7890,
    ): Result {
        emitProgress("preparingCore")
        val proxyScript = stageAsset("bettbox-proxy.sh")
        val serviceScript = stageAsset("bettbox-service.sh")

        var configFile: File? = null
        if (configYaml != null) {
            configFile = File(stageDir(), "config.yaml").apply { writeText(configYaml) }
        }
        var confFile: File? = null
        if (proxyConf != null) {
            confFile = File(stageDir(), "proxy.conf").apply { writeText(proxyConf) }
        }

        val sb = StringBuilder()
        sb.appendLine("set -e")
        sb.appendLine("mkdir -p $BASE/run /data/adb/service.d")
        sb.appendLine("cp ${proxyScript.absolutePath} $BASE/bettbox-proxy.sh")
        sb.appendLine("cp ${serviceScript.absolutePath} $BASE/bettbox-service.sh")
        sb.appendLine("chmod 755 $BASE/bettbox-proxy.sh $BASE/bettbox-service.sh")
        if (configFile != null) sb.appendLine("cp ${configFile.absolutePath} $BASE/config.yaml && chmod 600 $BASE/config.yaml")
        if (confFile != null) sb.appendLine("cp ${confFile.absolutePath} $BASE/proxy.conf && chmod 644 $BASE/proxy.conf")
        if (homeDir != null) {
            // Sync data the daemon needs under /data/adb/bettbox so boot
            // autostart never depends on credential-encrypted app storage:
            // geodata in BASE, provider files under BASE/home (the exported
            // config paths are rewritten to match), node-selection cache.
            sb.appendLine("chmod 700 $BASE")
            sb.appendLine("mkdir -p $BASE/home")
            sb.appendLine("cp $homeDir/*.dat $homeDir/*.mmdb $homeDir/*.metadb $homeDir/*.7z $BASE/ 2>/dev/null || true")
            sb.appendLine("rm -rf $BASE/home/profiles")
            sb.appendLine("cp -a $homeDir/profiles $BASE/home/ 2>/dev/null || true")
            sb.appendLine("cp $homeDir/cache.db $BASE/cache.db 2>/dev/null || true")
        }
        sb.appendLine("if [ -x $BASE/mihomo ]; then echo BIN_OK; else echo BIN_MISSING; fi")
        sb.appendLine("echo INSTALL_OK")
        val (code, out) = suExec(sb.toString(), 120)
        return when {
            code != 0 || !out.contains("INSTALL_OK") ->
                Result(false, "install failed (code=$code): $out")
            configYaml != null && out.contains("BIN_MISSING") -> Result(
                false,
                "Mihomo core is not installed. Download it in the app or " +
                    "import a local arm64 binary first (the APK does not bundle a core).",
                "kernelMissing",
            )
            else -> Result(true, "installed")
        }
    }

    // --------------------------------------------------------- control ----
    /** Classify a daemon-script failure for the alert dialog. */
    fun classifyStartFailure(out: String): String = when {
        out.contains("no redir-port/tproxy-port") -> "portsMissing"
        out.contains("already in use by another process") -> "portInUse"
        out.contains("config test failed") -> "configError"
        out.contains("missing or not executable") -> "kernelMissing"
        out.contains("applying IPv4 rules failed") -> "rulesFailed"
        out.contains("daemon exited early") ||
            out.contains("did not open redir port") -> "daemonExited"
        else -> "generic"
    }

    /** Parse CONTROLLER_PORT and ACTUAL_MIXED_PORT lines from script output. */
    fun parseActualPorts(out: String): Pair<Int, Int> {
        val controller = Regex("""CONTROLLER_PORT=(\d+)""").find(out)
            ?.groupValues?.get(1)?.toIntOrNull() ?: 0
        val mixed = Regex("""ACTUAL_MIXED_PORT=(\d+)""").find(out)
            ?.groupValues?.get(1)?.toIntOrNull() ?: 0
        return controller to mixed
    }

    /** Actual ports recorded by the script under run dir. */
    fun actualPorts(): Pair<Int, Int> {
        val (_, out) = suExec(
            "echo CONTROLLER_PORT=\$(cat $BASE/run/controller.port 2>/dev/null); " +
                "echo ACTUAL_MIXED_PORT=\$(cat $BASE/run/mixed.port 2>/dev/null)",
            15,
        )
        return parseActualPorts(out)
    }

    private fun withPorts(result: Result, out: String): Result {
        val (controller, mixed) = parseActualPorts(out)
        return result.copy(controllerPort = controller, mixedPort = mixed)
    }

    private fun runStartScript(): SuResult {
        emitProgress("startingDaemon")
        return suExecRaw("$BASE/bettbox-proxy.sh start", 90) { line ->
            when {
                line.contains("STAGE:applyingRules") -> emitProgress("applyingRules")
                line.contains("STAGE:startingDaemon") -> emitProgress("startingDaemon")
                line.contains("STAGE:selfCheck") -> emitProgress("selfCheck")
            }
        }
    }

    fun start(
        configYaml: String,
        proxyConf: String,
        homeDir: String? = null,
        mixedPort: Int = 7890,
    ): Result {
        val root = requestRoot()
        if (!root.ok) {
            emitProgress("failed", message = root.message)
            return root
        }
        appendEvent("app: manual start (root granted)")
        val install = installFiles(configYaml, proxyConf, homeDir, mixedPort)
        if (!install.ok) {
            appendEvent("FAILED: prepare core/install: ${install.message}")
            emitProgress("failed", message = install.message)
            return install
        }
        val (probe, warnings) = applyProbeDegrade(proxyConf)
        val r = runStartScript()
        val warnText = if (warnings.isEmpty()) "" else "\nWARN: " + warnings.joinToString("; ")
        return if (r.code == 0 && r.output.contains("RUNNING")) {
            emitProgress("done", percent = 100)
            withPorts(Result(true, r.output + warnText), r.output)
        } else {
            val code = if (r.failure.isNotEmpty()) r.failure
            else classifyStartFailure(r.output)
            val message = "start failed (code=${r.code}): ${r.output}$warnText\nprobe:\n$probe"
            appendEvent("FAILED: start ($code): ${r.output.lineSequence().lastOrNull { it.contains("ERROR") } ?: r.output.take(200)}")
            emitProgress("failed", message = message)
            Result(false, message, code)
        }
    }


    /**
     * Probe root/kernel support and append degrade flags to the installed
     * proxy.conf. Must run on every start/reload: installFiles overwrites
     * proxy.conf, dropping previously appended degrade lines.
     */
    private fun applyProbeDegrade(proxyConf: String): Pair<String, List<String>> {
        val (_, probe) = suExec("$BASE/bettbox-proxy.sh check", 30)
        val warnings = mutableListOf<String>()
        var conf = proxyConf
        if (!probe.contains("tproxy=ok")) {
            conf += "\nENABLE_UDP_TPROXY=0\n"
            warnings += "kernel TPROXY target unavailable: UDP (except DNS) will go direct; in tproxy-only mode (no redir-port) start will fail instead of writing partial rules"
        }
        if (!probe.contains("xt_owner=ok")) {
            conf += "\nHAS_OWNER=0\n"
            warnings += "xt_owner unavailable: per-app bypass/only lists ignored"
        }
        if (!probe.contains("ip6_nat=ok")) {
            warnings += "ip6tables nat unavailable: IPv6 may leak direct"
        }
        if (conf != proxyConf) {
            val confFile = File(stageDir(), "proxy.conf").apply { writeText(conf) }
            suExec("cp ${confFile.absolutePath} $BASE/proxy.conf && chmod 644 $BASE/proxy.conf", 30)
        }
        return probe to warnings
    }

    /** Sync a fresh config and hot-reload the daemon (API, else restart). */
    fun reload(configYaml: String, proxyConf: String, homeDir: String?, secret: String): Result {
        val running = isRunning()
        val (actualController, actualMixed) = if (running) actualPorts() else (0 to 0)
        // Pin the synced config to the port the running daemon really
        // listens on (it may have moved off the preferred port when
        // that was occupied); a stopped daemon re-resolves at start.
        val effectiveYaml = if (running && actualController > 0) {
            configYaml.replace(
                Regex("""(?m)^external-controller:.*$"""),
                "external-controller: 127.0.0.1:$actualController",
            )
        } else configYaml
        val install = installFiles(effectiveYaml, proxyConf, homeDir)
        if (!install.ok) return install
        applyProbeDegrade(proxyConf)
        if (!running) return Result(true, "config synced (daemon not running)")
        val controllerPort = if (actualController > 0) actualController else 9090
        return try {
            val conn = URL("http://127.0.0.1:$controllerPort/configs?force=true")
                .openConnection(Proxy.NO_PROXY) as HttpURLConnection
            conn.requestMethod = "PUT"
            conn.connectTimeout = 5_000
            conn.readTimeout = 15_000
            conn.doOutput = true
            if (secret.isNotEmpty()) conn.setRequestProperty("Authorization", "Bearer $secret")
            conn.setRequestProperty("Content-Type", "application/json")
            conn.outputStream.use { it.write("{\"path\":\"$BASE/config.yaml\"}".toByteArray()) }
            val code = conn.responseCode
            if (code in 200..299) {
                // proxy.conf may have changed (access lists, IPv6, mixed
                // port): reapply iptables so rules match the new conf.
                val (rc, rout) = suExec("$BASE/bettbox-proxy.sh rules", 60)
                if (rc == 0 && rout.contains("RULES_OK")) {
                    Result(
                        true, "daemon config hot-reloaded, rules reapplied",
                        controllerPort = controllerPort, mixedPort = actualMixed,
                    )
                } else {
                    throw Exception("rules reapply failed: $rout")
                }
            } else {
                val body = runCatching { conn.errorStream?.bufferedReader()?.readText() }.getOrNull()
                throw Exception("controller HTTP $code $body")
            }
        } catch (e: Exception) {
            val (code, out) = suExec("$BASE/bettbox-proxy.sh restart", 90)
            if (code == 0 && out.contains("RUNNING")) {
                withPorts(
                    Result(true, "daemon restarted with new config (hot reload failed: ${e.message})"),
                    out,
                )
            } else {
                Result(false, "reload failed: ${e.message}; restart: $out")
            }
        }
    }

    /** Remove service.d script, daemon, rules and all /data/adb/bettbox data. */
    fun cleanupAll(): Result {
        val (code, out) = suExec(
            """
            if [ -x $BASE/bettbox-proxy.sh ]; then $BASE/bettbox-proxy.sh stop || true; fi
            rm -f $SERVICE_D_SCRIPT
            rm -rf $BASE
            echo CLEANED
            """.trimIndent(),
            60,
        )
        return if (code == 0 && out.contains("CLEANED")) Result(true, out)
        else Result(false, "cleanup failed (code=$code): $out")
    }

    /**
     * Start from the already-installed config (QS tile cold path). The app
     * may not be in the foreground, so any failure also posts a system
     * notification with the reason instead of failing silently.
     */
    fun startInstalled(): Result {
        val root = requestRoot(30)
        if (!root.ok) {
            notifyStartFailure(root.message, root.code)
            return root
        }
        appendEvent("tile: cold start")
        if (!kernelStatus().first) {
            val message = "Mihomo core is not installed. Open Bettbox TProxy and " +
                "download the core or import a local arm64 binary first."
            appendEvent("FAILED: tile cold start (kernelMissing)")
            emitProgress("failed", message = message)
            notifyStartFailure(message, "kernelMissing")
            return Result(false, message, "kernelMissing")
        }
        val r = runStartScript()
        return if (r.code == 0 && r.output.contains("RUNNING")) {
            emitProgress("done", percent = 100)
            withPorts(Result(true, r.output), r.output)
        } else {
            val code = if (r.failure.isNotEmpty()) r.failure
            else classifyStartFailure(r.output)
            val message = "start failed (code=${r.code}): ${r.output}"
            appendEvent("FAILED: tile cold start ($code)")
            emitProgress("failed", message = message)
            notifyStartFailure(message, code)
            Result(false, message, code)
        }
    }

    /** High-priority notification for tile/background start failures. */
    fun notifyStartFailure(message: String, code: String = "") {
        runCatching {
            val ctx = context
            val manager = ctx.getSystemService(NotificationManager::class.java) ?: return
            val channelId = "Bettbox_Alerts"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                manager.getNotificationChannel(channelId) == null
            ) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        channelId,
                        "Bettbox Alerts",
                        NotificationManager.IMPORTANCE_HIGH,
                    ),
                )
            }
            val zh = java.util.Locale.getDefault().language == "zh"
            val title = when (code) {
                "rootDenied", "rootTimeout", "noSu" ->
                    if (zh) "透明代理启动失败：未获得 root 权限"
                    else "Transparent proxy failed: root not granted"
                "kernelMissing" ->
                    if (zh) "透明代理未启动：未安装 Mihomo 核心"
                    else "Transparent proxy not started: Mihomo core not installed"
                "portsMissing" ->
                    if (zh) "透明代理未启动：配置缺少 redir-port/tproxy-port"
                    else "Transparent proxy not started: config has no redir-port/tproxy-port"
                else ->
                    if (zh) "透明代理启动失败" else "Transparent proxy failed to start"
            }
            val hint = when (code) {
                "rootDenied" ->
                    if (zh) "请在 KernelSU/Magisk 中给 Bettbox TProxy 授权 root 后重试。"
                    else "Grant root to Bettbox TProxy in KernelSU/Magisk, then retry."
                "rootTimeout" ->
                    if (zh) "root 授权超时，请重新点击并及时确认授权弹窗。"
                    else "Root grant timed out; tap again and confirm the dialog promptly."
                "noSu" ->
                    if (zh) "未找到 su，设备可能未 root。"
                    else "No su binary found; the device may not be rooted."
                "kernelMissing" ->
                    if (zh) "APK 不含核心，请打开 App 在设置里下载核心或导入本地 arm64 二进制。"
                    else "The APK does not bundle a core; open the app to download it or import a local arm64 binary."
                "portsMissing" ->
                    if (zh) "请在配置顶层添加 redir-port / tproxy-port 后重试，未写任何规则。"
                    else "Add redir-port / tproxy-port to the config and retry; no rules were written."
                else -> message.lineSequence()
                    .lastOrNull { it.contains("ERROR") } ?: message.take(160)
            }
            val intent = Intent().apply {
                component = ComponentName(ctx.packageName, "com.appshub.bettbox.MainActivity")
                action = Intent.ACTION_MAIN
                addCategory(Intent.CATEGORY_LAUNCHER)
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val flags = if (Build.VERSION.SDK_INT >= 31) {
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }
            val notification = NotificationCompat.Builder(ctx, channelId)
                .setSmallIcon(R.drawable.ic)
                .setContentTitle(title)
                .setContentText(hint)
                .setStyle(NotificationCompat.BigTextStyle().bigText("$hint\n$message"))
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setAutoCancel(true)
                .setContentIntent(PendingIntent.getActivity(ctx, 2, intent, flags))
                .build()
            manager.notify(1001, notification)
        }.onFailure { Log.e(TAG, "notifyStartFailure failed", it) }
    }

    fun stop(): Result {
        appendEvent("app: manual stop")
        val (code, out) = suExec(
            "if [ -x $BASE/bettbox-proxy.sh ]; then $BASE/bettbox-proxy.sh stop; else echo STOPPED; fi",
            60,
        )
        return if (code == 0) Result(true, out) else Result(false, "stop failed (code=$code): $out")
    }

    /** "RUNNING <pid>" | "DAEMON_ONLY <pid>" | "STOPPED" */
    fun status(): String {
        val (code, out) = suExec(
            "if [ -x $BASE/bettbox-proxy.sh ]; then $BASE/bettbox-proxy.sh status; else echo STOPPED; fi",
            30,
        )
        if (code != 0) return "STOPPED"
        return out.lineSequence().lastOrNull { it.startsWith("RUNNING") || it.startsWith("DAEMON_ONLY") || it.startsWith("STOPPED") }
            ?: "STOPPED"
    }

    fun isRunning(): Boolean = status().startsWith("RUNNING")

    fun checkKernelSupport(): String {
        installFiles(null, null)
        val (_, out) = suExec("$BASE/bettbox-proxy.sh check", 30)
        return out
    }

    // ------------------------------------------------------- autostart ----
    fun setAutostart(enabled: Boolean, configYaml: String?, proxyConf: String?, homeDir: String? = null): Result {
        if (enabled) {
            val install = installFiles(configYaml, proxyConf, homeDir)
            if (!install.ok) return install
            val (code, out) = suExec(
                """
                set -e
                if [ ! -x $BASE/mihomo ]; then echo NO_KERNEL; exit 4; fi
                if ! grep -Eq '^(redir-port|tproxy-port):[[:space:]]*[1-9][0-9]*' $BASE/config.yaml 2>/dev/null; then echo NO_PORTS; exit 5; fi
                if [ ! -f $BASE/config.yaml ]; then echo NO_CONFIG; exit 3; fi
                mkdir -p /data/adb/service.d
                cp $BASE/bettbox-service.sh $SERVICE_D_SCRIPT
                chmod 755 $SERVICE_D_SCRIPT
                touch $BASE/autostart
                echo AUTOSTART_ON
                """.trimIndent(),
                60,
            )
            return when {
                code == 0 && out.contains("AUTOSTART_ON") -> Result(true, out)
                out.contains("NO_PORTS") -> Result(false, "Config has no redir-port/tproxy-port (or both are 0): add them to the config before enabling autostart. No rules were written.", "portsMissing")
                out.contains("NO_KERNEL") -> Result(false, "Mihomo core is not installed yet: download it in the app or import a local binary before enabling autostart.", "kernelMissing")
                out.contains("NO_CONFIG") -> Result(false, "No daemon config yet: start the transparent proxy once first, then enable autostart.")
                else -> Result(false, "enable autostart failed (code=$code): $out")
            }
        }
        val (code, out) = suExec("rm -f $SERVICE_D_SCRIPT $BASE/autostart; echo AUTOSTART_OFF", 30)
        return if (code == 0) Result(true, out) else Result(false, "disable autostart failed (code=$code): $out")
    }

    fun getAutostart(): Boolean {
        val (code, out) = suExec(
            "if [ -f $SERVICE_D_SCRIPT ] && [ -f $BASE/autostart ]; then echo ON; else echo OFF; fi",
            30,
        )
        return code == 0 && out.contains("ON")
    }

    // ---------------------------------------------------- kernel update ----
    /** Installed core version, "" when no core is installed. */
    fun currentKernelVersion(): String = kernelStatus().second

    /**
     * (installed, version, source) of $BASE/mihomo. Source is "download",
     * "import" or "" for cores installed before source tracking existed.
     */
    fun kernelStatus(): Triple<Boolean, String, String> {
        val (_, out) = suExec(
            "if [ -x $BASE/mihomo ]; then echo BIN_OK; else echo BIN_MISSING; fi; " +
                "echo VER=\$(cat $BASE/mihomo-version.txt 2>/dev/null); " +
                "echo SRC=\$(cat $BASE/mihomo-source.txt 2>/dev/null); " +
                "$BASE/mihomo -v 2>/dev/null | head -1",
            30,
        )
        val installed = out.contains("BIN_OK")
        if (!installed) return Triple(false, "", "")
        val fromFile = out.lineSequence()
            .firstOrNull { it.startsWith("VER=") }?.removePrefix("VER=")?.trim().orEmpty()
        val version = if (fromFile.startsWith("v")) fromFile
        else Regex("""v\d+\.\d+\.\d+""").find(out)?.value ?: ""
        val source = out.lineSequence()
            .firstOrNull { it.startsWith("SRC=") }?.removePrefix("SRC=")?.trim().orEmpty()
        return Triple(true, version, source)
    }

    /**
     * Import a user-picked local mihomo binary (raw ELF or .gz) as the
     * core. Validates ELF64 arm64 (e_machine=183), runs -v for the
     * version and, when a daemon config exists, -t against it. The old
     * core is backed up before replacement and restored if the daemon
     * fails to restart; any validation failure leaves it untouched.
     * A running daemon is restarted onto the new core.
     */
    fun importKernel(sourcePath: String): Result {
        val root = requestRoot()
        if (!root.ok) {
            emitProgress("failed", message = root.message)
            return root
        }
        emitProgress("preparingCore", message = "importing local core")
        val source = File(sourcePath)
        if (!source.isFile || source.length() < 1_000_000) {
            return Result(
                false,
                "Import failed: file missing or too small (${source.length()} bytes). " +
                    "Pick a Mihomo android-arm64 binary or its .gz.",
                "kernelImportFailed",
            )
        }
        val binFile = File(stageDir(), "mihomo.import")
        try {
            val magic = ByteArray(2)
            source.inputStream().use { it.read(magic) }
            val isGzip = magic[0] == 0x1f.toByte() && magic[1] == 0x8b.toByte()
            if (isGzip) {
                GZIPInputStream(source.inputStream()).use { input ->
                    FileOutputStream(binFile).use { input.copyTo(it) }
                }
            } else {
                source.inputStream().use { input ->
                    FileOutputStream(binFile).use { input.copyTo(it) }
                }
            }
        } catch (e: Exception) {
            return Result(false, "Import failed: cannot read/decompress file: ${e.message}", "kernelImportFailed")
        }
        // ELF header: magic, EI_CLASS=2 (64-bit), EI_DATA=1 (little-endian),
        // e_machine at offset 18 (LE u16) must be 183 (AArch64).
        val header = ByteArray(20)
        val headerRead = runCatching {
            binFile.inputStream().use { it.read(header) }
        }.getOrDefault(0)
        val machine = if (headerRead >= 20) {
            (header[18].toInt() and 0xff) or ((header[19].toInt() and 0xff) shl 8)
        } else -1
        val isElfArm64 = headerRead >= 20 &&
            header[0] == 0x7f.toByte() && header[1] == 'E'.code.toByte() &&
            header[2] == 'L'.code.toByte() && header[3] == 'F'.code.toByte() &&
            header[4] == 2.toByte() && header[5] == 1.toByte() && machine == 183
        if (!isElfArm64 || binFile.length() < 1_000_000) {
            appendEvent("FAILED: core import rejected (not ELF64 arm64, e_machine=$machine, ${binFile.length()} bytes)")
            emitProgress("failed", message = "not an arm64 ELF binary")
            return Result(
                false,
                "Import failed: not a 64-bit ARM (arm64) ELF binary " +
                    "(e_machine=$machine, expected 183). Existing core kept.",
                "kernelImportFailed",
            )
        }

        val wasRunning = isRunning()
        val (_, oldVersion, oldSource) = kernelStatus()
        // Verify with the new binary before touching the installed one.
        val verify = suExec(
            """
            set -e
            mkdir -p $BASE/run $BASE/logs
            cp '${binFile.absolutePath}' $BASE/mihomo.new
            chmod 755 $BASE/mihomo.new
            $BASE/mihomo.new -v
            if [ -f $BASE/config.yaml ]; then
                $BASE/mihomo.new -t -d $BASE -f $BASE/config.yaml
                echo CONFIG_TEST_OK
            else
                echo CONFIG_TEST_SKIPPED
            fi
            echo VERIFY_OK
            """.trimIndent(),
            60,
        )
        val version = Regex("""v\d+\.\d+\.\d+""").find(verify.second)?.value
        if (verify.first != 0 || !verify.second.contains("VERIFY_OK") || version == null) {
            suExec("rm -f $BASE/mihomo.new", 30)
            appendEvent("FAILED: core import verification failed, kept ${oldVersion.ifEmpty { "none" }}")
            emitProgress("failed", message = "imported core failed verification")
            return Result(
                false,
                "Import failed: the binary did not pass -v / config -t verification, " +
                    "existing core kept. Details: ${verify.second.take(400)}",
                "kernelImportFailed",
            )
        }
        val configNote = if (verify.second.contains("CONFIG_TEST_SKIPPED")) {
            " (no daemon config yet, config -t test skipped)"
        } else ""

        val swap = suExec(
            """
            set -e
            [ -f $BASE/mihomo ] && cp $BASE/mihomo $BASE/mihomo.bak || true
            mv $BASE/mihomo.new $BASE/mihomo
            chmod 755 $BASE/mihomo
            echo '$version' > $BASE/mihomo-version.txt
            echo 'import' > $BASE/mihomo-source.txt
            echo SWAP_OK
            """.trimIndent(),
            60,
        )
        if (swap.first != 0 || !swap.second.contains("SWAP_OK")) {
            suExec("rm -f $BASE/mihomo.new", 30)
            return Result(false, "Import failed while installing, existing core kept: ${swap.second}", "kernelImportFailed")
        }

        if (wasRunning) {
            val restart = suExec("$BASE/bettbox-proxy.sh restart", 90)
            if (restart.first != 0 || !restart.second.contains("RUNNING")) {
                val rollback = suExec(
                    """
                    cp $BASE/mihomo.bak $BASE/mihomo
                    chmod 755 $BASE/mihomo
                    echo '$oldVersion' > $BASE/mihomo-version.txt
                    echo '$oldSource' > $BASE/mihomo-source.txt
                    $BASE/bettbox-proxy.sh restart
                    """.trimIndent(),
                    90,
                )
                appendEvent("FAILED: imported core $version failed to start, rolled back to $oldVersion")
                emitProgress("failed", message = "imported core failed to start, rolled back")
                return Result(
                    false,
                    "Imported core $version failed to start; rolled back to $oldVersion " +
                        "(rollback: ${rollback.second.take(200)})",
                    "kernelImportFailed",
                )
            }
        }
        appendEvent("kernel imported from local file: ${oldVersion.ifEmpty { "none" }} -> $version" + if (wasRunning) " (daemon restarted)" else "")
        emitProgress("done", percent = 100, message = version)
        return Result(
            true,
            "Core imported: $version (local import)$configNote" +
                if (wasRunning) ", daemon restarted" else "",
        )
    }

    /**
     * Delete the installed core. A running daemon is stopped first
     * (rules cleared) and boot autostart is removed, so the device is
     * never left with rules pointing at a missing core. Config, scripts
     * and logs are kept.
     */
    fun deleteKernel(): Result {
        val root = requestRoot()
        if (!root.ok) return root
        val (code, out) = suExec(
            """
            if [ -x $BASE/bettbox-proxy.sh ]; then $BASE/bettbox-proxy.sh stop || true; fi
            rm -f $SERVICE_D_SCRIPT $BASE/autostart
            rm -f $BASE/mihomo $BASE/mihomo.bak $BASE/mihomo.new $BASE/mihomo-version.txt $BASE/mihomo-source.txt
            mkdir -p $BASE/logs
            echo "\$(date '+%Y-%m-%d %H:%M:%S') kernel deleted by user (daemon stopped, rules cleared, autostart removed)" >> $BASE/logs/startup.log
            echo KERNEL_DELETED
            """.trimIndent(),
            60,
        )
        return if (code == 0 && out.contains("KERNEL_DELETED")) {
            Result(true, "Core deleted. Daemon stopped, rules cleared, boot autostart removed.")
        } else {
            Result(false, "delete core failed (code=$code): $out")
        }
    }

    /**
     * Streaming download with progress callbacks (percent -1 when the
     * server sends no Content-Length). Tries proxy/direct in the order
     * implied by [preferProxy], following redirects manually so the
     * proxy choice is preserved across hops.
     */
    private fun httpDownload(
        url: String,
        mixedPort: Int,
        preferProxy: Boolean,
        onProgress: ((downloaded: Long, total: Long) -> Unit)? = null,
    ): ByteArray {
        val attempts = if (preferProxy && mixedPort > 0) listOf(true, false) else listOf(false, true)
        var lastError: Exception? = null
        for (useProxy in attempts) {
            if (useProxy && mixedPort <= 0) continue
            try {
                var current = url
                repeat(6) {
                    val conn = if (useProxy) {
                        URL(current).openConnection(
                            Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", mixedPort)),
                        ) as HttpURLConnection
                    } else {
                        URL(current).openConnection() as HttpURLConnection
                    }
                    conn.connectTimeout = 15_000
                    conn.readTimeout = 120_000
                    conn.instanceFollowRedirects = false
                    conn.setRequestProperty("User-Agent", "Bettbox-TProxy")
                    conn.setRequestProperty("Accept", "application/vnd.github+json")
                    val code = conn.responseCode
                    if (code in 301..308) {
                        current = conn.getHeaderField("Location") ?: throw Exception("redirect without Location")
                        conn.disconnect()
                    } else if (code == 200) {
                        val total = conn.contentLengthLong
                        val out = java.io.ByteArrayOutputStream()
                        conn.inputStream.use { input ->
                            val buffer = ByteArray(64 * 1024)
                            var downloaded = 0L
                            var lastEmit = 0L
                            while (true) {
                                val n = input.read(buffer)
                                if (n < 0) break
                                out.write(buffer, 0, n)
                                downloaded += n
                                if (downloaded - lastEmit >= 256 * 1024) {
                                    lastEmit = downloaded
                                    onProgress?.invoke(downloaded, total)
                                }
                            }
                            onProgress?.invoke(downloaded, total)
                        }
                        return out.toByteArray()
                    } else {
                        throw Exception("HTTP $code for $current")
                    }
                }
                throw Exception("too many redirects for $url")
            } catch (e: Exception) {
                lastError = e
                Log.w(TAG, "download via ${if (useProxy) "proxy" else "direct"} failed: ${e.message}")
            }
        }
        throw lastError ?: Exception("download failed")
    }

    private fun httpGet(url: String, mixedPort: Int, preferProxy: Boolean): ByteArray =
        httpDownload(url, mixedPort, preferProxy)

    fun latestKernelVersion(mixedPort: Int): Result {
        return try {
            val body = httpGet(
                "https://api.github.com/repos/MetaCubeX/mihomo/releases/latest",
                mixedPort,
                preferProxy = isRunning(),
            ).decodeToString()
            val tag = Regex(""""tag_name"\s*:\s*"(v[^"]+)"""").find(body)?.groupValues?.get(1)
                ?: return Result(false, "cannot parse latest tag from GitHub API")
            Result(true, tag)
        } catch (e: Exception) {
            Result(false, "check update failed: ${e.message}")
        }
    }

    /** Compare vX.Y.Z strings; negative if a < b. */
    fun compareVersions(a: String, b: String): Int {
        fun parts(v: String) = v.trim().removePrefix("v").split(".")
            .map { it.takeWhile { c -> c.isDigit() }.toIntOrNull() ?: 0 }
        val pa = parts(a); val pb = parts(b)
        for (i in 0 until maxOf(pa.size, pb.size)) {
            val d = (pa.getOrElse(i) { 0 }) - (pb.getOrElse(i) { 0 })
            if (d != 0) return d
        }
        return 0
    }

    /**
     * Download latest mihomo arm64, verify, backup, replace, restart daemon
     * if it was running; roll back on any failure after replacement. This
     * is also the first-install path (no core yet): it is only ever called
     * after an explicit user choice, never silently at start time.
     */
    fun updateKernel(mixedPort: Int): Result {
        val root = requestRoot()
        if (!root.ok) {
            emitProgress("failed", message = root.message)
            return root
        }
        val latest = latestKernelVersion(mixedPort)
        if (!latest.ok) return latest
        val tag = latest.message
        val current = currentKernelVersion()
        if (current.isNotEmpty() && compareVersions(tag, current) <= 0) {
            return Result(true, "already latest: $current")
        }
        val asset = "mihomo-android-arm64-v8-$tag.gz"
        val url = "https://github.com/MetaCubeX/mihomo/releases/download/$tag/$asset"
        val gzFile = File(stageDir(), asset)
        val binFile = File(stageDir(), "mihomo.new")
        appendEvent("downloading core $tag (current ${current.ifEmpty { "none, first install" }})")
        emitProgress("downloadingCore", percent = 0, downloaded = 0, message = tag)
        try {
            val bytes = httpDownload(url, mixedPort, preferProxy = isRunning()) { downloaded, total ->
                emitProgress(
                    "downloadingCore",
                    percent = if (total > 0) (downloaded * 100 / total).toInt() else -1,
                    downloaded = downloaded,
                    total = total,
                    message = tag,
                )
            }
            gzFile.writeBytes(bytes)
            GZIPInputStream(gzFile.inputStream()).use { input ->
                FileOutputStream(binFile).use { input.copyTo(it) }
            }
            if (binFile.length() < 1_000_000) {
                appendEvent("FAILED: core download $tag too small (${binFile.length()} bytes)")
                emitProgress("failed", message = "downloaded kernel too small")
                return Result(
                    false,
                    "downloaded kernel too small (${binFile.length()} bytes), aborted",
                    "downloadFailed",
                )
            }
        } catch (e: Exception) {
            appendEvent("FAILED: core download $tag: ${e.message}")
            emitProgress("failed", message = "kernel download failed: ${e.message}")
            return Result(false, "kernel download failed: ${e.message}", "downloadFailed")
        }
        emitProgress("preparingCore", percent = 100, message = tag)

        val wasRunning = isRunning()
        val oldSource = kernelStatus().third
        // Verify the new binary runs before touching the installed one.
        val verify = suExec(
            """
            set -e
            mkdir -p $BASE/run
            cp ${binFile.absolutePath} $BASE/mihomo.new
            chmod 755 $BASE/mihomo.new
            $BASE/mihomo.new -v
            if [ -f $BASE/config.yaml ]; then
                $BASE/mihomo.new -t -d $BASE -f $BASE/config.yaml
            fi
            echo VERIFY_OK
            """.trimIndent(),
            60,
        )
        if (verify.first != 0 || !verify.second.contains("VERIFY_OK")) {
            suExec("rm -f $BASE/mihomo.new", 30)
            return Result(false, "new kernel failed -v verification, kept $current: ${verify.second}")
        }

        val swap = suExec(
            """
            set -e
            [ -f $BASE/mihomo ] && cp $BASE/mihomo $BASE/mihomo.bak || true
            mv $BASE/mihomo.new $BASE/mihomo
            chmod 755 $BASE/mihomo
            echo '$tag' > $BASE/mihomo-version.txt
            echo 'download' > $BASE/mihomo-source.txt
            echo SWAP_OK
            """.trimIndent(),
            60,
        )
        if (swap.first != 0 || !swap.second.contains("SWAP_OK")) {
            return Result(false, "kernel replace failed, kept $current: ${swap.second}")
        }

        if (wasRunning) {
            val restart = suExec("$BASE/bettbox-proxy.sh restart", 90)
            if (restart.first != 0 || !restart.second.contains("RUNNING")) {
                // Roll back to the previous binary and bring the proxy back.
                val rollback = suExec(
                    """
                    cp $BASE/mihomo.bak $BASE/mihomo
                    chmod 755 $BASE/mihomo
                    echo '$current' > $BASE/mihomo-version.txt
                    echo '$oldSource' > $BASE/mihomo-source.txt
                    $BASE/bettbox-proxy.sh restart
                    """.trimIndent(),
                    90,
                )
                return Result(
                    false,
                    "kernel $tag failed to start, rolled back to $current " +
                        "(rollback: ${rollback.second})",
                )
            }
        }
        appendEvent("kernel downloaded: ${current.ifEmpty { "none" }} -> $tag" + if (wasRunning) " (daemon restarted)" else "")
        emitProgress("done", percent = 100, message = tag)
        return Result(
            true,
            (if (current.isEmpty()) "core downloaded and installed: $tag"
            else "kernel updated: $current -> $tag") +
                if (wasRunning) " (daemon restarted)" else "",
        )
    }

    // ------------------------------------------------------ startup log --
    fun appendEvent(message: String) {
        val safe = message.replace("'", "'\\''").replace("\n", " ")
        suExec(
            "mkdir -p $BASE/logs && echo \"\$(date '+%Y-%m-%d %H:%M:%S') $safe\" >> $BASE/logs/startup.log",
            15,
        )
    }

    /** Tail of /data/adb/bettbox/logs/startup.log ("" when absent/no root). */
    fun readStartupLog(lines: Int = 200): String {
        val (code, out) = suExec("tail -n $lines $BASE/logs/startup.log 2>/dev/null", 15)
        return if (code == 0) out else ""
    }

    /** source: "mihomo" (daemon output) or "startup" (event log). */
    fun readLog(source: String, lines: Int = 500): String {
        val file = if (source == "startup") "$BASE/logs/startup.log" else "$BASE/logs/mihomo.log"
        val (code, out) = suExec("tail -n $lines $file 2>/dev/null", 20)
        return if (code == 0) out else ""
    }

    fun clearLog(source: String): Result {
        val file = if (source == "startup") "$BASE/logs/startup.log" else "$BASE/logs/mihomo.log"
        val (code, out) = suExec("mkdir -p $BASE/logs && : > $file && echo CLEARED", 15)
        return if (code == 0) Result(true, out) else Result(false, out)
    }

    fun clearStartupLog(): Result {
        val (code, out) = suExec(
            "mkdir -p $BASE/logs && : > $BASE/logs/startup.log && echo CLEARED",
            15,
        )
        return if (code == 0) Result(true, out) else Result(false, out)
    }

    // ------------------------------------------------------------ misc ----
    /** Resolve package names to uids for bypass / only lists. */
    fun uidsForPackages(packages: List<String>): List<Int> {
        val pm = context.packageManager
        return packages.mapNotNull { pkg ->
            runCatching { pm.getApplicationInfo(pkg, 0).uid }.getOrNull()
        }.distinct()
    }

    fun appUid(): Int = context.applicationInfo.uid

    /** SharedPreferences flag written by Dart (shared_preferences plugin). */
    fun isTransparentModeEnabled(): Boolean {
        val prefs = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        return prefs.getBoolean("flutter.root_proxy_enabled", false)
    }
}
