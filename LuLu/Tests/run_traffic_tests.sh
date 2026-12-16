#!/bin/bash

#
# run_traffic_tests.sh
# Compile and run status bar network traffic formatting tests
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_BINARY="$SCRIPT_DIR/test_traffic_formatter"

echo "🚀 Building and running traffic formatter tests..."

clang -fobjc-arc -framework Foundation \
      -o "$TEST_BINARY" \
      "$SCRIPT_DIR/test_traffic_formatter.m" \
      "$SCRIPT_DIR/../App/TrafficFormatter.m"

"$TEST_BINARY"
TEST_RESULT=$?

rm -f "$TEST_BINARY"

if [ $TEST_RESULT -eq 0 ]; then
    echo "✅ All traffic formatter tests passed!"
else
    echo "❌ Traffic formatter tests failed with exit code $TEST_RESULT"
fi

exit $TEST_RESULT
