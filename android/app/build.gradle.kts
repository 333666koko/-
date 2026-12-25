import java.security.KeyStore
import java.security.MessageDigest
import java.util.Base64
import java.util.Properties
import org.gradle.api.Action
import org.gradle.api.execution.TaskExecutionGraph

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val localTestSigning = providers.environmentVariable("LUNA_LOCAL_TEST_SIGNING").orNull == "true"
val publicBeta = providers.environmentVariable("LUNA_PUBLIC_BETA").orNull == "true"
val perlicaFull = providers.environmentVariable("PERLICA_FULL").orNull == "true"
val perlicaPocket = providers.environmentVariable("PERLICA_POCKET").orNull == "true"
val perlicaPocketSideBySide = providers.environmentVariable("PERLICA_POCKET_NEW_APP_ID").orNull == "true"

// Flutter passes --dart-define as comma-separated, individually Base64-encoded
// entries in the dart-defines project property. Check the effective Dart switch
// before configuring signing; never echo the list, its entries or decoder errors.
val pocketDartDefines = findProperty("dart-defines")?.toString().orEmpty()
    .takeIf { it.isNotEmpty() }
    ?.split(',')
    .orEmpty()
    .mapNotNull { encoded ->
        val entry = try {
            String(Base64.getDecoder().decode(encoded), Charsets.UTF_8)
        } catch (_: IllegalArgumentException) {
            error("Invalid Flutter dart-defines encoding.")
        }
        if (entry.substringBefore('=') == "PERLICA_POCKET") entry.substringAfter('=', "") else null
    }
require(pocketDartDefines.size <= 1 && pocketDartDefines.all { it == "true" || it == "false" }) {
    "Define Flutter PERLICA_POCKET at most once, with true or false."
}
require(perlicaPocket == (pocketDartDefines.singleOrNull() == "true")) {
    "Enable PERLICA_POCKET=true and --dart-define=PERLICA_POCKET=true together, only for the Pocket package."
}

require(listOf(publicBeta, perlicaFull, perlicaPocket).count { it } <= 1) {
    "PERLICA_POCKET, PERLICA_FULL, and the official Luna Beta release mode are mutually exclusive."
}
require(!perlicaPocketSideBySide || perlicaPocket) {
    "PERLICA_POCKET_NEW_APP_ID is only valid together with PERLICA_POCKET=true."
}
require(!perlicaPocket || !localTestSigning) {
    "PERLICA_POCKET cannot use the debug signing key."
}
// The original Pocket package is unsigned and does not inspect signing inputs.
// A side-by-side Pocket install may use only its own dedicated key/secrets.
val signingEnvironment = if (perlicaPocket && !perlicaPocketSideBySide) emptyMap() else mapOf(
    "storeFile" to providers.environmentVariable("LUNA_KEYSTORE_FILE").orNull,
    "storePassword" to providers.environmentVariable("LUNA_KEYSTORE_PASSWORD").orNull,
    "keyAlias" to providers.environmentVariable("LUNA_KEY_ALIAS").orNull,
    "keyPassword" to providers.environmentVariable("LUNA_KEY_PASSWORD").orNull,
)
val signingProperties = rootProject.file("key.properties")
val signingValues = if (perlicaPocket && !perlicaPocketSideBySide) {
    null
} else {
    when {
        localTestSigning -> null
        signingEnvironment.values.any { it != null } -> signingEnvironment
        signingProperties.isFile -> Properties().apply {
            signingProperties.inputStream().use { load(it) }
        }.let { properties -> signingEnvironment.keys.associateWith(properties::getProperty) }
        else -> null
    }
}
require(signingValues == null || signingValues.values.none { it.isNullOrBlank() }) {
    "Set all four Luna release signing values in the environment or android/key.properties."
}
require(!publicBeta || signingValues != null) {
    "Set the Luna release signing values and disable local test signing for GitHub builds."
}
val releasePolicy = if (perlicaPocket) {
    // Never let the official GitHub release channel configure the pocket build.
    Properties()
} else {
    Properties().apply {
        rootProject.file("github-release.properties").inputStream().use { load(it) }
    }
}
if (publicBeta) {
    // Direct-download APKs use the same versionCode across ABIs. The floor
    // exceeds the highest code ever published with Flutter's legacy offsets.
    extensions.extraProperties["force-version-code-ignoring-abi"] = true
}
val compactApk = providers.environmentVariable("LUNA_COMPACT_APK")
    .orElse(providers.gradleProperty("lunaCompactApk"))
    .map { it == "true" }
    .orElse(false)
val pocketVersionCode = if (perlicaPocket) {
    val raw = providers.environmentVariable("PERLICA_POCKET_VERSION_CODE").orNull
        ?: providers.gradleProperty("perlicaPocketVersionCode").orNull
        ?: "13"
    raw.toIntOrNull()?.also {
        require(it > 0) { "PERLICA_POCKET_VERSION_CODE must be a positive integer." }
    } ?: error("PERLICA_POCKET_VERSION_CODE must be a positive integer.")
} else {
    1
}

if (perlicaPocket) {
    // A pocket build must never accidentally produce the debug variant. This
    // guard catches actual debug-variant tasks while allowing release tasks
    // whose names contain implementation details such as
    // `stripReleaseDebugSymbols`.
    gradle.taskGraph.whenReady(Action<TaskExecutionGraph> {
        val debugVariantTask = Regex(
            "(?i)^(assemble|bundle|install|package|compile|merge|process|lint|connected|test)Debug(?:[A-Z].*)?$"
        )
        require(allTasks.none { task -> debugVariantTask.matches(task.name) }) {
            "PERLICA_POCKET cannot build or package a debug variant. Use the release task."
        }
    })
}

android {
    namespace = "com.luna.luna"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // PERLICA_FULL and PERLICA_POCKET are intentionally isolated
        // distributions. Keep the Android namespace and all Kotlin/JNI package
        // names unchanged; only the application id and display label identify
        // each install.
        applicationId = when {
            perlicaPocket && perlicaPocketSideBySide -> "org.perlica.pocket.new"
            perlicaPocket -> "org.perlica.pocket"
            perlicaFull -> "org.perlica.lunafull"
            else -> "com.luna.luna"
        }
        manifestPlaceholders["lunaAppLabel"] = when {
            perlicaPocket -> "小佩 · Luna"
            perlicaFull -> "Luna · 小佩"
            else -> "Luna"
        }
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        val buildCode = when {
            perlicaPocket -> pocketVersionCode
            perlicaFull -> 4030
            else -> flutter.versionCode
        }
        val minimumGithubCode = if (perlicaPocket) {
            0
        } else {
            // Keep the official release policy strict: a missing or malformed
            // floor is a configuration error, never an implicit zero.
            releasePolicy.getProperty("minimumVersionCode").toInt()
        }
        require(!publicBeta || buildCode >= minimumGithubCode) {
            "GitHub APKs require versionCode $minimumGithubCode or higher. Update pubspec.yaml before release."
        }
        versionCode = buildCode
        versionName = when {
            perlicaPocket -> if (perlicaPocketSideBySide) "1.1.0-pocket-new" else "1.0.12-pocket"
            perlicaFull -> "1.0.14-perlica.1"
            else -> flutter.versionName
        }
    }

    val releaseSigning = signingValues?.let { values ->
        val keystoreFile = rootProject.file(values.getValue("storeFile")!!)
        val alias = values.getValue("keyAlias")!!
        if (publicBeta) {
            val password = values.getValue("storePassword")!!.toCharArray()
            val certificate = try {
                val keystore = KeyStore.getInstance(keystoreFile, password)
                require(keystore.isKeyEntry(alias)) { "The Luna signing alias must contain a private key." }
                requireNotNull(keystore.getCertificate(alias)) { "The Luna signing certificate is missing." }
            } finally {
                password.fill('\u0000')
            }
            val fingerprint = MessageDigest.getInstance("SHA-256").digest(certificate.encoded)
                .joinToString("") { "%02x".format(it.toInt() and 0xff) }
            require(fingerprint == releasePolicy.getProperty("certificateSha256")) {
                "The release certificate must match the signing certificate of the published Luna Beta."
            }
        }
        signingConfigs.create("lunaRelease") {
            storeFile = keystoreFile
            storePassword = values.getValue("storePassword")
            keyAlias = alias
            keyPassword = values.getValue("keyPassword")
        }
    }

    buildTypes {
        release {
            // The original Pocket app remains unsigned here. A side-by-side
            // package is signed only by its dedicated new-app key.
            signingConfig = when {
                perlicaPocket && !perlicaPocketSideBySide -> null
                perlicaPocketSideBySide -> releaseSigning
                perlicaFull -> if (localTestSigning) signingConfigs.getByName("debug") else null
                else -> releaseSigning ?: if (localTestSigning) {
                    signingConfigs.getByName("debug")
                } else {
                    null
                }
            }
            if (publicBeta) {
                applicationIdSuffix = releasePolicy.getProperty("applicationId").removePrefix("com.luna.luna")
                manifestPlaceholders["lunaAppLabel"] = "Luna"
            } else if (!perlicaFull && localTestSigning && providers.environmentVariable("LUNA_ISOLATED_TEST").orNull == "true") {
                applicationIdSuffix = ".validation"
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }

    packaging {
        jniLibs {
            // Compact direct-download APKs extract libraries during install.
            // The default keeps page-aligned libraries for in-place loading.
            useLegacyPackaging = compactApk.get()
        }
        resources {
            excludes += setOf(
                "/META-INF/{AL2.0,LGPL2.1}",
                "/META-INF/*.kotlin_module",
                "/kotlin/**",
                "/DebugProbesKt.bin",
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.work:work-runtime:2.9.1")
}

flutter {
    source = "../.."
}
