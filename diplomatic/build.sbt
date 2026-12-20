// Diplomatic wrapper for the TL-UH -> AXI4 bridge (rocket-chip TileLink/AXI4 nodes).
//
// A SEPARATE sbt build on purpose: rocket-chip (master, pinned in ../Makefile
// ROCKETCHIP_SHA) builds only against Chisel 6.7.0 / Scala 2.13.12 and is not
// published to Maven, while the bridges themselves are Chisel 7.7.0 (../build.sbt).
// So this build compiles rocket-chip + cde + diplomacy + hardfloat from the pinned
// source checkout in third_party/rocket-chip (`make rocketchip-src`), the way
// Chipyard does, and wraps the bridge's *generated SystemVerilog* as a BlackBox -
// the exact artifact every other DV env verifies, not a Chisel-6 re-elaboration.
// The root build (make elab) never loads this file.

val scala213  = "2.13.12"
val chisel6   = "6.7.0"
val rcDir     = file("third_party/rocket-chip")   // must be inside this build root (sbt)

ThisBuild / scalaVersion := scala213
ThisBuild / organization := "com.markt"

lazy val chiselSettings = Seq(
  libraryDependencies += "org.chipsalliance" %% "chisel" % chisel6,
  addCompilerPlugin("org.chipsalliance" % "chisel-plugin" % chisel6 cross CrossVersion.full),
  scalacOptions ++= Seq("-language:reflectiveCalls", "-deprecation", "-feature", "-Ymacro-annotations"),
)
// third-party sources: compile, don't lint
lazy val quiet = Seq(scalacOptions --= Seq("-deprecation", "-feature"), Compile / doc / sources := Nil,
                     publish / skip := true)

lazy val cde = (project in rcDir / "dependencies/cde/cde")
  .settings(quiet,
    Compile / scalaSource := baseDirectory.value / "src",
    Test / scalaSource    := baseDirectory.value / "nonexistent")

lazy val hardfloat = (project in rcDir / "dependencies/hardfloat/hardfloat")
  .settings(chiselSettings, quiet,
    Test / scalaSource := baseDirectory.value / "nonexistent")

lazy val diplomacy = (project in rcDir / "dependencies/diplomacy/diplomacy")
  .dependsOn(cde)
  .settings(chiselSettings, quiet,
    Compile / scalaSource := baseDirectory.value / "src",
    Test / scalaSource    := baseDirectory.value / "nonexistent",
    libraryDependencies += "com.lihaoyi" %% "sourcecode" % "0.3.1")

lazy val macros = (project in rcDir / "macros")
  .settings(quiet, libraryDependencies += "org.scala-lang" % "scala-reflect" % scala213)

lazy val rocketchip = (project in rcDir)
  .dependsOn(macros, hardfloat, diplomacy, cde)
  .settings(chiselSettings, quiet,
    Compile / scalaSource       := baseDirectory.value / "src/main/scala",
    Compile / resourceDirectory := baseDirectory.value / "src/main/resources",
    Test / scalaSource          := baseDirectory.value / "nonexistent",
    libraryDependencies ++= Seq(
      "com.lihaoyi"  %% "mainargs"       % "0.5.0",
      "org.json4s"   %% "json4s-jackson" % "4.0.5",
      "org.scala-lang" % "scala-reflect" % scala213))

lazy val root = (project in file("."))
  .dependsOn(rocketchip)
  .settings(chiselSettings,
    name := "tilelink-to-axi4-diplomatic",
    // the bridge's port bundles (plain chisel3) are shared with the Chisel 7 build,
    // so the BlackBox ports can't drift from the generated SV's port list
    Compile / unmanagedSources += baseDirectory.value / ".." / "src" / "main" / "scala" / "tlbridge" / "Bundles.scala")
// `run` stays in sbt's JVM (no fork) so -Dtxns=/-DinFlight= reach DiplomaticMain; cwd = diplomatic/
