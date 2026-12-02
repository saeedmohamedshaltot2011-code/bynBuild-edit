package REPLACED_BY_WORKFLOW

import android.content.ContentValues
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.text.SpannableString
import android.text.Spanned
import android.text.style.AbsoluteSizeSpan
import android.text.style.ForegroundColorSpan
import android.text.style.StyleSpan
import androidx.annotation.OptIn
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.ChannelMixingAudioProcessor
import androidx.media3.common.audio.ChannelMixingMatrix
import androidx.media3.common.audio.SonicAudioProcessor
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.Brightness
import androidx.media3.effect.Contrast
import androidx.media3.effect.HslAdjustment
import androidx.media3.effect.OverlayEffect
import androidx.media3.effect.OverlaySettings
import androidx.media3.effect.Presentation
import androidx.media3.effect.RgbAdjustment
import androidx.media3.effect.ScaleAndRotateTransformation
import androidx.media3.effect.SpeedChangeEffect
import androidx.media3.effect.TextOverlay
import androidx.media3.effect.TextureOverlay
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import com.google.common.collect.ImmutableList
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.math.abs

@OptIn(UnstableApi::class)
class MainActivity : FlutterActivity() {
    private lateinit var ch: MethodChannel
    private var transformer: Transformer? = null
    private var pending: MethodChannel.Result? = null
    private var done = false
    private val handler = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "montage/native")
        ch.setMethodCallHandler { call, res ->
            when (call.method) {
                "export" -> try {
                    export(call.arguments as Map<*, *>, res)
                } catch (e: Exception) {
                    done = true
                    res.error("EXPORT", e.message ?: e.toString(), null)
                }
                "cancel" -> {
                    done = true
                    transformer?.cancel()
                    pending?.error("CANCEL", "cancelled", null)
                    pending = null
                    res.success(null)
                }
                else -> res.notImplemented()
            }
        }
    }

    private fun num(m: Map<*, *>, k: String) = (m[k] as Number)

    private fun export(a: Map<*, *>, res: MethodChannel.Result) {
        val w = num(a, "w").toInt()
        val h = num(a, "h").toInt()
        val items = ArrayList<EditedMediaItem>()
        var totalMs = 0L

        for (cm in a["clips"] as List<*>) {
            val m = cm as Map<*, *>
            val uri = Uri.fromFile(File(m["path"] as String))
            val image = m["image"] as Boolean
            val s = num(m, "start").toLong()
            val e = num(m, "end").toLong()
            val speed = num(m, "speed").toFloat()
            val vol = num(m, "volume").toFloat()
            val rot = num(m, "rot").toInt()
            val fx = (m["fx"] as List<*>).map { (it as Number).toFloat() }

            val mi = if (image) {
                MediaItem.Builder().setUri(uri).setImageDurationMs(e - s).build()
            } else {
                MediaItem.Builder().setUri(uri).setClippingConfiguration(
                    MediaItem.ClippingConfiguration.Builder()
                        .setStartPositionMs(s).setEndPositionMs(e).build()
                ).build()
            }

            val v = ArrayList<Effect>()
            val au = ArrayList<AudioProcessor>()
            if (!image && abs(speed - 1f) > 0.001f) {
                v.add(SpeedChangeEffect(speed))
                val so = SonicAudioProcessor()
                so.setSpeed(speed)
                au.add(so)
            }
            if (!image && vol < 0.999f) {
                val cmx = ChannelMixingAudioProcessor()
                for (n in 1..2) cmx.putChannelMixingMatrix(ChannelMixingMatrix.create(n, n).scaleBy(vol))
                au.add(cmx)
            }
            if (rot % 360 != 0) {
                v.add(ScaleAndRotateTransformation.Builder().setRotationDegrees(-rot.toFloat()).build())
            }
            if (abs(fx[0]) > 0.001f) v.add(Brightness(fx[0]))
            if (abs(fx[1]) > 0.001f) v.add(Contrast(fx[1]))
            if (abs(fx[2]) > 0.001f) v.add(HslAdjustment.Builder().adjustSaturation(fx[2] * 100f).build())
            if (fx[3] != 1f || fx[4] != 1f || fx[5] != 1f) {
                v.add(RgbAdjustment.Builder().setRedScale(fx[3]).setGreenScale(fx[4]).setBlueScale(fx[5]).build())
            }
            v.add(Presentation.createForWidthAndHeight(w, h, Presentation.LAYOUT_SCALE_TO_FIT))

            val ov = ArrayList<TextureOverlay>()
            for (tm in m["texts"] as List<*>) {
                val t = tm as Map<*, *>
                val text = t["text"] as String
                if (text.isEmpty()) continue
                val sp = SpannableString(text)
                val px = (num(t, "size").toFloat() * w).toInt().coerceAtLeast(8)
                sp.setSpan(AbsoluteSizeSpan(px), 0, text.length, Spanned.SPAN_INCLUSIVE_INCLUSIVE)
                sp.setSpan(ForegroundColorSpan(num(t, "color").toLong().toInt()), 0, text.length, Spanned.SPAN_INCLUSIVE_INCLUSIVE)
                sp.setSpan(StyleSpan(Typeface.BOLD), 0, text.length, Spanned.SPAN_INCLUSIVE_INCLUSIVE)
                val st = OverlaySettings.Builder()
                    .setOverlayFrameAnchor(0f, 0f)
                    .setBackgroundFrameAnchor(num(t, "x").toFloat(), -num(t, "y").toFloat())
                    .build()
                ov.add(TextOverlay.createStaticTextOverlay(sp, st))
            }
            if (ov.isNotEmpty()) v.add(OverlayEffect(ImmutableList.copyOf(ov)))

            val b = EditedMediaItem.Builder(mi).setEffects(Effects(au, v))
            if (image) b.setFrameRate(30)
            items.add(b.build())
            totalMs += ((e - s) / (if (image) 1f else speed)).toLong()
        }

        val seqs = ArrayList<EditedMediaItemSequence>()
        seqs.add(EditedMediaItemSequence(items))

        val mus = a["music"] as Map<*, *>?
        if (mus != null) {
            val mv = num(mus, "volume").toFloat()
            val endMs = minOf(totalMs, num(mus, "dur").toLong())
            val cc = MediaItem.ClippingConfiguration.Builder()
                .setStartPositionMs(0).setEndPositionMs(endMs).build()
            val mi = MediaItem.Builder().setUri(Uri.fromFile(File(mus["path"] as String)))
                .setClippingConfiguration(cc).build()
            val au = ArrayList<AudioProcessor>()
            if (mv < 0.999f) {
                val cmx = ChannelMixingAudioProcessor()
                for (n in 1..2) cmx.putChannelMixingMatrix(ChannelMixingMatrix.create(n, n).scaleBy(mv))
                au.add(cmx)
            }
            val me = EditedMediaItem.Builder(mi).setEffects(Effects(au, ArrayList<Effect>())).build()
            seqs.add(EditedMediaItemSequence(listOf(me)))
        }

        val composition = Composition.Builder(seqs).build()
        val out = File(cacheDir, "export_${System.currentTimeMillis()}.mp4")
        pending = res
        done = false

        val tr = Transformer.Builder(this)
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    done = true
                    Thread {
                        try {
                            val loc = save(out)
                            runOnUiThread { pending?.success(loc); pending = null }
                        } catch (ex: Exception) {
                            runOnUiThread { pending?.error("SAVE", ex.message ?: "save failed", null); pending = null }
                        } finally {
                            out.delete()
                        }
                    }.start()
                }

                override fun onError(
                    composition: Composition,
                    exportResult: ExportResult,
                    exportException: ExportException
                ) {
                    done = true
                    out.delete()
                    pending?.error("EXPORT", exportException.message ?: "export failed", null)
                    pending = null
                }
            })
            .build()
        transformer = tr
        tr.start(composition, out.absolutePath)

        val ph = ProgressHolder()
        handler.post(object : Runnable {
            override fun run() {
                if (done) return
                val t = transformer ?: return
                if (t.getProgress(ph) == Transformer.PROGRESS_STATE_AVAILABLE) {
                    ch.invokeMethod("progress", ph.progress)
                }
                handler.postDelayed(this, 400)
            }
        })
    }

    private fun save(f: File): String {
        val name = "Montage_${System.currentTimeMillis()}.mp4"
        if (Build.VERSION.SDK_INT >= 29) {
            val cv = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, "video/mp4")
                put(MediaStore.MediaColumns.RELATIVE_PATH, "Movies/Montage")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, cv)
                ?: throw Exception("cannot create file")
            contentResolver.openOutputStream(uri)!!.use { o -> f.inputStream().use { it.copyTo(o) } }
            cv.clear()
            cv.put(MediaStore.MediaColumns.IS_PENDING, 0)
            contentResolver.update(uri, cv, null, null)
            return "Movies/Montage/$name"
        }
        val dir = File(getExternalFilesDir(Environment.DIRECTORY_MOVIES), "Montage")
        dir.mkdirs()
        val dst = File(dir, name)
        f.copyTo(dst, true)
        return dst.absolutePath
    }
}
