import groovy.json.JsonSlurper
import java.net.URI
import java.util.Base64

plugins {
    alias(libs.plugins.android.library)
    alias(libs.plugins.kotlin.android)
}

fun loadLocalServersConfig(): Map<String, String> {
    // Optional local JSON config, not committed to VCS.
    // Expected format:
    // {
    //   "PRIMARY_SERVERS_URL": "https://...",
    //   "FALLBACK_SERVERS_URL": "https://..."
    // }
    val candidates = listOfNotNull(
        // For builds started from src/ (current Gradle root)
        rootProject.file("servers.local.json"),
        // For file placed in repo root (parent of src/)
        rootProject.rootDir.parentFile?.resolve("servers.local.json")
    )

    val file = candidates.firstOrNull { it.exists() } ?: return emptyMap()

    return try {
        val allowedKeys = setOf(
            "PRIMARY_SERVERS_URL",
            "FALLBACK_SERVERS_URL",
            "APP_SIGNING_KEY",
            "APP_SIGNING_KEY_ID"
        )
        @Suppress("UNCHECKED_CAST")
        val parsed = JsonSlurper().parse(file) as? Map<String, Any?> ?: emptyMap()
        parsed.mapNotNull { (k, v) ->
            if (k in allowedKeys && v is String && v.isNotBlank()) k to v else null
        }.toMap()
    } catch (e: Exception) {
        project.logger.warn("Could not parse servers.local.json: ${e.message}")
        emptyMap()
    }
}

fun isPlaceholderServerUrl(value: String?): Boolean {
    val normalized = value?.trim().orEmpty()
    if (normalized.isBlank()) return false
    val host = runCatching { URI(normalized).host?.lowercase() }.getOrNull()
    return host == "placeholder"
}

// Public hostnames that were retired in favour of the canonical production domain. A release
// build must never embed one of them; debug and test builds may still point anywhere over HTTPS.
val retiredPublicHosts = setOf("openvpngateclient.azurewebsites.net")

fun isRetiredPublicHost(value: String?): Boolean {
    val host = runCatching { URI(value?.trim().orEmpty()).host?.lowercase()?.trimEnd('.') }.getOrNull()
    return host != null && host in retiredPublicHosts
}

fun isReleaseBuildRequested(): Boolean =
    gradle.startParameter.taskNames.any { task ->
        val name = task.substringAfterLast(':')
        name.contains("release", ignoreCase = true) ||
            name.equals("assemble", ignoreCase = true) ||
            name.equals("build", ignoreCase = true) ||
            name.equals("bundle", ignoreCase = true)
    }

fun firstUsableServerUrl(vararg candidates: String?): String? {
    return candidates
        .mapNotNull { it?.trim() }
        .firstOrNull { url ->
            if (url.isBlank()) return@firstOrNull false
            if (isPlaceholderServerUrl(url)) return@firstOrNull false
            val scheme = runCatching { URI(url).scheme?.lowercase() }.getOrNull()
            if (scheme != "https") error(
                "Server URL must use HTTPS scheme, got: $url"
            )
            true
        }
}

// Request signing is optional: without a key the build does not sign. The release workflow
// sets appSigningRequired so that a published build cannot silently miss it. Error messages
// never contain the key.
fun resolveSigningValues(localConfig: Map<String, String>): Pair<String, String> {
    fun value(name: String): String =
        listOf(project.findProperty(name) as String?, System.getenv(name), localConfig[name])
            .firstNotNullOfOrNull { it?.trim()?.takeIf(String::isNotEmpty) }
            .orEmpty()

    val key = value("APP_SIGNING_KEY")
    val keyId = value("APP_SIGNING_KEY_ID")
    val required = ((project.findProperty("appSigningRequired") as String?)
        ?: System.getenv("APP_SIGNING_REQUIRED"))?.trim().equals("true", ignoreCase = true)

    if (key.isEmpty()) {
        require(!required) { "APP_SIGNING_KEY is required for this build but is not set." }
        return "" to ""
    }
    val decoded = runCatching { Base64.getDecoder().decode(key) }.getOrNull()
    require(decoded != null && decoded.size >= 32) {
        "APP_SIGNING_KEY must be standard base64 of at least 32 bytes."
    }
    require(keyId.matches(Regex("[A-Za-z0-9._-]{1,64}"))) {
        "APP_SIGNING_KEY_ID must be set together with APP_SIGNING_KEY (letters, digits, '.', '_', '-')."
    }
    return key to keyId
}

android {
    namespace = "${rootProject.extra.get("basePackageName")}.core"
    compileSdk = 36

    buildFeatures {
        viewBinding = true
        buildConfig = true
    }

    defaultConfig {
        minSdk = 24
        missingDimensionStrategy("version", "full")

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        consumerProguardFiles("consumer-rules.pro")
        resValue("string", "app_name", rootProject.extra.get("appName") as String)

        val localConfig = loadLocalServersConfig()

        val primaryServersUrl: String? = firstUsableServerUrl(
            project.findProperty("PRIMARY_SERVERS_URL") as String?,
            System.getenv("PRIMARY_SERVERS_URL"),
            localConfig["PRIMARY_SERVERS_URL"]
        )
        val fallbackServersUrl: String? = firstUsableServerUrl(
            project.findProperty("FALLBACK_SERVERS_URL") as String?,
            System.getenv("FALLBACK_SERVERS_URL"),
            localConfig["FALLBACK_SERVERS_URL"]
        )
        val appReleaseType: String =
            ((project.findProperty("appReleaseType") as String?)
                ?: System.getenv("APP_RELEASE_TYPE")
                ?: "release")
                .trim()
                .lowercase()

        require(!primaryServersUrl.isNullOrBlank()) {
            "PRIMARY_SERVERS_URL is not set (or is placeholder). Provide it via Gradle property PRIMARY_SERVERS_URL, env var PRIMARY_SERVERS_URL, or servers.local.json."
        }
        require(!fallbackServersUrl.isNullOrBlank()) {
            "FALLBACK_SERVERS_URL is not set (or is placeholder). Provide it via Gradle property FALLBACK_SERVERS_URL, env var FALLBACK_SERVERS_URL, or servers.local.json."
        }
        require(!(isReleaseBuildRequested() && isRetiredPublicHost(primaryServersUrl))) {
            "PRIMARY_SERVERS_URL points to a retired public host. Release builds must use the canonical production origin."
        }
        require(appReleaseType == "release" || appReleaseType == "beta") {
            "APP_RELEASE_TYPE/appReleaseType must be either 'release' or 'beta'."
        }

        buildConfigField("String", "PRIMARY_SERVERS_URL", "\"$primaryServersUrl\"")
        buildConfigField("String", "FALLBACK_SERVERS_URL", "\"$fallbackServersUrl\"")
        buildConfigField("String", "APP_RELEASE_TYPE", "\"$appReleaseType\"")

        val (signingKey, signingKeyId) = resolveSigningValues(localConfig)
        buildConfigField("String", "APP_SIGNING_KEY", "\"$signingKey\"")
        buildConfigField("String", "APP_SIGNING_KEY_ID", "\"$signingKeyId\"")
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }
    kotlinOptions {
        jvmTarget = "11"
    }
}

dependencies {
    coreLibraryDesugaring(libs.desugar.jdk.libs)
    api(libs.androidx.core.ktx)
    api(libs.androidx.appcompat)
    api(libs.material)
    implementation(project(":openVpnEngine"))
    implementation(libs.retrofit)
    implementation(libs.retrofit.converter.gson)
    implementation(libs.retrofit.converter.scalars)
    implementation(libs.android.gif.drawable)
    implementation(libs.koin.android)
    implementation(libs.androidx.work.runtime.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.lifecycle.viewmodel.ktx)
    implementation(libs.timber)
    implementation(libs.commonmark)
    implementation(libs.square.okhttp.sse)
    implementation(libs.androidx.lifecycle.process)
    testImplementation(libs.junit)
    testImplementation(libs.okhttp.mockwebserver)
    testImplementation(libs.robolectric)
    testImplementation(libs.koin.test)
    testImplementation(libs.koin.test.junit4)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.androidx.work.testing)
    testImplementation(libs.androidx.test.core)
    androidTestImplementation(libs.androidx.junit)
    androidTestImplementation(libs.androidx.espresso.core)
}
