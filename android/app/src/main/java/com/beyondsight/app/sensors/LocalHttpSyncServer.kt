package com.beyondsight.app.sensors

import android.util.Log
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Embedded local Wi-Fi HTTP server (:8787) compatible with Beyond Sight Studio Web App
 * and `tools/fetch_logs.py`.
 */
class LocalHttpSyncServer(
    private val port: Int = 8787,
    private val statusProvider: () -> ByteArray,
    private val liveProvider: () -> ByteArray,
    private val snapshotProvider: () -> ByteArray,
    private val logsProvider: () -> ByteArray,
    private val onClearLogs: () -> Unit = {}
) {
    private val running = AtomicBoolean(false)
    @Volatile private var serverSocket: ServerSocket? = null
    @Volatile private var acceptExecutor: ExecutorService? = null
    @Volatile private var workerPool: ExecutorService? = null

    fun start(): String {
        if (running.compareAndSet(false, true)) {
            val acceptor = Executors.newSingleThreadExecutor()
            val workers = Executors.newFixedThreadPool(4)
            acceptExecutor = acceptor
            workerPool = workers

            acceptor.execute {
                try {
                    ServerSocket().use { ss ->
                        ss.reuseAddress = true
                        ss.bind(InetSocketAddress(port))
                        serverSocket = ss
                        if (!running.get()) return@execute
                        while (running.get()) {
                            val client = ss.accept()
                            if (!running.get()) {
                                runCatching { client.close() }
                                break
                            }
                            runCatching { workers.execute { handle(client) } }
                                .onFailure { runCatching { client.close() } }
                        }
                    }
                } catch (e: Exception) {
                    if (running.get()) {
                        Log.w("LocalHttpSyncServer", "HTTP server stopped: ${e.message}")
                    }
                } finally {
                    serverSocket = null
                    running.set(false)
                }
            }
        }
        return "http://${localIpv4() ?: "android.local"}:$port"
    }

    fun stop() {
        running.set(false)
        runCatching { serverSocket?.close() }
        serverSocket = null
        acceptExecutor?.shutdownNow()
        workerPool?.shutdownNow()
        acceptExecutor = null
        workerPool = null
    }

    private fun handle(socket: Socket) {
        runCatching {
            socket.use { s ->
                s.soTimeout = 3000
                val reader = BufferedReader(InputStreamReader(s.getInputStream(), Charsets.UTF_8))
                val reqLine = reader.readLine() ?: return
                // Drain HTTP headers up to blank line to avoid TCP RST on close
                var headerCount = 0
                while (headerCount < 64) {
                    val line = reader.readLine() ?: break
                    if (line.isEmpty()) break
                    headerCount++
                }

                val parts = reqLine.split(" ")
                val method = parts.getOrNull(0) ?: "GET"
                val rawPath = parts.getOrNull(1) ?: "/"
                val path = rawPath.substringBefore("?")

                if (method == "OPTIONS") {
                    val preflight = (
                        "HTTP/1.1 204 No Content\r\n" +
                            "Access-Control-Allow-Origin: *\r\n" +
                            "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n" +
                            "Access-Control-Allow-Headers: Content-Type\r\n" +
                            "Content-Length: 0\r\n" +
                            "Connection: close\r\n\r\n"
                        ).toByteArray(Charsets.UTF_8)
                    s.getOutputStream().write(preflight)
                    s.getOutputStream().flush()
                    return
                }

                val (statusLine, contentType, body) = when {
                    path == "/live" && method == "GET" -> Triple("200 OK", "application/json; charset=utf-8", liveProvider())
                    path == "/snapshot" && method == "GET" -> Triple("200 OK", "application/json; charset=utf-8", snapshotProvider())
                    path == "/logs" && method == "GET" -> Triple("200 OK", "application/x-ndjson; charset=utf-8", logsProvider())
                    path == "/clear" && method == "POST" -> {
                        onClearLogs()
                        Triple("200 OK", "application/json; charset=utf-8", """{"cleared":true}""".toByteArray(Charsets.UTF_8))
                    }
                    (path == "/" || path == "/status") && method == "GET" -> Triple("200 OK", "application/json; charset=utf-8", statusProvider())
                    else -> Triple("404 Not Found", "application/json; charset=utf-8", """{"error":"not found"}""".toByteArray(Charsets.UTF_8))
                }

                val headers = buildString {
                    append("HTTP/1.1 $statusLine\r\n")
                    append("Content-Type: $contentType\r\n")
                    append("Content-Length: ${body.size}\r\n")
                    append("Access-Control-Allow-Origin: *\r\n")
                    append("Connection: close\r\n\r\n")
                }.toByteArray(Charsets.UTF_8)

                val out = s.getOutputStream()
                out.write(headers)
                out.write(body)
                out.flush()
            }
        }
    }

    companion object {
        fun localIpv4(): String? {
            return runCatching {
                val ifaces = NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
                    .filter { it.isUp && !it.isLoopback && !it.isVirtual }
                val preferred = ifaces.sortedByDescending { iface ->
                    when {
                        iface.name.startsWith("wlan") -> 3
                        iface.name.startsWith("eth") -> 2
                        iface.name.startsWith("ap") -> 1
                        else -> 0
                    }
                }
                preferred
                    .flatMap { it.inetAddresses.toList() }
                    .firstOrNull { !it.isLoopbackAddress && it is Inet4Address && !it.hostAddress.orEmpty().startsWith("169.254") }
                    ?.hostAddress
            }.getOrNull()
        }
    }
}
