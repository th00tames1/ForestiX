package com.hcjeong.forestix.ui

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.OutputStream
import kotlinx.coroutines.CancellationException
import org.junit.Assert.*
import org.junit.Test

class ZipDocumentSaveTest {
    @Test fun copiesAllBytesInBoundedChunks() {
        val source=ByteArray(3*1024*1024+37){(it%251).toByte()}
        var largestRead=0
        val input=object:ByteArrayInputStream(source){
            override fun read(target:ByteArray,offset:Int,length:Int):Int {
                largestRead=maxOf(largestRead,length)
                return super.read(target,offset,length)
            }
        }
        val output=ByteArrayOutputStream()
        copyZipBytes(input,output,source.size.toLong())
        assertArrayEquals(source,output.toByteArray())
        assertTrue(largestRead in 1..64*1024)
    }

    @Test fun doesNotReportSuccessIfSourceSizeChanges() {
        val bytes=byteArrayOf(1,2,3)
        assertThrows(IOException::class.java){copyZipBytes(bytes.inputStream(),ByteArrayOutputStream(),2L)}
        assertThrows(IOException::class.java){copyZipBytes(bytes.inputStream(),ByteArrayOutputStream(),4L)}
        assertThrows(IOException::class.java){copyZipBytes(bytes.inputStream(),ByteArrayOutputStream(),Int.MAX_VALUE.toLong()+1)}
    }

    @Test fun propagatesWriteFailuresAndCancellation() {
        val bytes=ByteArray(200_000)
        val output=object:OutputStream(){override fun write(value:Int){throw IOException("Device full")}}
        assertThrows(IOException::class.java){copyZipBytes(bytes.inputStream(),output,bytes.size.toLong())}
        var checks=0
        val partial=ByteArrayOutputStream()
        assertThrows(CancellationException::class.java){
            copyZipBytes(bytes.inputStream(),partial,bytes.size.toLong()){
                if(++checks==2)throw CancellationException()
            }
        }
        assertTrue(partial.size() in 1 until bytes.size)
    }
}
