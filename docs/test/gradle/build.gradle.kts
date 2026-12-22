// VALID: Kotlin DSL quoted group:artifact:version coordinates
dependencies {
    implementation("org.jetbrains.kotlin:kotlin-stdlib:2.0.0")
    testImplementation("org.junit.jupiter:junit-jupiter:5.10.3")
}

// INVALID / IGNORED: not a Maven coordinate
val label = "not a coordinate"
val missingVersion = "com.example:thing"
