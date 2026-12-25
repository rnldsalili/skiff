package app.skiff

import android.graphics.Bitmap
import android.view.View
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.SnapshotStateList
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlin.random.Random

/** The picture here is only for drawing on. The Mac keeps its own of the same moment, which has every pixel, and gets just the lines. */
class Showing(val picture: Bitmap?, target: Int?, val id: Int = Random.nextInt(1, Int.MAX_VALUE)) {
    /** In ten-thousandths of the picture. */
    val strokes = mutableStateListOf<SnapshotStateList<Pair<Int, Int>>>()
    var text by mutableStateOf("")
    var target by mutableStateOf(target)
    var andReturn = false
    var isSending by mutableStateOf(false)

    /** [x] and [y] go from 0 to 1. The Mac refuses more than 20,000 points and 1000 lines. */
    fun draw(x: Float, y: Float, isStart: Boolean) {
        val point = (x * WHOLE).roundToInt().coerceIn(0, WHOLE) to (y * WHOLE).roundToInt().coerceIn(0, WHOLE)
        if (isStart && strokes.size < 500) strokes.add(mutableStateListOf(point)) else if (isStart || strokes.isEmpty() || strokes.sumOf { it.size } >= 15_000) return
        val (lastX, lastY) = strokes.last().last()
        if (abs(point.first - lastX) + abs(point.second - lastY) >= STEP) strokes.last().add(point)
    }

    fun lines() = strokes.map { stroke -> stroke.joinToString(" ") { (x, y) -> "$x,$y" } }

    companion object {
        const val WHOLE = 10_000
        private const val STEP = 25
    }
}

/** The one to suggest: the terminal used last if a program runs there, or else one where something does. */
fun likelyAgent(shells: List<Shell>, last: Int?) = (shells.find { it.number == last && it.command != null } ?: shells.find { it.command != null } ?: shells.find { it.number == last } ?: shells.firstOrNull())?.number

@Composable
fun ShowToAgent(session: Session, showing: Showing) {
    val config = LocalConfiguration.current
    val seen = LocalContext.current.getSharedPreferences("hints", 0)
    val isNew = remember { !seen.contains("agent") }
    BackHandler { session.stopShowing() }
    DisposableEffect(Unit) {
        session.screen.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        onDispose { session.screen.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_AUTO }
    }
    val target = session.shells.find { it.number == showing.target }
    val send = { andReturn: Boolean -> if (target != null && !showing.isSending) { seen.edit().putBoolean("agent", true).apply(); session.sendShown(andReturn) } }
    val controls = @Composable {
        session.note?.let { Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, STALE, style = MaterialTheme.typography.bodyMedium) }
        Row(Modifier.horizontalScroll(rememberScrollState()).selectableGroup(), Arrangement.spacedBy(6.dp)) {
            for (shell in session.shells) {
                val isChosen = shell == target
                Box(
                    Modifier.clip(RoundedCornerShape(12.dp)).background(if (isChosen) SAIL else DOCK_KEY).selectable(isChosen, role = Role.RadioButton) { showing.target = shell.number }.heightIn(min = 48.dp).padding(horizontal = 14.dp),
                    Alignment.Center,
                ) { Text(shell.name, Modifier.widthIn(max = 200.dp), if (isChosen) INK else DOCK_TEXT, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelMedium) }
            }
        }
        MessageField(showing.text, "What should the agent know?", if (isShort()) 2 else 4, { send(true) }, Modifier.fillMaxWidth()) { showing.text = it }
        if (isNew) Text("An agent passes the picture on to the company behind it.", color = DOCK_QUIET, style = MaterialTheme.typography.labelSmall)
        Row(Modifier.fillMaxWidth(), Arrangement.End) { SendButtons(target != null && !showing.isSending, send) }
    }
    val top = @Composable {
        Row(verticalAlignment = Alignment.CenterVertically) {
            IconButton(session::stopShowing) { Icon(painterResource(R.drawable.close), "Close without sending", tint = DOCK_TEXT) }
            Text("Show to an agent", Modifier.weight(1f).semantics { heading() }, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleMedium)
            TextButton({ showing.strokes.removeAt(showing.strokes.lastIndex) }, enabled = showing.strokes.isNotEmpty() && !showing.isSending) { Text("Undo") }
        }
    }
    Surface(Modifier.fillMaxSize(), color = DOCK) {
        val inside = Modifier.windowInsetsPadding(WindowInsets.safeDrawing).padding(8.dp)
        if (config.screenWidthDp > config.screenHeightDp) Row(inside, Arrangement.spacedBy(12.dp)) {
            Drawing(showing, Modifier.weight(1f).fillMaxHeight())
            Column(Modifier.width(320.dp).verticalScroll(rememberScrollState()), Arrangement.spacedBy(8.dp)) { top(); controls() }
        } else Column(inside, Arrangement.spacedBy(8.dp)) {
            top()
            Drawing(showing, Modifier.weight(1f).fillMaxWidth())
            controls()
        }
    }
}

@Composable
private fun Drawing(showing: Showing, modifier: Modifier) = Box(modifier, Alignment.Center) {
    val picture = showing.picture ?: return@Box
    val image = remember(picture) { picture.asImageBitmap() }
    Canvas(
        Modifier.aspectRatio(picture.width.toFloat() / picture.height).semantics { contentDescription = "Picture of the Mac's screen. Draw on it with one finger." }.pointerInput(showing) {
            awaitEachGesture {
                val first = awaitFirstDown()
                if (showing.isSending) return@awaitEachGesture
                showing.draw(first.position.x / size.width, first.position.y / size.height, isStart = true)
                do {
                    val change = awaitPointerEvent().changes.find { it.id == first.id } ?: break
                    for (old in change.historical) showing.draw(old.position.x / size.width, old.position.y / size.height, isStart = false)
                    showing.draw(change.position.x / size.width, change.position.y / size.height, isStart = false)
                    change.consume()
                } while (change.pressed)
            }
        },
    ) {
        drawImage(image, dstSize = IntSize(size.width.roundToInt(), size.height.roundToInt()))
        for (stroke in showing.strokes) line(stroke)
    }
}

/** Stills.swift draws the same lines into the Mac's picture. */
private fun DrawScope.line(stroke: List<Pair<Int, Int>>) {
    val points = stroke.map { (x, y) -> Offset(x * size.width / Showing.WHOLE, y * size.height / Showing.WHOLE) }
    val path = Path().apply { moveTo(points[0].x, points[0].y); (if (points.size == 1) points else points.drop(1)).forEach { lineTo(it.x, it.y) } }
    val thick = maxOf(3f, maxOf(size.width, size.height) * 0.005f)
    for ((color, width) in listOf(SAIL to thick * 1.8f, HULL to thick)) drawPath(path, color, style = Stroke(width, cap = StrokeCap.Round, join = StrokeJoin.Round))
}
