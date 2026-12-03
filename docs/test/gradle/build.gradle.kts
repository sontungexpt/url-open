dependencies {
    implementation("org.jetbrains.kotlin:kotlin-stdlib:2.0.0")
    testImplementation("org.junit.jupiter:junit-jupiter:5.10.3")
}

// Invalid: no group:artifact:version coordinate.
val label = "not a coordinate"
