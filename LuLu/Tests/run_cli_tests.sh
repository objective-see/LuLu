#!/bin/bash

#
# run_cli_tests.sh
# compile & run the (offline) tests for the read-only cmdline queries ('-rules', '-explain')
#

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$SCRIPT_DIR/.."
TEST_BINARY="$(mktemp -d)/test_cli"

clang -fobjc-arc -fmodules -mmacosx-version-min=12.0 \
      -I"$SRC_DIR/Shared" -I"$SRC_DIR/App" \
      "$SCRIPT_DIR/test_cli.m" "$SRC_DIR/App/CLI.m" \
      "$SRC_DIR/Shared/Rule.m" "$SRC_DIR/Shared/utilities.m" "$SRC_DIR/Shared/signing.m" \
      -Wno-deprecated-declarations -Wno-gnu-folding-constant \
      -o "$TEST_BINARY" || { echo "compilation failed"; exit 1; }

"$TEST_BINARY"
RESULT=$?

rm -rf "$(dirname "$TEST_BINARY")"
exit $RESULT
