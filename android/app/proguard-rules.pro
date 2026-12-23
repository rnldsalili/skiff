# WebRTC's native code looks these up by name.
-keep class org.webrtc.** { *; }
-keep class org.jni_zero.** { *; }
# The code scanner creates these by name.
-keep class * implements com.google.firebase.components.ComponentRegistrar { <init>(); }
# Mentioned by WebRTC but not shipped with it, and only used by a function nobody calls.
-dontwarn org.jni_zero.JniZeroJni
