package com.beyondsight.app.sensors

import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.Inet4Address
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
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
    private val logsProvider: () -> ByteArray
) {
    private val running = AtomicBoolean(false)
    private var serverSocket: ServerSocket? = null
    private val pool = Executors.newCachedThreadPool()

    fun start(): String {
        if (running.compareAndSet(false, true)) {
            pool.execute {
                runCatching {
                    val ss = ServerSocket(port)
                    serverSocket = ss
                    while (running.get()) {
                        val client = ss.accept()
                        pool.execute { handle(client) }
                    }
                }
            }
        }
        return "http://${localIpv4() ?: "android.local"}:$port"
    }

    fun stop() {
        running.set(false)
        runCatching { serverSocket?.close() }
        serverSocket = null
    }

    private fun handle(socket: Socket) {
        socket.use { s ->
            val reader = BufferedReader(InputStreamReader(s.getInputStream()))
            val reqLine = reader.readLine() ?: return
            val parts = reqLine.split(" ")
            val path = parts.getOrNull(1) ?: "/"

            val (contentType, body) = when {
                path.startsWith("/live") -> "application/json; charset=utf-8" to liveProvider()
                path.startsWith("/snapshot") -> "application/json; charset=utf-8" to snapshotProvider()
                path.startsWith("/logs") -> "application/x-ndjson; charset=utf-8" to logsProvider()
                else -> "application/json; charset=utf-8" to statusProvider()
            }

            val headers = buildString {
                append("HTTP/1.1 200 OK\r\n")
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

    companion object {
        fun localIpv4(): String? {
            return runCatching {
                NetworkInterface.getNetworkInterfaces()?.toList()
                    ?.flatMap { it.inetAddresses.toList() }
                    ?.firstOrNull { !it.isLoopbackAddress && it is Inet4Address && !it.hostAddress.orEmpty().startsWith("169.254") }
                    ?.hostAddress
            }.getOrNull()
        }
    }
}
