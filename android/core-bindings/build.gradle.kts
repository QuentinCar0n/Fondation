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

tasks.test {
    useJUnitPlatform()
    val libDir = (findProperty("coreLibDir") as String?)
        ?: rootProject.projectDir.resolve("../../target/debug").canonicalPath
    systemProperty("jna.library.path", libDir)
    testLogging {
        events("passed", "failed", "skipped")
        showStandardStreams = true
    }
}
