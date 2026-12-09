#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/regression
swiftc -O -swift-version 5 -parse-as-library -lsqlite3 -o .build/regression/checks \
    Tests/RegressionChecks.swift Sources/GlassCrew/Models/Models.swift \
    Sources/GlassCrew/Services/{CLIRunner,CrewRepository,EnvironmentResolver,GalaxyRAGEngine,LocalSQLite,ModelCatalogService,Subprocess,WorkspaceHistory,WorkspaceManager,WorkspaceSandbox}.swift
.build/regression/checks "$@"
