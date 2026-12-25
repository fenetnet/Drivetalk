package app.drivetalk.drivetalk

import java.io.EOFException
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.SocketException
import java.net.URL

/**
 * One request to our server. The connection stays open for the next one
 * (never disconnected after an answer): on a drive there is one every half
 * a minute, and opening a new secure connection each time costs more
 * battery, data and time than the question itself.
 */
object Http {
    /** The status code and the answer's text. Throws when there's no network. */
    fun post(url: String, key: String, body: String, connectMs: Int, readMs: Int): Pair<Int, String> {
        var again = true
        while (true) {
            val c = URL(url).openConnection() as HttpURLConnection
            try {
                c.requestMethod = "POST"
                c.connectTimeout = connectMs
                c.readTimeout = readMs
                c.doOutput = true
                c.setRequestProperty("apikey", key)
                c.setRequestProperty("Content-Type", "application/json")
                c.outputStream.use { it.write(body.toByteArray()) }
                val code = c.responseCode
                // Read to the end: only then can the connection be reused.
                val text = (if (code in 200..299) c.inputStream else c.errorStream)
                    ?.bufferedReader()?.use { it.readText() } ?: ""
                return code to text
            } catch (e: Exception) {
                c.disconnect()
                // The kept connection had been closed meanwhile: a new one.
                if (again && keptConnectionDied(e)) {
                    again = false
                    continue
                }
                throw e
            }
        }
    }

    private fun keptConnectionDied(e: Exception): Boolean =
        e is EOFException || (e is SocketException && e !is ConnectException)
}
