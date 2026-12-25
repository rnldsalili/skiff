package app.skiff

import android.Manifest
import android.annotation.SuppressLint
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG
import android.hardware.biometrics.BiometricManager.Authenticators.DEVICE_CREDENTIAL
import android.hardware.biometrics.BiometricPrompt
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.UserNotAuthenticatedException
import android.util.Log
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import java.security.PrivateKey
import java.util.Base64

class MainActivity : ComponentActivity(), Fleet.Listener, Actions {
    private val vault by lazy { Vault(this) }
    private val me by lazy { Membership(this) }
    private val rescue by lazy { Rescue(this) }
    private val updates by lazy { Updates(applicationContext) { note = it } }
    private val main = Handler(Looper.getMainLooper())
    private var fleet by mutableStateOf<Fleet?>(null)
    private var session by mutableStateOf<Session?>(null)
    private var note by mutableStateOf<String?>(null)
    private var isPairing by mutableStateOf(false)
    private var typed by mutableStateOf<String?>(null)
    private var isSigningIn by mutableStateOf(false)
    private var shared by mutableStateOf<Shared?>(null)
    private var approved by mutableStateOf<String?>(null)
    private var resume: String? = null
    private var paired: String? = null
    private var isUnlocking = false
    private var isStarted = false
    private var isAway by mutableStateOf(false) // the session goes on, but nobody may see or use it before Skiff knows who came back
    private var errand by mutableStateOf<Errand?>(null)
    private var locked by mutableStateOf<Device?>(null)
    private var alerted: AlertPlace? = null // where the tapped alert came from
    private val isPublished = BuildConfig.SERVER.isNotEmpty()
    private val files = registerForActivityResult(ActivityResultContracts.GetMultipleContents()) { if (it.isNotEmpty()) deliver(Shared(it, null, isAgreed = true)) }
    private val mayNotify = registerForActivityResult(ActivityResultContracts.RequestPermission()) { isAllowed -> if (isAllowed) toggleAlerts() else session?.note = NO_ALERTS }
    private val mayStay = registerForActivityResult(ActivityResultContracts.RequestPermission()) { isAllowed -> if (!isAllowed) session?.note = NO_NOTICE }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        matchBars()
        volumeControlStream = AudioManager.STREAM_MUSIC
        keepOthersOut()
        if (me.isMember) fleet = Fleet(me, this)
        val isOld = intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0 // the list of recent apps hands over again what was shared long ago
        if (state == null && !isOld) arrived(intent)
        setContent { SkiffTheme { Screen() } }
    }

    /** Another app could cover a button with something harmless, and the list of recent apps would show the Mac's screen. */
    private fun keepOthersOut() {
        if (Build.VERSION.SDK_INT >= 31) window.setHideOverlayWindows(true)
        if (Build.VERSION.SDK_INT >= 33) setRecentsScreenshotEnabled(false)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        arrived(intent)
    }

    private fun arrived(intent: Intent) {
        Alerts.tapped(intent)?.let(::openTerminal) ?: Shared.from(intent)?.let(::deliver)
    }

    private fun openTerminal(place: AlertPlace) {
        if (session?.mac?.id == place.mac) { session?.showTerminal(true, place.terminal); return }
        if (session != null) end()
        resume = null
        alerted = place
        if (fleet?.isOnline == true) onList()
    }

    /** Android 11 can't hide what covers Skiff. */
    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        if (Build.VERSION.SDK_INT >= 31 || event.flags and MotionEvent.FLAG_WINDOW_IS_OBSCURED == 0) return super.dispatchTouchEvent(event)
        if (event.actionMasked == MotionEvent.ACTION_DOWN) Toast.makeText(this, "Another app is covering Skiff. Close it, then tap again.", Toast.LENGTH_LONG).show()
        return true
    }

    /** An attached keyboard types on the Mac, whatever was clicked last, unless something here takes it. */
    @SuppressLint("RestrictedApi") // lint mistakes this public Activity method for an internal one of androidx.core
    override fun dispatchKeyEvent(event: KeyEvent) =
        session?.takeIf { it.status == Link.Status.Connected && !it.isCovered && !isAway }?.typing?.dispatchKeyEvent(event) == true || super.dispatchKeyEvent(event)

    override fun onConfigurationChanged(new: Configuration) {
        super.onConfigurationChanged(new)
        matchBars()
    }

    private val isInFront get() = lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)

    private fun matchBars() = enableEdgeToEdge(navigationBarStyle = SystemBarStyle.dark(Color.TRANSPARENT))

    override fun onStart() {
        super.onStart()
        isStarted = true
        updates.check()
        if (session == null || fleet?.isOnline == false) fleet?.open()
        lookForSignIn()
        if (isAway) comeBack()
        else if (alerted == null) resume?.let { connect(it, take = false); session?.isBack = true }
    }

    override fun onStop() {
        super.onStop()
        isStarted = false
        main.removeCallbacksAndMessages(null)
        isUnlocking = false
        locked = null
        errand?.close(); errand = null
        if (isAway || stay()) return
        val open = session?.mac?.id
        end(isDone = false)
        resume = open
        fleet?.close()
    }

    override fun onDestroy() {
        super.onDestroy()
        if (session != null) end(isDone = false)
    }

    private fun stay(): Boolean {
        val session = session?.takeIf { it.canStay && it.status == Link.Status.Connected } ?: return false
        val minutes = Stay.minutes(this)
        if (isFinishing || !Stay.start(this, session.mac.name, minutes, ::stayed)) return false
        session.leave(minutes * 60)
        isAway = true
        content.visibility = View.INVISIBLE
        return true
    }

    private val content get() = findViewById<View>(android.R.id.content)

    private fun stayed(why: Stay.End) {
        val open = session?.mac?.id
        end(isDone = why == Stay.End.Tapped)
        if (why != Stay.End.Tapped) resume = open
    }

    /** Asks who this is if a new connection would ask too. */
    private fun comeBack() = withKey {
        if (!isStarted) return@withKey // the next start gets here again
        if (!isAway) { (alerted?.mac ?: resume)?.let { mac -> connect(mac, take = false, it) }; return@withKey } // it ended while Skiff was asking
        show()
        session?.comeBack()
        if (shared?.isAgreed == true) sendShared()
    }

    private fun show() {
        isAway = false
        Stay.stop()
        content.visibility = View.VISIBLE
    }

    private fun stayFor(minutes: Int) {
        Stay.setMinutes(this, minutes)
        if (minutes == 0 || Stay.isVisible(this)) return
        if (Stay.mustAsk(this)) mayStay.launch(Manifest.permission.POST_NOTIFICATIONS) else session?.note = NO_NOTICE
    }

    /** An alert that the user taps while Skiff asks who they are decides where this goes. */
    private fun connect(mac: String, take: Boolean, key: PrivateKey? = null) {
        val fleet = fleet ?: return
        val device = fleet.find(mac)?.takeIf { it.id in fleet.trusted } ?: return
        if (alerted?.mac != mac) alerted = null
        if (key == null) return withKey { val place = alerted; connect(place?.mac ?: mac, take && place == null, it) }
        end()
        immersive(true)
        session = Session(this, fleet, device, key, take, ::ended).also { it.note = note; it.onCard = { card -> rescue.keep(device.id, card) } }
        alerted?.let { session?.showTerminal(true, it.terminal) }
        alerted = null
        if (take || shared?.isAgreed == true) sendShared()
    }

    private fun ended(session: Session, why: String) {
        if (session !== this.session) return
        if (why == "lost") {
            if (isAway) { end(isDone = false); resume = session.mac.id }
            return
        }
        val mac = session.mac.name
        val user = fleet?.run { find(find(session.mac.id)?.busy.orEmpty()) }?.takeIf { it.id != me.id }
        end(when (why) {
            "busy" -> "$mac is in use by ${user?.let { "“${it.name}”" } ?: "another device"}. You can take over."
            "taken" -> "Another device is controlling $mac now."
            "off" -> "$mac can't be controlled right now. Turn on “Allow This Mac to Be Controlled” in its Skiff menu."
            "update" -> "$mac has a newer Skiff. Update Skiff on this $here."
            "removed" -> "That Mac is no longer one of your devices. Pair it again to use it."
            else -> "$mac disconnected."
        }, isDone = false)
        if (why == "update") updates.check(isUrgent = true)
    }

    private fun end(reason: String? = null, isDone: Boolean = true) {
        resume = null
        if (isAway) show()
        session?.typing?.close()
        val unsent = session?.close(isDone)
        session = null
        if (!isDone && unsent != null) shared = unsent
        note = reason ?: if (isDone && unsent != null) "Skiff stopped sending ${unsent.title}." else null
        immersive(false)
        if (!isStarted) fleet?.close()
    }

    private fun immersive(on: Boolean) {
        val bars = WindowCompat.getInsetsController(window, window.decorView)
        bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        if (on) bars.hide(WindowInsetsCompat.Type.systemBars()) else bars.show(WindowInsetsCompat.Type.systemBars())
        if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    /** Any app can hand something over, so it only goes to a Mac when the user says so. */
    private fun deliver(new: Shared) {
        shared = new
        if (new.isAgreed) sendShared()
        if (fleet == null) note = "Pair with your Mac first. Then Skiff can send it ${new.title}."
    }

    private fun sendShared() {
        val session = session?.takeIf { !isAway } ?: return
        val new = shared ?: return
        shared = null
        session.send(new)
    }

    override fun onList() {
        val fleet = fleet ?: return
        Alerts.keepOnly(this, fleet.trusted)
        rescue.keepOnly(fleet.trusted)
        if (session != null || errand != null || isUnlocking) return
        val ready = fleet.macs.filter { it.isReady && it.id in fleet.trusted }
        val new = alerted?.mac ?: paired ?: return
        paired = null
        if (ready.any { it.id == new }) connect(new, take = false) else alerted = null
    }

    override fun onAdded(name: String) = Toast.makeText(this, "“$name” is now one of your devices.", Toast.LENGTH_LONG).show()
    override fun onAccountPage(code: String) = browse("${me.web}/account#link=$code")

    override fun onOut(why: Fleet.Out) = when (why) {
        Fleet.Out.TooOld -> { end("This version of Skiff is too old. Update Skiff to connect again.", isDone = false); updates.check(isUrgent = true) }
        Fleet.Out.Declined -> forget("This $here wasn't added, because your other device declined it.")
        Fleet.Out.NoApprover -> forget("The device that approved this $here was removed. Sign in again.")
        Fleet.Out.Removed -> forget("This $here was removed from your devices. To use it with them again, pair it again.")
    }

    private fun forget(reason: String?) {
        end(reason, isDone = false)
        fleet?.close()
        fleet = null
        isSigningIn = false
        approved = null
        shared = null
        errand?.close(); errand = null
        locked = null
        Alerts.keepOnly(this, emptySet())
        rescue.keepOnly(emptySet())
        me.forget()
        vault.forget()
    }

    private fun toggleAlerts() {
        val session = session ?: return
        when {
            session.hasAlerts -> session.turnAlertsOff()
            Alerts.areAllowed(this) -> session.turnAlertsOn()
            Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED -> mayNotify.launch(Manifest.permission.POST_NOTIFICATIONS)
            else -> session.note = NO_ALERTS
        }
    }

    private fun withKey(mayAsk: Boolean = true, then: (PrivateKey) -> Unit) {
        note = null
        val key = try { vault.load() } catch (e: UserNotAuthenticatedException) {
            if (mayAsk) unlock { withKey(mayAsk = false, then) } else refuse("Skiff has to check that it's you first. Try again.")
            return
        } catch (e: KeyPermanentlyInvalidatedException) {
            return leave("The screen lock on this $here changed. To keep your Macs safe, Skiff forgot them. Pair this $here again.")
        } catch (e: Exception) {
            Log.e("Skiff", "Could not open the key", e)
            refuse("Skiff couldn't open its settings. Try again. If that doesn't help, restart this $here.")
            return
        }
        then(key ?: return leave("Skiff no longer knows your other devices. Pair this $here again."))
    }

    private fun refuse(reason: String) { if (isAway) endIfHere(reason) else note = reason }

    /** Leaving Skiff also cancels the question, up to seconds before [onStop], which ends this. The next start then asks again. */
    private fun endIfHere(reason: String) {
        main.postDelayed({ if (lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) { if (isAway) end(reason, isDone = false) } else endIfHere(reason) }, 1000)
    }

    private fun unlock(then: () -> Unit) {
        if (!getSystemService(android.app.KeyguardManager::class.java).isDeviceSecure) {
            refuse("This $here has no screen lock, so anyone holding it could control your Mac. Set one in Android's settings, then try again.")
            return
        }
        isUnlocking = true
        BiometricPrompt.Builder(this).setTitle("Unlock Skiff").setSubtitle("So that only you can control your Mac")
            .setAllowedAuthenticators(BIOMETRIC_STRONG or DEVICE_CREDENTIAL).build()
            .authenticate(CancellationSignal(), mainExecutor, object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) { isUnlocking = false; then() }
                override fun onAuthenticationError(code: Int, message: CharSequence) {
                    isUnlocking = false
                    alerted = null
                    Log.i("Skiff", "Not unlocked: $code $message")
                    refuse(if (code == BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT) "Too many tries. Wait a minute, then try again." else "Skiff has to check that it's you first. Try again.")
                }
            })
    }

    private fun newIdentity(then: (id: String, key: String, token: String) -> Unit) = unlock {
        try {
            val keys = Crypto.newKeys()
            vault.save(keys.private)
            val key = Crypto.key(keys.public)
            then(Crypto.id(key)!!, key, Base64.getUrlEncoder().withoutPadding().encodeToString(Crypto.random(32)))
        } catch (e: Exception) {
            Log.e("Skiff", "Could not make a key", e)
            note = "Skiff couldn't save its settings. Restart this $here, then try again."
        }
    }

    private fun pair(text: String) {
        val code = Code.parse(text) ?: run {
            note = if (Code.isOld(text)) "That code comes from an older Skiff. Update Skiff on your Mac, then make a new code there."
            else "That isn't a Skiff code. On your Mac, click the sailboat in the menu bar and choose Pair a Device."
            return
        }
        newIdentity { id, key, token ->
            note = null
            isPairing = true
            val card = Membership.card(id, key, me.name, token).put("invite", code.invite).put("proof", code.proof(id))
            Http.call("POST", "${Membership.web(code.url)}/v2/groups/${code.group}/requests", body = card) { status, answer ->
                isPairing = false
                if (status == 202) {
                    me.join(code, id, key, token)
                    paired = code.inviter
                    enter()
                } else {
                    vault.forget()
                    note = answer.optString("error")
                }
            }
        }
    }

    private fun enter() {
        typed = null
        fleet = Fleet(me, this).also { if (isInFront) it.open() }
    }

    private fun signIn() = newIdentity { id, key, token ->
        note = null
        me.startSignIn(BuildConfig.SERVER, id, key, token)
        openSignInPage()
        lookForSignIn()
    }

    private fun openSignInPage() {
        val card = Membership.card(me.id, me.key, me.name, me.token).toString()
        browse("${me.web}/account#join=${Base64.getUrlEncoder().withoutPadding().encodeToString(card.toByteArray())}")
    }

    private fun lookForSignIn() {
        isSigningIn = me.signInAt > 0
        if (!isSigningIn) return
        if (System.currentTimeMillis() - me.signInAt !in 0..600_000) return forget("Nobody signed in, so Skiff stopped waiting. Try again.")
        val id = me.id
        Http.call("GET", "${me.web}/v2/joins/$id", me.token) { status, answer ->
            if (me.id != id || me.signInAt == 0L || !isInFront) return@call
            val group = answer.optString("group")
            if (status != 200 || !Code.isId(group)) { main.postDelayed(::lookForSignIn, 2000); return@call }
            me.finishSignIn(group)
            isSigningIn = false
            enter()
        }
    }

    private fun scan() {
        val options = GmsBarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).build()
        GmsBarcodeScanning.getClient(this, options).startScan()
            .addOnSuccessListener { pair(it.rawValue.orEmpty()) }
            .addOnFailureListener { note = "The camera didn't open. Tap Type the code instead." }
    }

    private fun browse(url: String) {
        runCatching { startActivity(Intent(Intent.ACTION_VIEW, url.toUri())) }.onFailure { note = "This $here has no web browser to open the page. Install one, then try again." }
    }

    override fun connect(device: Device) = connect(device.id, take = true)
    override fun helper(device: Device) = fleet?.run { rescue.helper(device.id, macs, trusted) }
    override fun canUnlock(device: Device) = rescue.card(device.id)?.canUnlock == true
    override fun askToUnlock(device: Device) { locked = device }
    override fun wake(device: Device) {
        if (rescue.card(device.id)?.wakes == true) send(device, password = null)
        else tell(Errand.NO_WAKE)
    }

    private fun tell(text: String) { session?.let { it.note = text } ?: run { note = text } }

    private fun send(target: Device, password: String?) = withKey { key ->
        val fleet = fleet ?: return@withKey
        val card = rescue.card(target.id)
        val helper = helper(target)
        if (!isStarted || card == null) return@withKey
        if (helper == null) return@withKey tell("No other Mac is online now that could help “${target.name}”.")
        end()
        errand?.close()
        errand = Errand(this, fleet, helper, target, key, card, password, ::returned)
    }

    private fun returned(errand: Errand, word: String) {
        if (errand !== this.errand) return
        this.errand = null
        val result = Errand.result(word, errand.target.name, errand.helper.name)
        note = result
        if (word != "sent") return
        connect(errand.target.id, take = false, errand.key)
        session?.note = result
        session?.hurry()
    }

    override fun approve(device: Device) = withKey {
        val isNew = fleet?.find(device.id) == null
        if (fleet?.approve(device.id, it) != true) note = UNREACHABLE else if (isNew) approved = device.name
    }
    override fun decline(device: Device) { fleet?.decline(device.id) }
    override fun rename(device: Device, name: String) { fleet?.rename(device.id, name) }
    override fun remove(device: Device) { fleet?.remove(device.id) }
    override fun leave() = leave(null)
    override fun lookForUpdate() = updates.check(isAsked = true)

    private fun leave(reason: String?) {
        val isGone = fleet?.takeIf { it.isOnline }?.leave() == true
        forget(reason ?: if (isGone) null else "This $here forgot your devices. You're offline, so they still show it. Remove it there too.")
    }

    override fun deleteAccount() = Http.call("DELETE", "${me.web}/v2/groups/${me.group}", me.token) { status, answer ->
        if (status == 204) forget("Your account was deleted.") else note = answer.optString("error")
    }

    private fun share(code: String) = startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, code), null))

    @Composable
    private fun Screen() {
        val session = session
        val fleet = fleet
        val invite = fleet?.invite
        val errand = errand
        when {
            errand != null -> OnErrand(errand) { errand.close(); this.errand = null }
            session != null -> key(session) { SessionScreen(
                session, fleet?.macs.orEmpty().filter { it.id != session.mac.id && it.isReady && it.id in fleet!!.trusted },
                onSwitch = { connect(it.id, take = true, session.key) }, onPickFiles = { files.launch("*/*") }, onAlerts = ::toggleAlerts, onStay = ::stayFor,
                onWake = if (helper(session.mac) != null) { { wake(session.mac) } } else null, onClose = ::end,
            ) }
            isPairing -> Sea("Pairing…", null, Boat.Sailing) {}
            isSigningIn -> SigningIn()
            fleet == null -> Welcome()
            fleet.isPending || fleet.unchecked?.isEmpty() == true -> Waiting()
            fleet.unchecked != null -> Checking(fleet, fleet.unchecked!!)
            invite != null -> Inviting(fleet, invite.code.toString())
            else -> Devices(fleet)
        }
        locked?.let { mac ->
            helper(mac)?.let { AskForPassword(mac.name, rescue.card(mac.id)?.user.orEmpty(), it.name, { password -> locked = null; send(mac, password) }) { locked = null } }
        }
        shared?.let { if (session != null && !isAway) AskToSend(it, session.mac.name, ::sendShared) { shared = null } }
    }

    @Composable
    private fun Welcome() {
        val canScan = remember { packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY) }
        val code = typed ?: if (canScan) null else ""
        Sea("Pair with your Mac", "On your Mac, click the sailboat in the menu bar and choose Pair a Device.", Boat.Moored, warning = note, content = { Update() }) {
            if (code != null) {
                SailField(code, "Code", { pair(code) }) { typed = it }
                SailButton("Pair", enabled = code.isNotBlank()) { pair(code) }
            } else SailButton("Scan code", onClick = ::scan)
            if (canScan) QuietButton(if (code != null) "Scan instead" else "Type the code") { typed = if (code == null) "" else null }
            if (isPublished) QuietButton("Sign in", ::signIn)
        }
    }

    @Composable
    private fun SigningIn() = Sea("Sign in in your browser", "Finish on the page that opened there, then come back here.", Boat.Moored, warning = note) {
        SailButton("Open the page again", onClick = ::openSignInPage)
        QuietButton("Cancel") { forget(null) }
    }

    @Composable
    private fun Waiting() {
        if (me.trust.isUnchecked) Sea("Waiting for approval", "A device you already use asks about this $here. Approve it there if it shows the same code:", Boat.Moored, warning = note, content = {
            Paper { Box(Modifier.padding(horizontal = 18.dp, vertical = 14.dp)) { CheckCode(me.id) } }
        }) { SailButton("Cancel") { leave(null) } }
        else Sea("Waiting for your other device", "Leave Skiff open there until this $here is added.", Boat.Moored, warning = note) { SailButton("Cancel") { leave(null) } }
    }

    /** A server that lies could have let this device into a group of its own, which only the code gives away. */
    @Composable
    private fun Checking(fleet: Fleet, approver: String) =
        Sea("One last check", (fleet.find(approver)?.name ?: "Another device").let { "“$it” approved this $here. To make sure that nobody else did, look at “$it” now. Does it show this code?" }, Boat.Moored, warning = note, content = {
            Paper { Box(Modifier.padding(horizontal = 18.dp, vertical = 14.dp)) { CheckCode(approver) } }
        }) {
            SailButton("It matches", onClick = fleet::confirm)
            QuietButton("It doesn't match") { leave("This $here wasn't added, because someone else may have approved it. Before you sign in again, open your account page and remove every device you don't know.") }
        }

    @Composable
    private fun Inviting(fleet: Fleet, code: String) {
        BackHandler(onBack = fleet::stopInviting)
        DisposableEffect(Unit) { // whoever sees the code can use it
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
            onDispose { window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE) }
        }
        Sea("Pair a device", "Enter this code in Skiff on the other device. It works once, for 10 minutes. Whoever has it can control your Macs.", Boat.Moored, warning = note, content = {
            Paper { Text(code, Modifier.padding(16.dp), fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.labelSmall) }
        }) {
            SailButton("Share") { share(code) }
            QuietButton("Copy") {
                getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Skiff", code).markSecret())
                if (Build.VERSION.SDK_INT < 33) Toast.makeText(this@MainActivity, "Copied.", Toast.LENGTH_SHORT).show() // newer versions show it themselves
            }
            QuietButton("Done", fleet::stopInviting)
        }
    }

    @Composable
    private fun Devices(fleet: Fleet) {
        val shared = shared
        val body = when {
            !fleet.isOnline -> "Connecting… This needs the internet."
            shared != null -> "Choose a Mac to send ${shared.title} to."
            fleet.macs.isEmpty() -> "There's no Mac here yet. Tap Pair a device to add one."
            else -> null
        }
        Sea("My devices", body, Boat.Moored, warning = note, content = { Update(); DeviceList(fleet, me.id, isPublished, this@MainActivity) }) {
            if (shared != null) SailButton("Don't send") { this@MainActivity.shared = null }
            else SailButton("Pair a device", enabled = fleet.isOnline) { withKey(then = fleet::invite) }
            if (isPublished && fleet.isOnline) QuietButton("Account", fleet::askForAccountPage)
        }
        approved?.let { OwnCode(it, me.id) { approved = null } }
    }

    @Composable
    private fun Update() {
        val release = updates.ready ?: return
        Paper {
            Row(Modifier.padding(start = 16.dp, top = 10.dp, bottom = 10.dp, end = 12.dp), Arrangement.spacedBy(14.dp), Alignment.CenterVertically) {
                Text("Skiff ${release.version} is ready to install", Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                updates.percent?.let { Text("$it%", style = MaterialTheme.typography.bodyMedium) } ?: SmallButton("Update", "Update Skiff", updates::install)
            }
        }
    }

    private companion object {
        const val NO_ALERTS = "Android doesn't let Skiff show alerts. Allow notifications for Skiff in Android's settings, then try again."
        const val NO_NOTICE = "Skiff only stays connected while a notification says so. Allow notifications for Skiff in Android's settings, then choose this again."
    }
}
