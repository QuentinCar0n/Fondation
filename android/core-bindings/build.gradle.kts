// Android library over the generated Kotlin bindings of fondation-client-core.
//
// Both the bindings (src/main/kotlin/uniffi/) and the native libraries (src/main/jniLibs/) are
// generated, not committed:
//   scripts/client-core/build-android.sh [debug|release]
// JVM unit tests load the host libfondation_client_core.so through JNA from the cargo target
// directory (jna.library.path). Override with -PcoreLibDir=<dir> (default: <repo>/target/debug).
plugins {
    alias(libs.plugins.android.library)
    alias(libs.plugins.kotlin.android)
}

val genCommand = "scripts/client-core/build-android.sh"

android {
    namespace = "app.fondation.core"
    compileSdk = 36

    defaultConfig {
        minSdk = 31
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_21
        targetCompatibility = JavaVersion.VERSION_21
    }

    testOptions {
        unitTests.all { test ->
            test.useJUnitPlatform()
            // CARGO_TARGET_DIR if set, else <repo>/target; the host build is the debug profile.
            val targetDir = System.getenv("CARGO_TARGET_DIR")
                ?: rootProject.projectDir.resolve("../target").canonicalPath
            val libDir = (findProperty("coreLibDir") as String?) ?: "$targetDir/debug"
            test.systemProperty("jna.library.path", libDir)
            test.doFirst {
                val found = File(libDir).listFiles().orEmpty().any {
                    it.name in setOf(
                        "libfondation_client_core.so",
                        "libfondation_client_core.dylib",
                        "fondation_client_core.dll",
                    )
                }
                if (!found) {
                    throw GradleException(
                        "No fondation_client_core library in $libDir. From the repo root run: $genCommand",
                    )
                }
            }
            test.testLogging {
                events("passed", "failed", "skipped")
                showStandardStreams = true
            }
        }
    }
}

kotlin {
    jvmToolchain(21)
}

dependencies {
    implementation("net.java.dev.jna:jna:5.17.0@aar")
    implementation(libs.kotlinx.coroutines.core)
    testImplementation("net.java.dev.jna:jna:5.17.0")
    testImplementation(libs.kotlin.test.junit5)
    testImplementation(libs.kotlinx.coroutines.test)
}

tasks.configureEach {
    if (name.startsWith("compile") && name.endsWith("Kotlin") && !name.contains("Test")) {
        doFirst {
            if (!projectDir.resolve("src/main/kotlin/uniffi").isDirectory) {
                throw GradleException("Generated bindings are missing. From the repo root run: $genCommand")
            }
        }
    }
}
