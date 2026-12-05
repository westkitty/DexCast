plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.westkitty.dexcast.tablet"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.westkitty.dexcast.tablet"
        // KEY_LOW_LATENCY decoding needs Android 11 (API 30). The Tab S9 Ultra ships with Android 13+.
        minSdk = 30
        targetSdk = 35
        versionCode = 7
        versionName = "0.7.0"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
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
