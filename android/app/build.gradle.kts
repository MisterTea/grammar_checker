plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

android {
    namespace = "com.mistertea.grammarchecker"
    compileSdk {
        version = release(36)
    }

    defaultConfig {
        applicationId = "com.mistertea.grammarchecker"
        minSdk = 32
        targetSdk = 36
        versionCode = 1
        versionName = "1.0"

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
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
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }
    buildFeatures {
        compose = true
    }

    packaging {
        resources {
            excludes -= listOf("**/*.task", "**/*.litertlm")
        }
    }

    androidResources {
        noCompress += listOf("task", "litertlm")
        ignoreAssetsPattern =
            "!.svn:!.git:!.ds_store:!*.scc:.*:!CVS:!thumbs.db:!picasa.ini:!*~"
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
    implementation("com.google.ai.edge.litertlm:litertlm-android:0.10.0")
    testImplementation(libs.junit)
    androidTestImplementation(libs.androidx.junit)
    androidTestImplementation(libs.androidx.espresso.core)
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
