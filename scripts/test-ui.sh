#!/bin/sh
set -eu
exec sh "$(dirname "$0")/test.sh" --ui-only
