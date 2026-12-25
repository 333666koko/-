// Offline JVM checks of the private container parsers, not the Android bitmap decoders.
package com.luna.luna

import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.lang.reflect.Method
import java.nio.ByteBuffer
import java.util.zip.CRC32
import java.util.zip.DeflaterOutputStream
import java.util.Base64

private fun chunk(type: String, data: ByteArray = byteArrayOf()): ByteArray {
    val name = type.toByteArray(Charsets.US_ASCII)
    val crc = CRC32().apply { update(name); update(data) }
    val bytes = ByteArrayOutputStream()
    DataOutputStream(bytes).use {
        it.writeInt(data.size)
        it.write(name)
        it.write(data)
        it.writeInt(crc.value.toInt())
    }
    return bytes.toByteArray()
}

private fun zlib(raw: ByteArray): ByteArray {
    val bytes = ByteArrayOutputStream()
    DeflaterOutputStream(bytes).use { it.write(raw) }
    return bytes.toByteArray()
}

private fun png(width: Int, height: Int, vararg chunks: ByteArray): ByteArray {
    val header = ByteBuffer.allocate(13).putInt(width).putInt(height).put(8.toByte()).array()
    // Remaining header bytes are zero: grayscale, default compression/filter, no interlace.
    return ByteArrayOutputStream().apply {
        write(byteArrayOf(0x89.toByte(), 0x50, 0x4e, 0x47, 13, 10, 26, 10))
        write(chunk("IHDR", header))
        chunks.forEach { write(it) }
        write(chunk("IEND"))
    }.toByteArray()
}

private fun grayIdat(width: Int, height: Int) = chunk("IDAT", zlib(ByteArray((width + 1) * height)))

// Synthetic 2x3 flat grayscale JPEG generated once with Pillow; the fixture
// keeps this JVM-only test independent of the host's libjpeg installation.
private fun jpegFixture(): ByteArray = Base64.getDecoder().decode(
    "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAADAAIBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAAf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AH//Z",
)

private fun withExif(jpeg: ByteArray): ByteArray {
    // Insert APP1 after the JDK encoder's APP0/JFIF without changing the image scan.
    check(jpeg[2] == 0xff.toByte() && jpeg[3] == 0xe0.toByte())
    val insertAt = 4 + ((jpeg[4].toInt() and 0xff) shl 8) + (jpeg[5].toInt() and 0xff)
    val app1 = byteArrayOf(
        0xff.toByte(), 0xe1.toByte(), 0, 34,
        69, 120, 105, 102, 0, 0, // Exif identifier
        0x49, 0x49, 42, 0, 8, 0, 0, 0, // Little-endian TIFF with IFD0 at offset 8
        1, 0, 0x12, 0x01, 3, 0, 1, 0, 0, 0, 1, 0, 0, 0, // Orientation = 1
        0, 0, 0, 0, // No next IFD
    )
    return jpeg.copyOfRange(0, insertAt) + app1 + jpeg.copyOfRange(insertAt, jpeg.size)
}

fun main() {
    val policy = PerlicaPocketPhoto
    fun parser(name: String) = policy.javaClass.getDeclaredMethod(name, ByteArray::class.java).apply {
        isAccessible = true
    }
    val pngShape = parser("pngShape")
    val jpegShape = parser("jpegShape")
    var pngChecks = 0
    var jpegChecks = 0

    fun verify(method: Method, label: String, bytes: ByteArray, expected: Pair<Int, Int>? = null) {
        val actual = method.invoke(policy, bytes)
        check(actual == expected) { "$label: expected $expected, got $actual" }
        if (method == pngShape) pngChecks++ else jpegChecks++
    }

    val compressed = zlib(ByteArray((2 + 1) * 3))
    val idat = chunk("IDAT", compressed)
    val staticPng = png(2, 3, idat)
    verify(pngShape, "static grayscale PNG", staticPng, 2 to 3)
    val split = compressed.size / 2
    verify(pngShape, "one stream split over two IDATs", png(2, 3,
        chunk("IDAT", compressed.copyOfRange(0, split)), chunk("IDAT", compressed.copyOfRange(split, compressed.size))), 2 to 3)
    val badCrc = idat.copyOf().apply { this[lastIndex] = (this[lastIndex].toInt() xor 1).toByte() }
    verify(pngShape, "changed IDAT CRC only", png(2, 3, badCrc))
    val text = chunk("tEXt", "Comment\u0000synthetic".toByteArray(Charsets.US_ASCII))
    verify(pngShape, "CRC-correct text metadata", png(2, 3, text, idat))
    // A second empty zlib stream leaves the expected inflated length unchanged.
    val extraStream = zlib(byteArrayOf())
    verify(pngShape, "concatenated zlib streams in one IDAT", png(2, 3, chunk("IDAT", compressed + extraStream)))
    verify(pngShape, "second zlib stream in another IDAT", png(2, 3, idat, chunk("IDAT", extraStream)))
    verify(pngShape, "byte after IEND", staticPng + byteArrayOf(0))
    verify(pngShape, "width at the limit", png(4096, 1, grayIdat(4096, 1)), 4096 to 1)
    verify(pngShape, "height at the limit", png(1, 4096, grayIdat(1, 4096)), 1 to 4096)
    verify(pngShape, "width exceeds the limit", png(4097, 1, grayIdat(4097, 1)))
    verify(pngShape, "height exceeds the limit", png(1, 4097, grayIdat(1, 4097)))

    val jpeg = jpegFixture()
    verify(jpegShape, "baseline grayscale JPEG", jpeg, 2 to 3)
    verify(jpegShape, "EXIF APP1", withExif(jpeg))
    verify(jpegShape, "truncated JPEG EOI", jpeg.copyOf(jpeg.size - 1))
    println("PerlicaPocketPhotoPolicy: ${pngChecks + jpegChecks} checks passed (PNG=$pngChecks, JPEG=$jpegChecks; offline JVM).")
}
