plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

android {
    androidResources {
        // Leftover MediaPipe/LiteRT models; AICore provides Gemma 4 E4B.
        ignoreAssetsPatterns += listOf("!*.litertlm", "!*.task", "!*.ipynb")
    }
    namespace = "com.mistertea.grammarchecker"
    compileSdk {
        version = release(36)
    }

    defaultConfig {
        applicationId = "com.mistertea.grammarchecker"
        minSdk = 32
        targetSdk = 36
        versionCode = 2
        versionName = "1.1"

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    // Set by scripts/package_release.sh; without them the release build is unsigned.
    val releaseStore = providers.environmentVariable("GRAMMAR_RELEASE_STORE_FILE").orNull
    signingConfigs {
        if (releaseStore != null) {
            create("release") {
                storeFile = file(releaseStore)
                storePassword = providers.environmentVariable("GRAMMAR_RELEASE_STORE_PASSWORD").get()
                keyAlias = "grammarchecker"
                keyPassword = storePassword
            }
        }
    }

    buildTypes {
        debug {
            enableUnitTestCoverage = true
            enableAndroidTestCoverage = true
        }
        release {
            signingConfig = signingConfigs.findByName("release")
            isMinifyEnabled = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }
    buildFeatures {
        compose = true
    }
    sourceSets {
        // Fakes shared by the unit and instrumented tests.
        getByName("test").kotlin.srcDir("src/testShared/java")
        getByName("androidTest").kotlin.srcDir("src/testShared/java")
    }
    testOptions {
        // android.util.Log and friends return defaults instead of throwing.
        unitTests.isReturnDefaultValues = true
    }

}

dependencies {
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.activity.compose)
    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.graphics)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.compose.material3.adaptive.navigation.suite)
    implementation("com.google.ai.edge.litertlm:litertlm-android:0.17.1")
    testImplementation(libs.junit)
    testImplementation("org.json:json:20250517")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.8.1")
    androidTestImplementation(libs.androidx.junit)
    androidTestImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.8.1")
    androidTestImplementation(libs.androidx.espresso.core)
    androidTestImplementation("androidx.test.uiautomator:uiautomator:2.3.0")
    androidTestImplementation(platform(libs.androidx.compose.bom))
    androidTestImplementation(libs.androidx.compose.ui.test.junit4)
    debugImplementation(libs.androidx.compose.ui.tooling)
    debugImplementation(libs.androidx.compose.ui.test.manifest)
}

val enableAccessibilityAfterInstall by tasks.registering(Exec::class) {
    group = "verification"
    description = "Enables the debug accessibility service on the connected device after install."
    workingDir = rootDir
    commandLine(
        "bash",
        "${rootDir}/scripts/enable_accessibility.sh",
        "com.mistertea.grammarchecker",
        "com.mistertea.grammarchecker.GrammarOverlayAccessibilityService"
    )
}

tasks.matching {
    it.name.startsWith("install") && it.name.endsWith("Debug")
}.configureEach {
    finalizedBy(enableAccessibilityAfterInstall)
}
