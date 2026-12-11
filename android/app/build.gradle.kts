plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.westkitty.dexcast.tablet"
    compileSdk = 35

    // v1+v2+v3 so sideload installers (Samsung package installer included) can verify the APK.
    // Same debug keystore as 0.7.0 so an existing install can upgrade in place.
    signingConfigs {
        getByName("debug") {
            enableV1Signing = true
            enableV2Signing = true
            enableV3Signing = true
        }
    }

    defaultConfig {
        applicationId = "com.westkitty.dexcast.tablet"
        // Android 8+ for broader sideload compatibility. API 29/30 features (playback capture,
        // KEY_LOW_LATENCY, MediaStore Downloads) are gated at runtime and unchanged on 11+.
        minSdk = 26
        targetSdk = 35
        versionCode = 14
        versionName = "0.8.11"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            isDebuggable = false
            // Sideload build: signed with the debug key so it installs without a keystore.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    testOptions { unitTests.isReturnDefaultValues = true }
}

dependencies {
    // org.json is part of Android, but the JVM unit tests need a real implementation.
    testImplementation("org.json:json:20240303")
    testImplementation("junit:junit:4.13.2")
}
