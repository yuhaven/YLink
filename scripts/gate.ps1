<#
.SYNOPSIS
    CastPane release gate: isolate, test, package, validate artifacts.

.DESCRIPTION
    Idempotent checks a developer or CI can rerun:

      1. Repo hygiene (no tracked __pycache__ / *.pyc, no committed settings.json)
      2. Default plugin config (lockPosition=false, stayAwake=true)
      3. Environment isolation (stale settings.json next to the app)
      4. cargo test --workspace
      5. Packaging via scripts/package.ps1 on Windows (unless -SkipPackage)
      6. Packaged folder and zip must not contain settings.json or dev artifacts
      7. Optional L3 mock E2E with -RunE2E (UI; skipped by default)

    ASCII-only on purpose: Windows PowerShell 5.1 reads .ps1 files as ANSI.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\gate.ps1
    powershell -ExecutionPolicy Bypass -File scripts\gate.ps1 -SkipPackage
    powershell -ExecutionPolicy Bypass -File scripts\gate.ps1 -RunE2E
#>
[CmdletBinding()]
param(
    [switch]$SkipPackage,
    [switch]$SkipTests,
    [switch]$RunE2E,
    [string]$RepoRoot
)

if (-not $RepoRoot) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}

$ErrorActionPreference = 'Stop'
$script:Failures = New-Object System.Collections.Generic.List[string]
$IsWin = ($env:OS -eq 'Windows_NT')

function Write-Step {
    param([string]$Message)
    Write-Host ''
    Write-Host "==> $Message"
}

function Add-Failure {
    param([string]$Message)
    $script:Failures.Add($Message) | Out-Null
    Write-Host "FAIL: $Message"
}

function Invoke-Native {
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,
        [string[]]$ArgumentList
    )
    & $FilePath @ArgumentList
    if ($LASTEXITCODE -ne 0) {
        throw "$FilePath $($ArgumentList -join ' ') failed with exit code $LASTEXITCODE"
    }
}

function Test-ForbiddenName {
    param([string]$RelativePath)
    $norm = ($RelativePath -replace '\\', '/').TrimStart('/')
    $leaf = Split-Path -Leaf $norm
    if ($leaf -eq 'settings.json') { return $true }
    if ($leaf -like '*.pdb') { return $true }
    if ($leaf -like '*.log') { return $true }
    if ($leaf -like '*.pyc') { return $true }
    if ($norm -match '(^|/)__pycache__(/|$)') { return $true }
    if ($leaf -like 'mock*') { return $true }
    if ($leaf -like 'e2e*') { return $true }
    if ($norm -match '(^|/)(node_modules|\.git|target)(/|$)') { return $true }
    return $false
}

function Get-ForbiddenHits {
    param([string]$Root)
    $hits = @()
    if (-not (Test-Path $Root)) { return $hits }
    Get-ChildItem -Path $Root -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object {
        $rel = $_.FullName.Substring($Root.Length).TrimStart('\', '/')
        if (Test-ForbiddenName $rel) { $hits += $rel }
    }
    return $hits
}

function Get-ZipForbiddenHits {
    param([string]$ZipPath)
    $hits = @()
    if (-not (Test-Path $ZipPath)) { return $hits }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            if (-not $entry.FullName) { continue }
            if ($entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\')) { continue }
            if (Test-ForbiddenName $entry.FullName) { $hits += $entry.FullName }
        }
    }
    finally {
        $zip.Dispose()
    }
    return $hits
}

function Assert-PluginDefaults {
    $manifestPath = Join-Path $RepoRoot 'plugins/android/plugin.json'
    if (-not (Test-Path $manifestPath)) {
        Add-Failure "missing $manifestPath"
        return
    }
    $manifest = Get-Content -Path $manifestPath -Raw | ConvertFrom-Json
    $lock = $manifest.settings.properties.lockPosition.default
    $awake = $manifest.settings.properties.stayAwake.default
    if ($lock -ne $false) {
        Add-Failure "plugins/android/plugin.json lockPosition default must be false (got: $lock)"
    }
    else {
        Write-Host 'ok  lockPosition default = false'
    }
    if ($awake -ne $true) {
        Add-Failure "plugins/android/plugin.json stayAwake default must be true (got: $awake)"
    }
    else {
        Write-Host 'ok  stayAwake default = true'
    }
}

function Assert-RepoHygiene {
    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) {
        Add-Failure 'git is required for hygiene checks'
        return
    }
    $tracked = & git -C $RepoRoot ls-files
    if ($LASTEXITCODE -ne 0) {
        Add-Failure 'git ls-files failed'
        return
    }
    $bad = @($tracked | Where-Object {
            $_ -match '(^|/)__pycache__(/|$)' -or $_ -match '\.pyc$' -or $_ -match '(^|/)settings\.json$'
        })
    if ($bad.Count -gt 0) {
        Add-Failure ("tracked cache or settings artifacts:`n  " + ($bad -join "`n  "))
    }
    else {
        Write-Host 'ok  no tracked __pycache__, *.pyc, or settings.json'
    }

    foreach ($rel in @('settings.json', 'dist/CastPane/settings.json', 'apps/desktop/settings.json')) {
        $path = Join-Path $RepoRoot ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
        if (Test-Path $path) {
            Add-Failure "stray settings.json present: $rel"
        }
    }
}

function Clear-TestSettings {
    param([switch]$IncludeDist)
    $candidates = @(
        (Join-Path $RepoRoot 'settings.json'),
        (Join-Path $RepoRoot 'apps/desktop/settings.json'),
        (Join-Path $RepoRoot 'apps/desktop/src-tauri/settings.json')
    )
    if ($IncludeDist) {
        $candidates += (Join-Path $RepoRoot 'dist/CastPane/settings.json')
    }
    foreach ($path in $candidates) {
        if (Test-Path $path) {
            Remove-Item -Path $path -Force
            Write-Host "removed $path"
        }
    }
}

function Assert-PackagedOutput {
    $dist = Join-Path $RepoRoot 'dist/CastPane'
    if (-not (Test-Path $dist)) {
        Add-Failure "packaged folder missing: $dist"
        return
    }

    $required = @(
        'CastPane.exe',
        'plugins/android/plugin.json',
        'plugins/airplay/plugin.json'
    )
    foreach ($rel in $required) {
        $path = Join-Path $dist ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
        if (-not (Test-Path $path)) {
            Add-Failure "packaged output missing $rel"
        }
    }

    $cli = Join-Path $dist 'CastPane-cli.exe'
    if (-not (Test-Path $cli)) {
        Write-Host 'warn  CastPane-cli.exe not in packaged folder'
    }

    $hits = @(Get-ForbiddenHits $dist)
    if ($hits.Count -gt 0) {
        Add-Failure ("packaged folder contains forbidden artifacts:`n  " + ($hits -join "`n  "))
    }
    else {
        Write-Host 'ok  dist/CastPane has no settings.json or dev artifacts'
    }

    $confPath = Join-Path $RepoRoot 'apps/desktop/src-tauri/tauri.conf.json'
    $version = (Get-Content -Path $confPath -Raw | ConvertFrom-Json).version
    $zip = Join-Path $RepoRoot "dist/CastPane-v$version-win64.zip"
    if (Test-Path $zip) {
        $zipHits = @(Get-ZipForbiddenHits $zip)
        if ($zipHits.Count -gt 0) {
            Add-Failure ("zip contains forbidden artifacts:`n  " + ($zipHits -join "`n  "))
        }
        else {
            Write-Host "ok  $(Split-Path -Leaf $zip) has no settings.json or dev artifacts"
        }
    }
    else {
        Write-Host "warn  zip not found: $zip"
    }

    $packedManifest = Join-Path $dist 'plugins/android/plugin.json'
    if (Test-Path $packedManifest) {
        $packed = Get-Content -Path $packedManifest -Raw | ConvertFrom-Json
        if ($packed.settings.properties.lockPosition.default -ne $false) {
            Add-Failure 'packaged android plugin.json lockPosition default is not false'
        }
        if ($packed.settings.properties.stayAwake.default -ne $true) {
            Add-Failure 'packaged android plugin.json stayAwake default is not true'
        }
    }
}

Push-Location $RepoRoot
try {
    Write-Host "CastPane gate  repo=$RepoRoot  windows=$IsWin"

    Write-Step 'Isolate leftover test settings'
    # Drop dist settings only when we will rebuild the portable folder.
    # Otherwise a leftover dist/CastPane/settings.json must fail validation.
    $rebuildDist = (-not $SkipPackage) -and $IsWin
    Clear-TestSettings -IncludeDist:$rebuildDist

    Write-Step 'Repo hygiene'
    Assert-RepoHygiene

    Write-Step 'Default plugin config'
    Assert-PluginDefaults

    if ($SkipTests) {
        Write-Host 'skip  cargo test --workspace (-SkipTests)'
    }
    else {
        Write-Step 'cargo test --workspace'
        Invoke-Native -FilePath 'cargo' -ArgumentList @('test', '--workspace')
        Write-Host 'ok  cargo test --workspace'
    }

    $dist = Join-Path $RepoRoot 'dist/CastPane'
    $shouldPackage = $false
    if ($SkipPackage) {
        Write-Host 'skip  packaging (-SkipPackage)'
    }
    elseif (-not $IsWin) {
        Write-Host 'skip  packaging (Windows-only: scripts/package.ps1 builds CastPane.exe)'
    }
    else {
        $shouldPackage = $true
    }

    if ($shouldPackage) {
        Write-Step 'Package portable build'
        $packageScript = Join-Path $RepoRoot 'scripts/package.ps1'
        & $packageScript -RepoRoot $RepoRoot
    }

    if (Test-Path $dist) {
        Write-Step 'Validate packaged output'
        Assert-PackagedOutput
    }
    elseif ($shouldPackage) {
        Add-Failure 'packaging finished but dist/CastPane is missing'
    }
    else {
        Write-Host 'skip  packaged-output scan (no dist/CastPane yet)'
    }

    if ($RunE2E) {
        if (-not $IsWin) {
            Add-Failure '-RunE2E requires Windows UI automation'
        }
        else {
            Write-Step 'L3 mock E2E'
            $e2e = Join-Path $RepoRoot 'scripts/e2e_wireless.ps1'
            & $e2e -Scenario mock-usb
            if ($LASTEXITCODE -ne 0) {
                Add-Failure "e2e_wireless.ps1 -Scenario mock-usb failed with $LASTEXITCODE"
            }
            else {
                Write-Host 'ok  mock-usb E2E'
            }
        }
    }
    else {
        Write-Host 'skip  L3 E2E (pass -RunE2E to drive the packaged UI)'
    }

    Write-Host ''
    if ($script:Failures.Count -gt 0) {
        Write-Host "GATE FAILED ($($script:Failures.Count))"
        foreach ($item in $script:Failures) { Write-Host " - $item" }
        exit 1
    }

    Write-Host 'GATE PASSED'
    exit 0
}
catch {
    Write-Host ''
    Write-Host "GATE FAILED: $($_.Exception.Message)"
    exit 1
}
finally {
    Pop-Location
}
