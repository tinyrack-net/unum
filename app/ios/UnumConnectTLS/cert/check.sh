#!/bin/sh
set -eu
cd "$(dirname "$0")"
pair=../../Runner/ConnectPair.swift
cat "$pair" RegistrationCandidate.swift CandidateChecks.swift | xcrun swift -
xcrun swiftc -target arm64-apple-ios15.0 -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" \
  -warnings-as-errors -whole-module-optimization -c "$pair" RegistrationCandidate.swift -o /dev/null
echo 'PASS: arm64 iOS 15 object compilation (no link or signing)'
