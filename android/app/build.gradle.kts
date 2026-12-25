plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

fun env(name: String) = System.getenv(name).orEmpty()
val isPublished = env("SKIFF_SERVER").isNotEmpty()

android {
    namespace = "app.skiff"
    compileSdk = 37
    defaultConfig {
        applicationId = env("SKIFF_ANDROID_ID").ifEmpty { "app.skiff" }
        minSdk = 30 // Android 11 is the first with low-latency decoding
        targetSdk = 36
        versionCode = env("SKIFF_BUILD").toIntOrNull() ?: 1
        versionName = env("SKIFF_VERSION").ifEmpty { "1.0" }
        for (name in listOf("SERVER", "RELEASE_KEY")) buildConfigField("String", name, "\"${env("SKIFF_$name")}\"")
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        ndk { abiFilters += "arm64-v8a" }
    }
    signingConfigs {
        if (env("SKIFF_KEYSTORE").isNotEmpty()) create("published") {
            storeFile = file(env("SKIFF_KEYSTORE"))
            storePassword = env("SKIFF_KEYSTORE_PASSWORD")
            keyAlias = "skiff"
            keyPassword = env("SKIFF_KEYSTORE_PASSWORD")
        }
    }
    if (isPublished) sourceSets["release"].manifest.srcFile("src/published/AndroidManifest.xml")
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            // With the debug key, a build from another computer can't update the installed app.
            signingConfig = signingConfigs.findByName("published") ?: signingConfigs.getByName("debug")
        }
    }
    buildFeatures { compose = true; buildConfig = true }
    packaging { jniLibs.useLegacyPackaging = true; dex.useLegacyPackaging = true } // compressed, which saves 8 of 17 MB per download
    lint { disable += "InvalidFragmentVersionForActivityResult" } // the code scanner brings an old Fragment library, and this app has no fragments
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2026.06.00"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("io.github.webrtc-sdk:android:150.7871.10")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.google.android.gms:play-services-code-scanner:16.1.0")
    implementation("org.unifiedpush.android:connector:3.3.6")
    implementation("org.unifiedpush.android:embedded-fcm-distributor:3.1.0") // reaches Google's push service without a Google project
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
}
