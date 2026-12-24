plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
}

// Push is only enabled when a Firebase config is present (it is never committed).
val pushEnabled = file("google-services.json").exists()
if (pushEnabled) apply(plugin = "com.google.gms.google-services")

// `-Pspeed`: the device tests run on a release build, signed with the key of the debug one. The
// system runs a debuggable app many times slower: figures of speed only mean something this way.
val speed = hasProperty("speed")

android {
    namespace = "app.fondation.android"
    compileSdk = 36

    defaultConfig {
        applicationId = "app.fondation.android"
        minSdk = 31
        targetSdk = 36
        versionCode = 1
        versionName = "0.1.0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        buildConfigField(
            "String", "ACCOUNT_URL",
            "\"https://fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io\"",
        )
        buildConfigField("boolean", "PUSH_ENABLED", pushEnabled.toString())
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") }
    }

    if (speed) {
        testBuildType = "release"
        buildTypes.getByName("release").signingConfig = signingConfigs.getByName("debug")
        // The gallery, which the device tests use too.
        sourceSets.getByName("release").kotlin.srcDir("src/debug/kotlin")
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    testOptions {
        unitTests.all { test ->
            test.useJUnitPlatform()
            // The rules of the core (themes, launch, links) are the real ones in JVM tests too: the
            // host library comes from the cargo build, as in :core-bindings.
            val targetDir = System.getenv("CARGO_TARGET_DIR")
                ?: rootProject.projectDir.resolve("../target").canonicalPath
            test.systemProperty("jna.library.path", (findProperty("coreLibDir") as String?) ?: "$targetDir/debug")
        }
    }

    // The fake client and the test graph, for the JVM tests and the tests on a device.
    sourceSets {
        getByName("test").kotlin.srcDir("src/sharedTest/kotlin")
        getByName("androidTest").kotlin.srcDir("src/sharedTest/kotlin")
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_21
        targetCompatibility = JavaVersion.VERSION_21
    }
}

kotlin {
    jvmToolchain(21)
}

dependencies {
    implementation(project(":core-bindings"))
    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.navigation3.runtime)
    implementation(libs.androidx.navigation3.ui)
    implementation(libs.androidx.lifecycle.viewmodel.navigation3)
    implementation(libs.androidx.lifecycle.process)
    implementation(libs.kotlinx.serialization.json)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.camera.core)
    implementation(libs.androidx.camera.camera2)
    implementation(libs.androidx.camera.lifecycle)
    implementation(libs.androidx.camera.view)
    implementation(libs.mlkit.barcode.scanning)
    implementation(libs.kotlinx.coroutines.core)
    implementation(platform(libs.firebase.bom))
    implementation(libs.firebase.messaging)
    debugImplementation(libs.androidx.compose.ui.tooling)
    debugImplementation(libs.androidx.compose.ui.test.manifest)
    if (speed) "releaseImplementation"(libs.androidx.compose.ui.test.manifest)

    testImplementation("net.java.dev.jna:jna:5.17.0")
    testImplementation(kotlin("reflect"))
    testImplementation(libs.kotlin.test.junit5)
    testImplementation(libs.kotlinx.coroutines.test)

    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.androidx.test.ext.junit)
    androidTestImplementation(libs.androidx.test.espresso.core)
    androidTestImplementation(platform(libs.androidx.compose.bom))
    androidTestImplementation(libs.androidx.compose.ui.test.junit4)
}
