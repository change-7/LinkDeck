package com.pdg.galaxymicrolaunchpad

import java.io.ByteArrayOutputStream
import java.io.InputStream

/** Keeps unfinished UTF-8 frames across socket read timeouts. */
internal class RemoteBridgeLineReader(private val input: InputStream) {
    private val chunk = ByteArray(8 * 1024)
    private val pending = ByteArrayOutputStream()
    private var offset = 0
    private var end = 0

    fun readLine(): String? {
        while (true) {
            if (offset == end) {
                val count = input.read(chunk)
                if (count < 0) return if (pending.size() == 0) null else takeLine()
                offset = 0
                end = count
            }
            val start = offset
            while (offset < end && chunk[offset] != 10.toByte()) offset++
            pending.write(chunk, start, offset - start)
            if (offset < end) {
                offset++
                return takeLine()
            }
        }
    }

    private fun takeLine(): String {
        val line = String(pending.toByteArray(), Charsets.UTF_8)
        pending.reset()
        return line.removeSuffix("\r")
    }
}
