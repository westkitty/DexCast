plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.westkitty.dexcast.tablet"
    compileSdk = 35

    // v1+v2+v3 so sideload installers (Samsung package installer included) can verify the APK.
    // Local builds use the existing local debug key. Release CI can supply a stable distribution key.
    signingConfigs {
        getByName("debug") {
            System.getenv("DEXCAST_ANDROID_KEYSTORE")?.let { keyPath ->
                storeFile = file(keyPath)
                storePassword = System.getenv("DEXCAST_ANDROID_STORE_PASSWORD")
                keyAlias = System.getenv("DEXCAST_ANDROID_KEY_ALIAS")
                keyPassword = System.getenv("DEXCAST_ANDROID_KEY_PASSWORD")
            }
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
        versionCode = 22
        versionName = "0.9.7"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            isDebuggable = false
            // Sideload build uses the same signing settings as the APK tested in CI.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
    buildFeatures { buildConfig = true }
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
