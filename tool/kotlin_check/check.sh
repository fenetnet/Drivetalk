#!/usr/bin/env bash
# Checks the phone code (Kotlin) without the Android SDK, which can't be
# downloaded in the cloud container: compiles all of it against Android 16's
# public code (Robolectric's jar) and small stand-ins for Google's libraries
# (stubs/), then runs its tests. About 20 seconds; the first time downloads
# ~300 MB from Maven Central. Not a build: the real one is android.yml.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$here/../../android/app/src" && pwd)
work=${KOTLIN_CHECK_DIR:-${TMPDIR:-/tmp}/drivebond-kotlin-check}
flutter=${FLUTTER_ROOT:-/opt/sdk/flutter}
mkdir -p "$work" && cd "$work"
unset JAVA_TOOL_OPTIONS

# Maven Central; when it doesn't answer (it can say 404 for a file that is
# there), Google's own copy of it.
get() {
  [ -s "$1" ] && return
  local from
  for from in "${@:2}"; do
    curl -sfL --retry 1 --retry-all-errors -o "$1.part" "$from" && mv "$1.part" "$1" && return
  done
}
maven() { get "$1" "https://repo1.maven.org/maven2/$2" "https://maven-central.storage.googleapis.com/maven2/$2" "https://repo1.maven.org/maven2/$2"; }
k=2.4.0 # as in android/settings.gradle.kts
maven compiler.jar org/jetbrains/kotlin/kotlin-compiler-embeddable/$k/kotlin-compiler-embeddable-$k.jar &
maven stdlib.jar org/jetbrains/kotlin/kotlin-stdlib/$k/kotlin-stdlib-$k.jar &
maven script.jar org/jetbrains/kotlin/kotlin-script-runtime/$k/kotlin-script-runtime-$k.jar &
maven daemon.jar org/jetbrains/kotlin/kotlin-daemon-embeddable/$k/kotlin-daemon-embeddable-$k.jar &
maven reflect.jar org/jetbrains/kotlin/kotlin-reflect/1.6.10/kotlin-reflect-1.6.10.jar &
maven coroutines.jar org/jetbrains/kotlinx/kotlinx-coroutines-core-jvm/1.8.0/kotlinx-coroutines-core-jvm-1.8.0.jar &
maven annotations.jar org/jetbrains/annotations/13.0/annotations-13.0.jar &
maven android.jar org/robolectric/android-all/16-robolectric-13921718/android-all-16-robolectric-13921718.jar &
maven junit.jar junit/junit/4.13.2/junit-4.13.2.jar &
maven hamcrest.jar org/hamcrest/hamcrest-core/1.3/hamcrest-core-1.3.jar &
get flutter.zip "https://storage.googleapis.com/flutter_infra_release/flutter/$(cat "$flutter/bin/cache/engine.stamp")/android-arm64/artifacts.zip" &
wait
for f in compiler stdlib script daemon reflect coroutines annotations android junit hamcrest; do
  [ -s "$f.jar" ] || { echo "Download failed: $f.jar — run again." >&2; exit 2; }
done
[ -s flutter.jar ] || unzip -qo flutter.zip flutter.jar

rm -rf stubs-out out && mkdir -p stubs-out out
find "$here/stubs" -name "*.java" -print0 | xargs -0 javac -nowarn -d stubs-out -cp android.jar 2>&1 | grep -v "^Note" || true

# Gradle makes R from the resources; here: only the names the code uses.
{
  echo "package app.drivetalk.drivetalk"
  echo "object R {"
  refs=$(grep -rhoE "\bR\.[a-z]+\.[a-zA-Z_0-9]+" "$src/main/kotlin" | sort -u)
  for type in $(cut -d. -f2 <<< "$refs" | sort -u); do
    echo "  object $type {"
    grep "^R\.$type\." <<< "$refs" | cut -d. -f3 | awk '{print "    const val " $1 " = " NR}'
    echo "  }"
  done
  echo "}"
} > R.kt

libs=android.jar:stubs-out:flutter.jar:stdlib.jar:junit.jar
java -Xmx2g -cp compiler.jar:stdlib.jar:script.jar:reflect.jar:daemon.jar:coroutines.jar:annotations.jar \
  org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect -nowarn -jvm-target 17 \
  -cp "$libs" -d out R.kt $(find "$src/main/kotlin" "$src/test/kotlin" -name "*.kt")
echo "Kotlin: compiles"

tests=$(cd "$src/test/kotlin" && find . -name "*Test.kt" | sed 's|^\./||; s|\.kt$||; s|/|.|g')
java -cp "out:hamcrest.jar:$libs" org.junit.runner.JUnitCore $tests
