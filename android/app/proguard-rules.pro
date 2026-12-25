# WebRTC's native code looks these up by name.
-keep class org.webrtc.** { *; }
-keep class org.jni_zero.** { *; }
# The code scanner creates these by name.
-keep class * implements com.google.firebase.components.ComponentRegistrar { <init>(); }
# WebRTC mentions it without shipping it, in a function nobody calls.
-dontwarn org.jni_zero.JniZeroJni
