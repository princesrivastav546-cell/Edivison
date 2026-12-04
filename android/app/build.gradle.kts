plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.edivison.app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Edivison — unique application id.
        applicationId = "com.edivison.app"
        // FFmpegKit needs API 24+; Flutter 3.50 defaults to API 24 minimum.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // Signed with the debug key by default so the APK can be
            // installed straight from GitHub Actions. For a Play Store
            // release, add your own keystore (see README).
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    lint {
        // Lint's CommentDetector crashes with an internal
        // NoSuchMethodError (JavaDocParser) under AGP 9.3.1 — a toolchain
        // bug, not an app issue. Skip Lint on release builds so it can't
        // block the APK; `flutter analyze` already covers static checks.
        abortOnError = false
        checkReleaseBuilds = false
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
