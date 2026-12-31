plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Build capability only. Neither distribution includes Firebase by default.
val unumFcm = providers.gradleProperty("unumFcm").orNull == "true"

android {
    namespace = "net.tinyrack.unum"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "net.tinyrack.unum"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    flavorDimensions += "distribution"
    productFlavors {
        create("github") { dimension = "distribution" }
        create("play") { dimension = "distribution" }
    }

    if (unumFcm) {
        // -PunumFcm=true: githubFcm / playFcm select src/fcm, including its manifest.
        flavorDimensions += "messaging"
        productFlavors.create("fcm") { dimension = "messaging" }
    } else {
        sourceSets.getByName("main").kotlin.srcDir("src/noPush/kotlin")
    }

    // CI signs the aligned APK separately; never ship the development key.
    buildTypes {
        release {
            signingConfig = null
        }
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

dependencies {
    if (unumFcm) {
        add("fcmImplementation", "com.google.firebase:firebase-messaging:24.1.2")
        add("fcmImplementation", "com.nimbusds:nimbus-jose-jwt:10.6")
        // Match Nimbus 10.6's optional dependency for R8 resolution. The
        // notification verifier still accepts only dir + A256GCM.
        add("fcmImplementation", "com.google.crypto.tink:tink-android:1.16.0")
    }
    implementation("androidx.webkit:webkit:1.14.0")
}
