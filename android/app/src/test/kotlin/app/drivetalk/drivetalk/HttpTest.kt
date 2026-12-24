package app.drivetalk.drivetalk

import java.net.ConnectException
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class HttpTest {
    /** A tiny server that counts connections; [answer] gets the request number. */
    private class Server(val answersPerConnection: Int = 100, val answer: (Int) -> Pair<Int, String>) {
        val connections = AtomicInteger()
        val requests = AtomicInteger()
        private val socket = ServerSocket(0)
        val url = "http://127.0.0.1:${socket.localPort}/rpc/x"

        init {
            Thread {
                while (true) {
                    val s = try { socket.accept() } catch (e: Exception) { return@Thread }
                    connections.incrementAndGet()
                    Thread { serve(s) }.start()
                }
            }.apply { isDaemon = true }.start()
        }

        private fun serve(s: Socket) = s.use {
            val input = s.getInputStream()
            repeat(answersPerConnection) {
                var length = 0
                val line = StringBuilder()
                while (true) {
                    val b = input.read()
                    if (b < 0) return@use
                    if (b == '\n'.code) {
                        val l = line.toString().trim()
                        line.clear()
                        if (l.isEmpty()) break
                        if (l.lowercase().startsWith("content-length:")) length = l.substringAfter(':').trim().toInt()
                    } else {
                        line.append(b.toChar())
                    }
                }
                repeat(length) { input.read() }
                val (code, text) = answer(requests.incrementAndGet())
                val bytes = text.toByteArray()
                s.getOutputStream().write("HTTP/1.1 $code X\r\nContent-Length: ${bytes.size}\r\n\r\n".toByteArray() + bytes)
                s.getOutputStream().flush()
            }
        }

        fun close() = socket.close()
    }

    private fun post(url: String) = Http.post(url, "key", """{"a":1}""", 2_000, 2_000)

    @Test fun `many questions, one connection`() {
        val server = Server { 200 to "\"available\"" }
        repeat(10) { assertEquals(200 to "\"available\"", post(server.url)) }
        assertEquals(10, server.requests.get())
        assertEquals(1, server.connections.get())
        server.close()
    }

    @Test fun `the kept connection was closed meanwhile - the question still gets through`() {
        val server = Server(answersPerConnection = 1) { 200 to "ok$it" }
        repeat(4) {
            assertEquals(200 to "ok${it + 1}", post(server.url))
            Thread.sleep(50)
        }
        server.close()
    }

    @Test fun `a server error is an answer, not a broken network`() {
        val server = Server { 500 to """{"message":"no"}""" }
        assertEquals(500 to """{"message":"no"}""", post(server.url))
        assertEquals(1, server.requests.get())
        server.close()
    }

    @Test fun `no network throws at once`() {
        val server = Server { 200 to "" }
        server.close()
        assertThrows(ConnectException::class.java) { post(server.url) }
    }
}
