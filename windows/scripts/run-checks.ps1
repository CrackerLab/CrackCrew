<#
.SYNOPSIS
  Builds and runs the Windows regression checks (the counterpart of scripts/run-regression-checks.sh).
.PARAMETER Filter
  Only run checks whose name or group contains this text.
#>
param(
    [string]$Filter = "",
    [switch]$NoBuild
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
Push-Location $root
try {
    if (-not $NoBuild) {
        dotnet build CrackCrew.Checks/CrackCrew.Checks.csproj -c Release -nologo -v q
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    }
    $arguments = @("CrackCrew.Checks/bin/Release/net8.0-windows/CrackCrew.Checks.dll")
    if ($Filter) { $arguments += $Filter }
    dotnet @arguments
    exit $LASTEXITCODE
}
finally {
    Pop-Location
}
