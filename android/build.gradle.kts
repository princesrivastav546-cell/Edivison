allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory = rootProject.layout.buildDirectory.dir("../../build").get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// Force every Android module (the app and all Flutter plugins) to compile
// against the same SDK (36) as the app itself. Some plugins pin an older
// compileSdk (e.g. 34); AGP 9 refuses to mix them with plugins that
// require 36+, so without this the build fails with a
// "requires libraries ... to compile against version 36 or later" error.
// The :app project may already be evaluated when this runs (Flutter's
// evaluationDependsOn), so guard with project.state.executed —
// afterEvaluate throws on an already-evaluated project. Safe to keep on CI.
subprojects {
    val forceCompileSdk36: () -> Unit = {
        extensions.findByType<com.android.build.api.dsl.LibraryExtension>()?.let {
            it.compileSdk = 36
        }
        extensions.findByType<com.android.build.api.dsl.ApplicationExtension>()?.let {
            it.compileSdk = 36
        }
    }
    if (project.state.executed) {
        forceCompileSdk36()
    } else {
        afterEvaluate { forceCompileSdk36() }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
