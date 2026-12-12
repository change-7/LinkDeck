package com.pdg.galaxymicrolaunchpad

import java.io.InputStream
import java.net.SocketTimeoutException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class RemoteBridgeLineReaderTest {
    @Test
    fun timeoutPreservesPartialCompletionFrameAndFollowingHeartbeat() {
        val frames = "{\"completionEventID\":8,\"title\":\"완료\"}\n{\"type\":\"heartbeat\"}\n".toByteArray()
        val split = frames.indexOfFirst { it < 0 } + 1
        val input = object : InputStream() {
            private var reads = 0
            override fun read(): Int = error("Expected a buffered read")
            override fun read(buffer: ByteArray, offset: Int, length: Int): Int = when (reads++) {
                0 -> split.also { frames.copyInto(buffer, offset, endIndex = split) }
                1 -> throw SocketTimeoutException()
                2 -> (frames.size - split).also { frames.copyInto(buffer, offset, startIndex = split) }
                else -> -1
            }
        }
        val reader = RemoteBridgeLineReader(input)
        assertThrows(SocketTimeoutException::class.java) { reader.readLine() }
        assertEquals("{\"completionEventID\":8,\"title\":\"완료\"}", reader.readLine())
        assertEquals("{\"type\":\"heartbeat\"}", reader.readLine())
        assertNull(reader.readLine())
    }
}
