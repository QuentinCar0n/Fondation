// JVM module over the generated Kotlin bindings of fondation-client-core.
//
// The bindings (src/main/kotlin/uniffi/) are generated, not committed:
//   scripts/client-core/gen-bindings.sh kotlin android/core-bindings/src/main/kotlin
// The desktop JVM smoke test loads libfondation_client_core.so through JNA from the cargo target
// directory (jna.library.path). Override with -PcoreLibDir=<dir> (default: <repo>/target/debug,
// where the script builds it). Packaging the library for devices (AAR, jniLibs) is not done here.
plugins {
    kotlin("jvm") version "2.1.21"
}

repositories {
    mavenCentral()
}

dependencies {
    implementation("net.java.dev.jna:jna:5.17.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.10.2")
    testImplementation(kotlin("test"))
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.10.2")
}

kotlin {
    jvmToolchain(21)
}

val genCommand = "scripts/client-core/gen-bindings.sh kotlin android/core-bindings/src/main/kotlin"

tasks.compileKotlin {
    doFirst {
        if (!projectDir.resolve("src/main/kotlin/uniffi").isDirectory) {
            throw GradleException("Generated bindings are missing. From the repo root run: $genCommand")
        }
    }
}

tasks.test {
    useJUnitPlatform()
    // CARGO_TARGET_DIR if set, else <repo>/target; the script builds the debug profile.
    val targetDir = System.getenv("CARGO_TARGET_DIR")
        ?: rootProject.projectDir.resolve("../../target").canonicalPath
    val libDir = (findProperty("coreLibDir") as String?) ?: "$targetDir/debug"
    systemProperty("jna.library.path", libDir)
    doFirst {
        val lib = File(libDir)
        val found = lib.isDirectory && lib.listFiles().orEmpty().any {
            it.name in setOf("libfondation_client_core.so", "libfondation_client_core.dylib", "fondation_client_core.dll")
        }
        if (!found) {
            throw GradleException("No fondation_client_core library in $libDir. From the repo root run: $genCommand")
        }
    }
    testLogging {
        events("passed", "failed", "skipped")
        showStandardStreams = true
    }
}
