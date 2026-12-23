#!/usr/bin/env bash
# Host tests: which links the app takes.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/roomfill-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
"$JAVA_HOME/bin/javac" --release 8 -Xlint:all -Xlint:-options -Werror -d "$WORK" src/io/github/vladislavekimtcov/roomfill/Link.java tests/HostTest.java
"$JAVA_HOME/bin/java" -cp "$WORK" io.github.vladislavekimtcov.roomfill.HostTest
