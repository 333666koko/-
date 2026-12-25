package com.luna.luna

import android.Manifest
import android.app.Dialog
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.SurfaceTexture
import android.hardware.camera2.*
import android.media.ImageReader
import android.os.Handler
import android.os.Looper
import android.util.Size
import android.view.Gravity
import android.view.Surface
import android.view.TextureView
import android.view.ViewGroup
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer

/** User-confirmed, memory-only rear-camera capture. All mutable state is main-thread confined. */
internal class PerlicaPocketCamera(private val activity: MainActivity) {
    companion object {
        private const val CHANNEL = "com.luna.luna/perlica_pocket_camera"
        private const val REQUEST_CAMERA = 8421
        private const val MAX_PIXELS = 4_000_000L
        private const val MAX_JPEG_BYTES = 10 * 1024 * 1024
        private const val WATCHDOG_MS = 30_000L
    }

    private val main = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private var resumed = false
    private var busy = false
    private var closed = false
    private var generation = 0
    private var result: MethodChannel.Result? = null
    private var dialog: Dialog? = null
    private var texture: TextureView? = null
    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var reader: ImageReader? = null
    private var previewSurface: Surface? = null
    private var captureSensorTimestamp: Long? = null
    private var imageTimestamp: Long? = null
    private var imageBytes: ByteArray? = null
    private var stillCapturePending = false
    private var previewReady = false
    private var previewStarted = false
    private var previewFrameVisible = false
    private var captureButton: Button? = null
    private val watchdog = Runnable { finishError("POCKET_CAMERA_TIMEOUT") }

    fun configure(flutterEngine: FlutterEngine) {
        channel?.setMethodCallHandler(null)
        if (activity.packageName != "org.perlica.pocket" &&
            activity.packageName != "org.perlica.pocket.new") return
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, reply -> handle(call, reply) }
        }
    }

    fun onResume() { onMain { resumed = true } }

    fun onPause() = onMain {
        resumed = false
        if (busy) finishError("POCKET_CAMERA_INACTIVE") else releaseCamera()
    }

    fun close() = onMain {
        closed = true
        channel?.setMethodCallHandler(null)
        channel = null
        if (busy) finishError("POCKET_CAMERA_CLOSED") else releaseCamera()
    }

    private fun handle(call: MethodCall, reply: MethodChannel.Result) = onMain {
        if (closed || !resumed || (activity.packageName != "org.perlica.pocket" &&
            activity.packageName != "org.perlica.pocket.new")) {
            reply.error("POCKET_CAMERA_INACTIVE", "Camera unavailable", null); return@onMain
        }
        if (call.arguments != null) { reply.error("POCKET_CAMERA_ARGUMENTS", "Arguments must be null", null); return@onMain }
        when (call.method) {
            "cancel" -> {
                // Allow cancellation of the current capture despite exclusivity;
                // finish() nulls the pending result synchronously and once.
                if (busy) finishSuccess(null)
                reply.success(null)
            }
            "capture" -> {
                if (busy) { reply.error("POCKET_CAMERA_BUSY", "Camera operation in progress", null); return@onMain }
                if (!activity.hasWindowFocus() || activity.isFinishing || activity.isDestroyed) {
                    reply.error("POCKET_CAMERA_INACTIVE", "Camera owner is not foreground", null); return@onMain
                }
                if (activity.checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                    try { activity.requestPermissions(arrayOf(Manifest.permission.CAMERA), REQUEST_CAMERA) } catch (_: Exception) {
                        reply.error("POCKET_CAMERA_UNAVAILABLE", "Camera unavailable", null); return@onMain
                    }
                    reply.error("POCKET_CAMERA_PERMISSION", "Camera permission required; try again after granting", null)
                    return@onMain
                }
                busy = true; result = reply; generation++
                try { openDialog(generation) } catch (_: Exception) { finishError("POCKET_CAMERA_UNAVAILABLE") }
            }
            else -> reply.notImplemented()
        }
    }

    private fun openDialog(token: Int) {
        val preview = TextureView(activity)
        texture = preview
        val root = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL; setPadding(20, 20, 20, 20) }
        root.addView(TextView(activity).apply {
            text = "小佩私聊 · 拍照\n拍摄后仅在本机预览，确认发送前不会上传。"
        })
        root.addView(preview, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        val actions = LinearLayout(activity).apply { gravity = Gravity.CENTER; orientation = LinearLayout.HORIZONTAL }
        val cancel = Button(activity).apply { text = "取消"; setOnClickListener { if (isCurrent(token)) finishSuccess(null) } }
        val capture = Button(activity).apply { text = "拍照"; isEnabled = false; setOnClickListener { if (isCurrent(token)) takePicture(token) } }
        captureButton = capture
        actions.addView(capture); actions.addView(cancel)
        root.addView(actions)
        val d = Dialog(activity).apply {
            setContentView(root); window?.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
            setOnCancelListener { if (token == generation) finishSuccess(null) }
            setOnDismissListener { if (token == generation && busy) finishSuccess(null) }
        }
        dialog = d
        d.show()
        d.window?.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
        d.window?.setLayout(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        main.postDelayed(watchdog, WATCHDOG_MS)
        preview.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
            override fun onSurfaceTextureAvailable(st: SurfaceTexture, w: Int, h: Int) { if (isCurrent(token)) openCamera(token, st, preview, capture) }
            override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, w: Int, h: Int) {
                previewSize?.let { updatePreviewTransform(preview, it) }
            }
            override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean { if (token == generation && busy) finishError("POCKET_CAMERA_INACTIVE"); return true }
            override fun onSurfaceTextureUpdated(st: SurfaceTexture) {
                if (isCurrent(token)) {
                    previewFrameVisible = true
                    updateShutter()
                }
            }
        }
    }

    private var previewSize: Size? = null
    private var sensorOrientation: Int = 0

    private fun openCamera(token: Int, st: SurfaceTexture, view: TextureView, captureButton: Button) {
        try {
            val cm = activity.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val id = cm.cameraIdList.firstOrNull { cm.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK }
                ?: return finishError("POCKET_CAMERA_UNAVAILABLE")
            val chars = cm.getCameraCharacteristics(id)
            sensorOrientation = chars.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: return finishError("POCKET_CAMERA_UNAVAILABLE")
            val map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) ?: return finishError("POCKET_CAMERA_UNAVAILABLE")
            val jpegs = map.getOutputSizes(android.graphics.ImageFormat.JPEG).orEmpty().filter { pixels(it) <= MAX_PIXELS }
            val previews = map.getOutputSizes(SurfaceTexture::class.java).orEmpty()
            val pair = jpegs.sortedByDescending { pixels(it) }.asSequence().mapNotNull { jpeg ->
                previews.filter { pixels(it) <= MAX_PIXELS && it.width.toLong() * jpeg.height == it.height.toLong() * jpeg.width }
                    .maxByOrNull { pixels(it) }?.let { it to jpeg }
            }.firstOrNull() ?: return finishError("POCKET_CAMERA_UNAVAILABLE")
            previewSize = pair.first
            updatePreviewTransform(view, pair.first)
            st.setDefaultBufferSize(pair.first.width, pair.first.height)
            previewSurface = Surface(st)
            val ir = ImageReader.newInstance(pair.second.width, pair.second.height, android.graphics.ImageFormat.JPEG, 2)
            reader = ir
            ir.setOnImageAvailableListener({ r -> onImage(token, r) }, main)
            cm.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(camera: CameraDevice) {
                    if (!isCurrent(token)) { camera.close(); return }
                    device = camera
                    val ps = previewSurface ?: return finishError("POCKET_CAMERA_UNAVAILABLE")
                    try { camera.createCaptureSession(listOf(ps, ir.surface), object : CameraCaptureSession.StateCallback() {
                        override fun onConfigured(s: CameraCaptureSession) {
                            if (!isCurrent(token) || device !== camera) { s.close(); return }
                            session = s
                            try {
                            val req = camera.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply { addTarget(ps); set(CaptureRequest.CONTROL_MODE, CameraMetadata.CONTROL_MODE_AUTO) }.build()
                            s.setRepeatingRequest(req, object : CameraCaptureSession.CaptureCallback() {
                                override fun onCaptureStarted(session: CameraCaptureSession, request: CaptureRequest, timestamp: Long, frameNumber: Long) {
                                    if (isCurrent(token) && !stillCapturePending) previewStarted = true
                                }
                                override fun onCaptureCompleted(session: CameraCaptureSession, request: CaptureRequest, result: TotalCaptureResult) {
                                    if (isCurrent(token) && previewStarted && !stillCapturePending) {
                                        previewReady = true
                                        updateShutter()
                                    }
                                }
                            }, main)
                            } catch (_: Exception) { if (isCurrent(token)) finishError("POCKET_CAMERA_UNAVAILABLE") }
                        }
                        override fun onConfigureFailed(s: CameraCaptureSession) {
                            s.close()
                            if (isCurrent(token)) finishError("POCKET_CAMERA_UNAVAILABLE")
                        }
                    }, main) } catch (_: Exception) { if (isCurrent(token)) finishError("POCKET_CAMERA_UNAVAILABLE") }
                }
                override fun onDisconnected(camera: CameraDevice) { camera.close(); if (isCurrent(token)) finishError("POCKET_CAMERA_UNAVAILABLE") }
                override fun onError(camera: CameraDevice, error: Int) { camera.close(); if (isCurrent(token)) finishError("POCKET_CAMERA_UNAVAILABLE") }
            }, main)
        } catch (_: Exception) { finishError("POCKET_CAMERA_UNAVAILABLE") }
    }

    private fun rotation(view: TextureView): Int {
        val displayDegrees = when (view.display?.rotation) {
            Surface.ROTATION_90 -> 90
            Surface.ROTATION_180 -> 180
            Surface.ROTATION_270 -> 270
            else -> 0
        }
        return ((sensorOrientation - displayDegrees) + 360) % 360
    }

    private fun updateShutter() {
        captureButton?.isEnabled = previewReady && previewFrameVisible && !stillCapturePending
    }

    private fun updatePreviewTransform(view: TextureView, size: Size) {
        val w = view.width.toFloat()
        val h = view.height.toFloat()
        if (w <= 0 || h <= 0) return
        val angle = rotation(view)
        val swapped = angle % 180 == 90
        val sw = size.width.toFloat()
        val sh = size.height.toFloat()
        val scale = minOf(w / (if (swapped) sh else sw), h / (if (swapped) sw else sh))
        val matrix = android.graphics.Matrix()
        matrix.setScale(sw * scale / w, sh * scale / h, w / 2f, h / 2f)
        matrix.postRotate(angle.toFloat(), w / 2f, h / 2f)
        view.setTransform(matrix)
    }

    private fun takePicture(token: Int) {
        if (!isCurrent(token) || !previewReady || !previewFrameVisible || stillCapturePending ||
            dialog?.window?.decorView?.hasWindowFocus() != true ||
            activity.checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) return
        val cam = device ?: return
        val s = session ?: return
        val out = reader ?: return
        try {
            // Isolate this shutter from any queued preview/stale reader buffer.
            stillCapturePending = true
            captureButton?.isEnabled = false
            imageBytes?.fill(0)
            imageBytes = null
            imageTimestamp = null
            captureSensorTimestamp = null
            val request = cam.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE).apply {
                addTarget(out.surface)
                set(CaptureRequest.CONTROL_MODE, CameraMetadata.CONTROL_MODE_AUTO)
                texture?.let { set(CaptureRequest.JPEG_ORIENTATION, rotation(it)) }
                set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_OFF)
            }.build()
            s.stopRepeating()
            s.capture(request, object : CameraCaptureSession.CaptureCallback() {
                override fun onCaptureCompleted(session: CameraCaptureSession, request: CaptureRequest, captureResult: TotalCaptureResult) {
                    if (!isCurrent(token) || !stillCapturePending || this@PerlicaPocketCamera.session !== session) return
                    captureSensorTimestamp = captureResult.get(CaptureResult.SENSOR_TIMESTAMP) ?: return finishError("POCKET_CAMERA_CAPTURE_FAILED")
                    imageBytes?.takeIf { imageTimestamp == captureSensorTimestamp }?.let { bytes ->
                        if (bytes.isEmpty() || bytes.size > MAX_JPEG_BYTES) finishError("POCKET_CAMERA_TOO_LARGE")
                        else finishSuccess(bytes)
                    }
                }
                override fun onCaptureFailed(session: CameraCaptureSession, request: CaptureRequest, failure: CaptureFailure) {
                    if (isCurrent(token)) finishError("POCKET_CAMERA_CAPTURE_FAILED")
                }
            }, main)
        } catch (_: Exception) { finishError("POCKET_CAMERA_CAPTURE_FAILED") }
    }

    private fun onImage(token: Int, r: ImageReader) {
        if (!isCurrent(token) || reader !== r) return
        val image = try { r.acquireNextImage() } catch (_: Exception) { null } ?: return
        try {
            if (!busy || device == null || !stillCapturePending) return
            val ts = image.timestamp
            val captured = captureSensorTimestamp
            val plane = image.planes.firstOrNull() ?: return
            val buffer: ByteBuffer = plane.buffer
            if (buffer.remaining() !in 1..MAX_JPEG_BYTES) return finishError("POCKET_CAMERA_TOO_LARGE")
            // A valid still image may arrive before captureCompleted. Hold one
            // bounded frame until both callbacks identify the same timestamp.
            val data = ByteArray(buffer.remaining()); buffer.get(data)
            if (captured == null) {
                imageBytes?.fill(0)
                imageBytes = data
                imageTimestamp = ts
                return
            }
            if (ts != captured) {
                data.fill(0)
                return
            }
            imageBytes?.fill(0); imageBytes = data
            imageTimestamp = ts
            stillCapturePending = false
            // Close the Image before closing the reader/session below.
            main.post { if (isCurrent(token)) finishSuccess(data) }
        } finally { image.close() }
    }

    private fun finishSuccess(value: ByteArray?) {
        if (!busy) return
        val safe = if (value != null && value.size in 1..MAX_JPEG_BYTES) value.copyOf() else null
        finish(safe, null)
    }
    private fun finishError(code: String) { if (busy) finish(null, code) }
    private fun finish(value: ByteArray?, error: String?) {
        if (!busy) return
        busy = false; generation++; main.removeCallbacks(watchdog)
        val reply = result; result = null
        releaseCamera()
        try {
            if (error == null) reply?.success(value) else reply?.error(error, "Camera operation unavailable", null)
        } finally { value?.fill(0) }
    }
    private fun releaseCamera() {
        try { session?.close() } catch (_: Exception) {}; session = null
        try { device?.close() } catch (_: Exception) {}; device = null
        try { reader?.close() } catch (_: Exception) {}; reader = null
        try { previewSurface?.release() } catch (_: Exception) {}; previewSurface = null
        imageBytes?.fill(0); imageBytes = null; captureSensorTimestamp = null; imageTimestamp = null
        previewReady = false; previewStarted = false; previewFrameVisible = false; captureButton = null
        stillCapturePending = false
        val d = dialog; dialog = null
        if (d?.isShowing == true) try { d.dismiss() } catch (_: Exception) {}
        texture = null
        previewSize = null
    }
    private fun isCurrent(token: Int) = token == generation && busy && resumed && !closed && dialog?.isShowing == true
    private fun pixels(size: Size) = size.width.toLong() * size.height.toLong()
    private fun onMain(block: () -> Unit) { if (Looper.myLooper() == Looper.getMainLooper()) block() else main.post(block) }
}
