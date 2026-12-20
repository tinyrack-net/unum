#!/usr/bin/env bash
exec "$(dirname "$0")/windows-test.sh" android-test "$@"
