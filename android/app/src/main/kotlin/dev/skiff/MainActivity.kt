package dev.skiff

import android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG
import android.hardware.biometrics.BiometricManager.Authenticators.DEVICE_CREDENTIAL
import android.hardware.biometrics.BiometricPrompt
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.os.Bundle
import android.os.CancellationSignal
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.UserNotAuthenticatedException
import android.util.Log
import android.view.KeyEvent
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color.Companion.Transparent
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning

class MainActivity : ComponentActivity() {
    private val vault by lazy { Vault(this) }
    private var isPaired by mutableStateOf(false)
    private var note by mutableStateOf<String?>(null)
    private var session by mutableStateOf<Session?>(null)
    private var resume = false // reconnect when the app comes back from the background

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        matchBars()
        isPaired = vault.isPaired
        setContent {
            SkiffTheme {
                val session = session
                if (session != null) SessionScreen(session, onClose = ::end) else Welcome()
            }
        }
    }

    /** An attached keyboard always types on the Mac, whatever was clicked last. */
    override fun dispatchKeyEvent(event: KeyEvent) =
        session?.takeIf { it.status == Link.Status.Connected }?.typing?.dispatchKeyEvent(event) == true || super.dispatchKeyEvent(event)

    override fun onConfigurationChanged(new: Configuration) {
        super.onConfigurationChanged(new)
        matchBars() // day or night may have changed
    }

    private fun matchBars() = enableEdgeToEdge(navigationBarStyle = SystemBarStyle.dark(Color.TRANSPARENT)) // it lies on the water

    override fun onStart() {
        super.onStart()
        if (resume) connect()
    }

    /** Holding a connection in the background would drain the battery and keep the Mac open to this phone. */
    override fun onStop() {
        super.onStop()
        val wasOpen = session != null
        end()
        resume = wasOpen
    }

    private fun end(reason: String? = null) {
        resume = false
        session?.typing?.close()
        session?.close()
        session = null
        note = reason
        immersive(false)
    }

    private fun immersive(on: Boolean) {
        val bars = WindowCompat.getInsetsController(window, window.decorView)
        bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        if (on) bars.hide(WindowInsetsCompat.Type.systemBars()) else bars.show(WindowInsetsCompat.Type.systemBars())
        if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    private fun connect(mayAsk: Boolean = true) {
        resume = false
        note = null
        try {
            val pairing = vault.load() ?: return forget("Pair this device again.")
            immersive(true)
            session = Session(this, pairing)
        } catch (e: UserNotAuthenticatedException) {
            if (mayAsk) unlock { connect(mayAsk = false) } else note = "The pairing wasn't unlocked. Try again."
        } catch (e: KeyPermanentlyInvalidatedException) {
            forget("Your screen lock changed, so the old pairing no longer opens. Scan the code again.")
        } catch (e: Exception) {
            Log.e("Skiff", "Could not open the pairing", e)
            note = "Couldn't open the saved pairing. Try again."
        }
    }

    private fun forget(reason: String?) {
        vault.forget()
        isPaired = false
        note = reason
    }

    private fun pair(code: String) {
        val pairing = Pairing.parse(code) ?: run { note = "That isn't a Skiff code. On your Mac, open the Skiff menu and choose Pair a Device."; return }
        unlock {
            try {
                vault.save(pairing)
                isPaired = true
                connect()
            } catch (e: Exception) {
                Log.e("Skiff", "Could not save the pairing", e)
                note = "Couldn't save the pairing on this device."
            }
        }
    }

    private fun unlock(then: () -> Unit) {
        if (!getSystemService(android.app.KeyguardManager::class.java).isDeviceSecure) {
            note = "Set a screen lock on this device first. It protects the key to your Mac."
            return
        }
        BiometricPrompt.Builder(this).setTitle("Unlock Skiff").setSubtitle("This device can control your Mac")
            .setAllowedAuthenticators(BIOMETRIC_STRONG or DEVICE_CREDENTIAL).build()
            .authenticate(CancellationSignal(), mainExecutor, object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) = then()
                override fun onAuthenticationError(code: Int, message: CharSequence) { note = message.toString() }
            })
    }

    private fun scan() {
        val options = GmsBarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).build()
        GmsBarcodeScanning.getClient(this, options).startScan()
            .addOnSuccessListener { pair(it.rawValue.orEmpty()) }
            .addOnFailureListener { note = "The scanner didn't open. Use “Type the code” instead." }
    }

    @Composable
    private fun Welcome() {
        val canScan = remember { packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY) }
        var typing by remember { mutableStateOf(!canScan) }
        var code by remember { mutableStateOf("") }
        if (isPaired) Sea("Your Mac is paired", null, Boat.Moored, warning = note) {
            SailButton("Connect") { connect() }
            QuietButton("Forget this Mac") { forget(null) }
        } else Sea("Pair with your Mac", "On your Mac, click the sailboat in the menu bar and choose Pair a Device.", Boat.Moored, warning = note) {
            if (typing) {
                TextField(
                    code, { code = it }, Modifier.fillMaxWidth(), label = { Text("Code") }, singleLine = true, shape = RoundedCornerShape(16.dp),
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { pair(code) }),
                    colors = TextFieldDefaults.colors(
                        focusedTextColor = INK, unfocusedTextColor = INK, focusedContainerColor = SAIL, unfocusedContainerColor = SAIL, cursorColor = HULL,
                        focusedLabelColor = INK, unfocusedLabelColor = INK, focusedIndicatorColor = Transparent, unfocusedIndicatorColor = Transparent,
                    ),
                )
                SailButton("Pair", enabled = code.isNotBlank()) { pair(code) }
            } else SailButton("Scan code", onClick = ::scan)
            if (canScan) QuietButton(if (typing) "Scan instead" else "Type the code") { typing = !typing }
        }
    }
}
