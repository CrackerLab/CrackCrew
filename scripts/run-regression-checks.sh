#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/regression
swiftc -O -swift-version 5 -parse-as-library -lsqlite3 -o .build/regression/checks \
    Tests/RegressionChecks.swift Sources/GlassCrew/Models/Models.swift Sources/GlassCrew/Services/*.swift
profile=$(mktemp -d "$PWD/.build/regression/profile.XXXXXX")
trap 'rm -rf "$profile"' EXIT
CRACKCREW_DATA_ROOT="$profile" CRACKCREW_SKIP_AUTOMATIC_DISCOVERY=1 .build/regression/checks "$@"
