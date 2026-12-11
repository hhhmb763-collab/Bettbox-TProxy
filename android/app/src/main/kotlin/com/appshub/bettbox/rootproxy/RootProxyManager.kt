package com.appshub.bettbox.rootproxy

import android.content.Context
import android.util.Log
import com.appshub.bettbox.BettboxApplication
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
    const val REDIR_PORT = 9797
    const val TPROXY_PORT = 9898
    const val DNS_PORT = 1053

    data class Result(val ok: Boolean, val message: String)

    private val context: Context get() = BettboxApplication.getAppContext()

    // ------------------------------------------------------------ su ----
    /** Run a shell script as root; returns exit code to combined output. */
    fun suExec(script: String, timeoutSec: Long = 60): Pair<Int, String> {
        return try {
            val process = ProcessBuilder("su", "-c", script)
                .redirectErrorStream(true)
                .start()
            val output = StringBuilder()
            val reader = Thread {
                process.inputStream.bufferedReader().forEachLine { line ->
                    synchronized(output) { output.appendLine(line) }
                }
            }
            reader.start()
            val finished = process.waitFor(timeoutSec, java.util.concurrent.TimeUnit.SECONDS)
            if (!finished) {
                process.destroyForcibly()
                return -1 to "su command timed out after ${timeoutSec}s\n$output"
            }
            reader.join(2000)
            process.exitValue() to output.toString().trim()
        } catch (e: Exception) {
            Log.e(TAG, "suExec failed", e)
            -1 to "su failed: ${e.message} (is root granted to Bettbox?)"
        }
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

    private fun bundledKernelVersion(): String =
        runCatching {
            context.assets.open("rootproxy/mihomo-version.txt")
                .bufferedReader().readText().trim()
        }.getOrDefault("")

    /**
     * Install scripts (+ config/proxy.conf when given) into /data/adb/bettbox.
     * The bundled mihomo binary is only (re)installed when missing or when
     * its recorded version differs from the bundled one, so a kernel update
     * done in-app is not silently downgraded by the next start.
     */
    fun installFiles(configYaml: String?, proxyConf: String?, homeDir: String? = null): Result {
        val proxyScript = stageAsset("bettbox-proxy.sh")
        val serviceScript = stageAsset("bettbox-service.sh")
        val staged = mutableListOf(proxyScript, serviceScript)

        var configFile: File? = null
        if (configYaml != null) {
            configFile = File(stageDir(), "config.yaml").apply { writeText(configYaml) }
            staged += configFile
        }
        var confFile: File? = null
        if (proxyConf != null) {
            confFile = File(stageDir(), "proxy.conf").apply { writeText(proxyConf) }
            staged += confFile
        }

        val bundled = bundledKernelVersion()
        val (_, installedVersion) = suExec("cat $BASE/mihomo-version.txt 2>/dev/null; test -x $BASE/mihomo && echo BIN_OK")
        val needBinary = !installedVersion.contains("BIN_OK") ||
            (bundled.isNotEmpty() && !installedVersion.contains(bundled) &&
                compareVersions(installedVersion.lineSequence().firstOrNull()?.trim() ?: "", bundled) < 0)

        var binaryGz: File? = null
        if (needBinary) {
            binaryGz = stageAsset("mihomo-arm64.gz")
            staged += binaryGz
        }

        val sb = StringBuilder()
        sb.appendLine("set -e")
        sb.appendLine("mkdir -p $BASE/run /data/adb/service.d")
        sb.appendLine("cp ${proxyScript.absolutePath} $BASE/bettbox-proxy.sh")
        sb.appendLine("cp ${serviceScript.absolutePath} $BASE/bettbox-service.sh")
        sb.appendLine("chmod 755 $BASE/bettbox-proxy.sh $BASE/bettbox-service.sh")
        if (configFile != null) sb.appendLine("cp ${configFile.absolutePath} $BASE/config.yaml && chmod 600 $BASE/config.yaml")
        if (confFile != null) sb.appendLine("cp ${confFile.absolutePath} $BASE/proxy.conf && chmod 644 $BASE/proxy.conf")
        if (binaryGz != null) {
            sb.appendLine("gzip -dc ${binaryGz.absolutePath} > $BASE/mihomo.new")
            sb.appendLine("chmod 755 $BASE/mihomo.new")
            sb.appendLine("$BASE/mihomo.new -v >/dev/null")
            sb.appendLine("mv $BASE/mihomo.new $BASE/mihomo")
            sb.appendLine("echo '$bundled' > $BASE/mihomo-version.txt")
        }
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
        sb.appendLine("echo INSTALL_OK")
        val (code, out) = suExec(sb.toString(), 120)
        return if (code == 0 && out.contains("INSTALL_OK")) {
            Result(true, "installed")
        } else {
            Result(false, "install failed (code=$code): $out")
        }
    }

    // --------------------------------------------------------- control ----
    fun start(configYaml: String, proxyConf: String, homeDir: String? = null): Result {
        appendEvent("app: manual start")
        val install = installFiles(configYaml, proxyConf, homeDir)
        if (!install.ok) return install
        val (probe, warnings) = applyProbeDegrade(proxyConf)
        val (code, out) = suExec("$BASE/bettbox-proxy.sh start", 90)
        val warnText = if (warnings.isEmpty()) "" else "\nWARN: " + warnings.joinToString("; ")
        return if (code == 0 && out.contains("RUNNING")) {
            Result(true, out + warnText)
        } else {
            Result(false, "start failed (code=$code): $out$warnText\nprobe:\n$probe")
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
            warnings += "kernel TPROXY target unavailable: UDP (except DNS) will go direct, TCP still proxied"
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
        val install = installFiles(configYaml, proxyConf, homeDir)
        if (!install.ok) return install
        applyProbeDegrade(proxyConf)
        if (!isRunning()) return Result(true, "config synced (daemon not running)")
        return try {
            val conn = URL("http://127.0.0.1:9090/configs?force=true")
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
                    Result(true, "daemon config hot-reloaded, rules reapplied")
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
                Result(true, "daemon restarted with new config (hot reload failed: ${e.message})")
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

    /** Start from the already-installed config (QS tile cold path). */
    fun startInstalled(): Result {
        val (code, out) = suExec("$BASE/bettbox-proxy.sh start", 90)
        return if (code == 0 && out.contains("RUNNING")) Result(true, out)
        else Result(false, "start failed (code=$code): $out")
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
    fun currentKernelVersion(): String {
        val (_, out) = suExec(
            "cat $BASE/mihomo-version.txt 2>/dev/null; $BASE/mihomo -v 2>/dev/null | head -1",
            30,
        )
        val fromFile = out.lineSequence().firstOrNull()?.trim().orEmpty()
        if (fromFile.startsWith("v")) return fromFile
        val parsed = Regex("""v\d+\.\d+\.\d+""").find(out)?.value
        return parsed ?: bundledKernelVersion()
    }

    private fun httpGet(url: String, mixedPort: Int, preferProxy: Boolean): ByteArray {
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
                        return conn.inputStream.use { it.readBytes() }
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
     * if it was running; roll back on any failure after replacement.
     */
    fun updateKernel(mixedPort: Int): Result {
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
        try {
            val bytes = httpGet(url, mixedPort, preferProxy = isRunning())
            gzFile.writeBytes(bytes)
            GZIPInputStream(gzFile.inputStream()).use { input ->
                FileOutputStream(binFile).use { input.copyTo(it) }
            }
            if (binFile.length() < 1_000_000) {
                return Result(false, "downloaded kernel too small (${binFile.length()} bytes), aborted")
            }
        } catch (e: Exception) {
            return Result(false, "kernel download failed: ${e.message}")
        }

        val wasRunning = isRunning()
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
        appendEvent("kernel updated: $current -> $tag" + if (wasRunning) " (daemon restarted)" else "")
        return Result(true, "kernel updated: $current -> $tag" + if (wasRunning) " (daemon restarted)" else "")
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
