<#
.SYNOPSIS
  Builds the Windows app bundle (the counterpart of scripts/build_app.sh).
.PARAMETER Configuration
  Debug or Release. Default Release.
.PARAMETER SelfContained
  Bundle the .NET runtime so the app runs without .NET 8 installed.
.PARAMETER OutputDirectory
  Where the app folder is written. Default: windows/publish/CrackCrew-win-x64
#>
param(
    [string]$Configuration = "Release",
    [switch]$SelfContained,
    [string]$OutputDirectory = ""
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$app = Join-Path $root "CrackCrew.App/CrackCrew.App.csproj"
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $root "publish/CrackCrew-win-x64" }

Write-Host "==> Building CrackCrew ($Configuration, win-x64)…"
$arguments = @(
    "publish", $app, "-c", $Configuration, "-r", "win-x64",
    "--self-contained", $(if ($SelfContained) { "true" } else { "false" }),
    "-p", "PublishSingleFile=false", "-p", "PublishTrimmed=false",
    "-o", $OutputDirectory, "-nologo", "-v", "q"
)
dotnet @arguments
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "==> Done. App folder: $OutputDirectory"
Write-Host "    Start it with CrackCrew.exe. The build is unsigned: SmartScreen shows a warning on the"
Write-Host "    first launch until the user chooses 'More info > Run anyway'."
