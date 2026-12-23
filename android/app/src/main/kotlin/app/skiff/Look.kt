package app.skiff

import android.content.Context
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import kotlin.math.PI
import kotlin.math.sin

val SAIL = Color(0xFFFFFBF2)
val HULL = Color(0xFFF0592B)
val INK = Color(0xFF0A2A3B)
val DOCK = Color(0xFF0C1E2A)
val DOCK_KEY = Color(0xFF1F3C4D)
val DOCK_EDGE = Color(0xFF06121A)
val DOCK_TEXT = Color(0xFFDCE8ED)
val DOCK_QUIET = Color(0xFF93AEBB)
val TERMINAL = Color(0xFF081722) // also in terminal.html
val FRESH = Color(0xFF62D29A)
val STALE = Color(0xFFFFB63D)

private class Water(val sky: Color, val text: Color, val warning: Color, val far: Color, val middle: Color, val near: Color)
private val DAY = Water(Color(0xFFCBE4EC), INK, Color(0xFF9E2A0A), Color(0xFF6BB0C7), Color(0xFF2A7A9E), Color(0xFF0B4F74))
private val NIGHT = Water(Color(0xFF0B1C29), Color(0xFFE3EEF2), Color(0xFFFFB59C), Color(0xFF1F4D64), Color(0xFF173D51), Color(0xFF0E2A3A))

@OptIn(ExperimentalTextApi::class)
private val JOST = FontFamily(listOf(400, 500, 600).map { Font(R.font.jost, FontWeight(it), variationSettings = FontVariation.Settings(FontVariation.weight(it))) })

/** A phone on its side, where height is scarce and buttons go next to each other. */
@Composable
fun isShort() = LocalConfiguration.current.screenHeightDp < 480

/** What to call this device in a sentence. */
val Context.here get() = if (resources.configuration.smallestScreenWidthDp < 600) "phone" else "tablet"

@Composable
fun SkiffTheme(content: @Composable () -> Unit) = MaterialTheme(
    darkColorScheme(
        primary = SAIL, onPrimary = INK, surface = DOCK, onSurface = DOCK_TEXT, onSurfaceVariant = DOCK_QUIET, outline = DOCK_QUIET, error = Color(0xFFFFB59C),
        surfaceContainerLow = DOCK, surfaceContainer = DOCK_KEY, surfaceContainerHigh = DOCK_KEY, surfaceContainerHighest = DOCK_KEY,
    ),
    typography = Typography(
        headlineLarge = TextStyle(fontFamily = JOST, fontWeight = FontWeight(600), fontSize = 40.sp, lineHeight = 42.sp, letterSpacing = (-0.02).em),
        bodyLarge = TextStyle(fontFamily = JOST, fontWeight = FontWeight(400), fontSize = 18.sp, lineHeight = 25.sp),
        bodyMedium = TextStyle(fontFamily = JOST, fontWeight = FontWeight(400), fontSize = 16.sp, lineHeight = 22.sp),
        titleMedium = TextStyle(fontFamily = JOST, fontWeight = FontWeight(600), fontSize = 18.sp),
        labelLarge = TextStyle(fontFamily = JOST, fontWeight = FontWeight(500), fontSize = 16.sp),
        labelMedium = TextStyle(fontFamily = JOST, fontWeight = FontWeight(500), fontSize = 13.sp),
        labelSmall = TextStyle(fontFamily = JOST, fontWeight = FontWeight(400), fontSize = 13.sp, fontFeatureSettings = "tnum"), // digits stay put as they change
    ),
    content = content,
)

/** What the boat is doing, which tells how the connection is doing. */
enum class Boat { Moored, Sailing, Anchored }

/** A boat on the sea. Text goes in the sky, buttons go in the water, and the boat takes the room that is left. */
@Composable
fun Sea(title: String, body: String?, boat: Boat, modifier: Modifier = Modifier, warning: String? = null, content: @Composable ColumnScope.() -> Unit = {}, controls: @Composable () -> Unit) {
    val water = if (isSystemInDarkTheme()) NIGHT else DAY
    val tide by rememberInfiniteTransition().animateFloat(0f, 1f, infiniteRepeatable(tween(if (boat == Boat.Sailing) 3000 else 9000, easing = LinearEasing)))
    var textEnd by remember { mutableFloatStateOf(0f) }
    var shore by remember { mutableFloatStateOf(0f) } // where the buttons start
    val wave = remember { Path() }
    Column(
        modifier.fillMaxSize().drawBehind {
            val isWide = size.width > size.height
            val surface = shore - (if (isWide) 20 else 74).dp.toPx()
            drawRect(water.sky)
            band(wave, water.far, surface, 5.dp.toPx(), size.width / 2, tide)
            val top = if (isWide) 32.dp.toPx() else textEnd + 28.dp.toPx()
            val keel = surface + 42.dp.toPx()
            val side = minOf(keel - top, size.width * (if (isWide) 0.42f else 0.94f))
            if (side > 48.dp.toPx()) boat(boat, side, Offset(size.width * (if (isWide) 0.74f else 0.5f), keel), tide)
            band(wave, water.middle, surface + 20.dp.toPx(), 6.dp.toPx(), size.width / 1.5f, 1 - tide)
            band(wave, water.near, surface + 44.dp.toPx(), 7.dp.toPx(), size.width, tide)
        }.safeDrawingPadding().padding(horizontal = 28.dp, vertical = if (isShort()) 8.dp else 24.dp),
    ) {
        // A tall screen has its boat in the middle, a wide one keeps everything else to the left of it.
        val side = LocalConfiguration.current.let { if (it.screenWidthDp > it.screenHeightDp) Alignment.Start else Alignment.CenterHorizontally }
        Column(Modifier.weight(1f).align(side).widthIn(max = 420.dp).fillMaxWidth().verticalScroll(rememberScrollState())) {
            Column(Modifier.onPlaced { textEnd = it.positionInRoot().y + it.size.height }, Arrangement.spacedBy(10.dp)) {
                Text(title, Modifier.semantics { heading() }, color = water.text, style = MaterialTheme.typography.headlineLarge)
                body?.let { Text(it, color = water.text, style = MaterialTheme.typography.bodyLarge) }
                warning?.let { Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, color = water.warning, style = MaterialTheme.typography.bodyLarge) }
                content()
            }
        }
        FlowRow(
            Modifier.align(side).widthIn(max = 420.dp).padding(top = 12.dp).onPlaced { shore = it.positionInRoot().y },
            Arrangement.spacedBy(8.dp, if (isShort()) side else Alignment.CenterHorizontally), Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
        ) { controls() }
    }
}

/** Water from [y] down, with a wavy top that moves by whole waves so that it repeats without a jump. */
private fun DrawScope.band(path: Path, color: Color, y: Float, height: Float, length: Float, tide: Float) {
    val half = length / 2
    path.rewind()
    path.moveTo((tide - 1) * length, y - height)
    repeat((size.width / half).toInt() + 3) {
        val drop = if (it % 2 == 0) height * 2 else -height * 2
        path.relativeCubicTo(half * 0.364f, 0f, half * 0.636f, drop, half, drop)
    }
    path.lineTo(size.width * 2 + length, size.height); path.lineTo((tide - 1) * length, size.height); path.close()
    drawPath(path, color)
}

private fun DrawScope.boat(boat: Boat, side: Float, keel: Offset, tide: Float) {
    val swing = sin(tide * 2 * PI).toFloat()
    val lean = if (boat == Boat.Sailing) 5f else 0f
    val rise = swing * 3.dp.toPx()
    withTransform({
        translate(keel.x - side / 2, keel.y - side + rise)
        rotate(lean + swing * 2f, Offset(side / 2, side))
        scale(side / 100, side / 100, Offset.Zero)
    }) {
        if (boat != Boat.Anchored) { drawPath(JIB, SAIL); drawPath(MAIN, SAIL); drawPath(COMMAND, HULL, style = Stroke(1.6f)) }
        drawRect(if (boat == Boat.Anchored) SAIL else HULL, Offset(49f, 4f), Size(1.8f, 74f))
        drawPath(BODY, HULL)
        drawRect(SAIL, Offset(13.6f, 79f), Size(72.8f, 2.6f))
    }
}

// The boat in a 100 by 100 square. icon.xml and mac/icon.svg use the same shapes.
private fun shape(data: String) = PathParser().parsePathString(data).toPath()
private val MAIN = shape("M53,7 C65,26 75,46 79,68 L53,68 Z")
private val JIB = shape("M46.5,16 C41,36 32,54 20,68 L46.5,68 Z")
private val BODY = shape("M11,75 L89,75 C86,88 79,95 68,95 L32,95 C21,95 14,88 11,75 Z")
private val COMMAND = shape("M58.5,50 L65.5,50 L65.5,57 L58.5,57 Z M58.5,50 L56.6,50 A1.9,1.9 0 1 1 58.5,48.1 Z M65.5,50 L65.5,48.1 A1.9,1.9 0 1 1 67.4,50 Z M65.5,57 L67.4,57 A1.9,1.9 0 1 1 65.5,58.9 Z M58.5,57 L58.5,58.9 A1.9,1.9 0 1 1 56.6,57 Z")

@Composable
fun SailButton(text: String, enabled: Boolean = true, onClick: () -> Unit) = Button(
    onClick, if (isShort()) Modifier.widthIn(min = 180.dp) else Modifier.fillMaxWidth(), enabled, RoundedCornerShape(16.dp),
    ButtonDefaults.buttonColors(disabledContainerColor = SAIL.copy(alpha = 0.25f), disabledContentColor = SAIL.copy(alpha = 0.7f)),
    contentPadding = PaddingValues(horizontal = 24.dp, vertical = 17.dp),
) { Text(text, style = MaterialTheme.typography.titleMedium) }

/** A sheet that lies in the sky, for lists. */
@Composable
fun Paper(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) = if (isSystemInDarkTheme()) Sheet(DOCK_KEY, DOCK_TEXT, modifier, content) else Sheet(SAIL, INK, modifier, content)

@Composable
private fun Sheet(color: Color, text: Color, modifier: Modifier, content: @Composable ColumnScope.() -> Unit) =
    Surface(modifier.fillMaxWidth(), RoundedCornerShape(20.dp), color, text) { Column(content = content) }

@Composable
fun Dot(color: Color) = Box(Modifier.size(7.dp).background(color, CircleShape))

@Composable
fun QuietButton(text: String, onClick: () -> Unit) = TextButton(onClick) { Text(text, color = SAIL) }
