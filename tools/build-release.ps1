param(
    # Omit to build whatever cat.py's __version__ says; pass it to assert the
    # version you think you are building (mismatch aborts instead of shipping
    # an EXE whose reported version disagrees with its code).
    [ValidatePattern('^\d+\.\d+\.\d+(?:\.\d+)?$')]
    [string]$Version
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$projectRoot = Split-Path -Parent $PSScriptRoot
$python311 = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python311\python.exe'
$python = if (Test-Path -LiteralPath $python311 -PathType Leaf) { $python311 } else { 'python' }
$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$logDirectory = Join-Path $projectRoot 'build\release-logs'
$logFile = Join-Path $logDirectory "ClaudeCat-$timestamp.log"
$manifestFile = Join-Path $projectRoot 'dist\ClaudeCat_release-manifest.json'
$payloadDirectory = Join-Path $projectRoot 'dist\ClaudeCat'
$executable = Join-Path $payloadDirectory 'ClaudeCat.exe'
$userSopName = -join ([char[]](26700, 23541, 33287, 76, 76, 77,
    46, 112, 112, 116, 120))
$userSopSource = Join-Path $projectRoot $userSopName
$userSopTarget = Join-Path $payloadDirectory $userSopName
$checkDirectory = Join-Path $projectRoot "build\release-check-$timestamp"
$generatedSources = @(
    (Join-Path $projectRoot 'config\_baked_policy.py'),
    (Join-Path $projectRoot 'config\_baked_deployment.py')
)

New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
$transcriptStarted = $false
$failure = $null
$verification = @()

try {
    Start-Transcript -LiteralPath $logFile -Force | Out-Null
    $transcriptStarted = $true
    Write-Host "Release build started: $timestamp"

    # cat.py owns the version; -Version is only an assertion against it.
    $catSource = Get-Content -LiteralPath (Join-Path $projectRoot 'cat.py') -Encoding utf8 -Raw
    $versionMatch = [regex]::Match($catSource, "(?m)^__version__\s*=\s*'([^']+)'")
    if (-not $versionMatch.Success) {
        throw "Could not read __version__ from cat.py."
    }
    $codeVersion = $versionMatch.Groups[1].Value
    if ($Version -and $Version -ne $codeVersion) {
        throw "Version mismatch: -Version is '$Version' but cat.py __version__ is '$codeVersion'. Update cat.py (or drop -Version)."
    }
    $Version = $codeVersion

    Write-Host "Version: $Version (from cat.py __version__)"
    Write-Host "Python: $python"

    if (Test-Path -LiteralPath $manifestFile) {
        Remove-Item -LiteralPath $manifestFile -Force
        Write-Host 'Removed stale release manifest.'
    }

    $runningClaudeCat = @(Get-Process ClaudeCat -ErrorAction SilentlyContinue)
    if ($runningClaudeCat) {
        $runningIds = ($runningClaudeCat.Id -join ', ')
        throw "ClaudeCat is already running (PID: $runningIds). Close it before a release build."
    }

    Write-Host 'Step 1/8: Python business-logic tests'
    & $python -m unittest test_logic.py
    if ($LASTEXITCODE -ne 0) { throw "Python tests failed with exit code $LASTEXITCODE." }
    $verification += 'python-tests'

    Write-Host 'Step 2/8: Frontend JavaScript syntax and policy routing'
    & node --check frontend\chat.js
    if ($LASTEXITCODE -ne 0) { throw "JavaScript check failed with exit code $LASTEXITCODE." }
    & node tools\test_frontend_policy.js
    if ($LASTEXITCODE -ne 0) { throw "Frontend policy test failed with exit code $LASTEXITCODE." }
    $verification += 'frontend-js'

    Write-Host 'Step 3/8: PyInstaller onedir build'
    & $python -m PyInstaller ClaudeCat.spec --clean -y
    if ($LASTEXITCODE -ne 0) { throw "PyInstaller failed with exit code $LASTEXITCODE." }
    if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) {
        throw "Packaged executable was not created: $executable"
    }
    $verification += 'pyinstaller-onedir'

    Write-Host 'Step 4/8: Packaged company deployment check'
    New-Item -ItemType Directory -Path $checkDirectory -Force | Out-Null
    $originalLocalAppData = $env:LOCALAPPDATA
    try {
        $env:LOCALAPPDATA = $checkDirectory
        & $executable --deployment-check
        if ($LASTEXITCODE -ne 0) { throw "Deployment check failed with exit code $LASTEXITCODE." }
    } finally {
        $env:LOCALAPPDATA = $originalLocalAppData
    }
    $verification += 'company-deployment'

    Write-Host 'Step 5/8: Packaged document formats'
    & $python verify_packaged_documents.py $executable
    if ($LASTEXITCODE -ne 0) { throw "Document verification failed with exit code $LASTEXITCODE." }
    $verification += 'pdf-docx-pptx-xlsx'

    Write-Host 'Step 6/8: Packaged document workflow'
    & $python verify_packaged_workflow.py $executable
    if ($LASTEXITCODE -ne 0) { throw "Workflow verification failed with exit code $LASTEXITCODE." }
    $verification += 'document-workflow'

    Write-Host 'Step 7/8: Release-content policy'
    # Management files, source policy, and the build-side deck/illustration
    # generators must never ship inside dist. (Keep this file ASCII-only:
    # PowerShell 5.1 reads a BOM-less .ps1 as ANSI and mangles non-ASCII.)
    $forbidden = @(Get-ChildItem -LiteralPath $payloadDirectory -File -Recurse | Where-Object {
        $_.Name -match '^(feature-policy|company-defaults|illustration-prompts)\.json$' -or
        $_.Name -match 'feature[_-]policy[_-]editor|open-feature-policy-editor' -or
        $_.Name -match '^(sop-deck-gen|gen-illustrations)\.js$'
    })
    if ($forbidden) {
        throw "Management or source-policy files leaked into dist: $($forbidden.FullName -join ', ')"
    }
    $verification += 'release-content'

    Write-Host 'Step 8/8: Packaged GUI startup smoke'
    $guiProcess = $null
    $originalLocalAppData = $env:LOCALAPPDATA
    try {
        $env:LOCALAPPDATA = $checkDirectory
        $guiLog = Join-Path $checkDirectory 'ClaudeCat\claudecat.log'
        $guiProcess = Start-Process -FilePath $executable -WorkingDirectory $payloadDirectory -PassThru
        # "Process still alive" is not evidence the pet started: the main thread
        # parks in serve_main_thread() waiting for an open request, so a Tk side
        # that silently degraded would still pass a liveness-only check. Require
        # the Tk thread's own startup line (and the version it reports), and
        # fail on any crash it logs.
        $expectedStart = "started: version=$Version"
        $startedLogged = $false
        $deadline = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $deadline) {
            $guiProcess.Refresh()
            if ($guiProcess.HasExited) {
                throw "Packaged GUI exited early with code $($guiProcess.ExitCode). See $guiLog"
            }
            $logText = ''
            if (Test-Path -LiteralPath $guiLog -PathType Leaf) {
                try {
                    $logText = Get-Content -LiteralPath $guiLog -Encoding utf8 -Raw -ErrorAction Stop
                } catch {
                    $logText = ''   # mid-write; retry on the next tick
                }
            }
            if ($logText) {
                if ($logText -match 'crashed') {
                    throw "Packaged GUI logged a crash. See $guiLog"
                }
                if ($logText.Contains($expectedStart)) {
                    $startedLogged = $true
                    break
                }
            }
            Start-Sleep -Milliseconds 500
        }
        if (-not $startedLogged) {
            throw "Packaged GUI never logged '$expectedStart' within 30s. See $guiLog"
        }
        Write-Host "QA_RESULT|STATUS:PASS|EXPECTED:$expectedStart|ACTUAL:logged by packaged Tk thread"
        $verification += 'gui-smoke'
    } finally {
        $env:LOCALAPPDATA = $originalLocalAppData
        $testProcessIds = @()
        if ($null -ne $guiProcess) { $testProcessIds += $guiProcess.Id }
        $testProcessIds += @(Get-Process ClaudeCat -ErrorAction SilentlyContinue |
            ForEach-Object { $_.Id })
        foreach ($processId in @($testProcessIds | Select-Object -Unique)) {
            try {
                Stop-Process -Id $processId -Force -ErrorAction Stop
            } catch {
                if (Get-Process -Id $processId -ErrorAction SilentlyContinue) { throw }
            }
            Wait-Process -Id $processId -ErrorAction SilentlyContinue
        }
    }

    # The user SOP deck is optional: it is generated locally and not kept in Git.
    if (Test-Path -LiteralPath $userSopSource -PathType Leaf) {
        Write-Host 'Adding user SOP to release payload'
        Copy-Item -LiteralPath $userSopSource -Destination $userSopTarget -Force
        $sourceSopHash = (Get-FileHash -LiteralPath $userSopSource -Algorithm SHA256).Hash
        $targetSopHash = (Get-FileHash -LiteralPath $userSopTarget -Algorithm SHA256).Hash
        if ($sourceSopHash -ne $targetSopHash) {
            throw 'Copied user SOP did not match its source file.'
        }
        $verification += 'user-sop'
    } else {
        Write-Host 'User SOP not found; continuing without it'
    }
    Write-Host 'Release verification passed.'
} catch {
    $failure = $_
    Write-Host "Release build failed: $($_.Exception.Message)"
} finally {
    foreach ($generatedSource in $generatedSources) {
        if (Test-Path -LiteralPath $generatedSource -PathType Leaf) {
            try {
                Remove-Item -LiteralPath $generatedSource -Force
                Write-Host "Removed generated source: $generatedSource"
            } catch {
                if ($null -eq $failure) { $failure = $_ }
                Write-Host "Failed to remove generated source: $generatedSource"
            }
        }
    }
    if (Test-Path -LiteralPath $checkDirectory) {
        try {
            Remove-Item -LiteralPath $checkDirectory -Recurse -Force
        } catch {
            if ($null -eq $failure) { $failure = $_ }
            Write-Host "Failed to remove release-check directory: $checkDirectory"
        }
    }
    if ($transcriptStarted) { Stop-Transcript | Out-Null }
}

if ($null -ne $failure) { throw $failure }

$policyPath = Join-Path $projectRoot 'feature-policy.json'
$deploymentPath = Join-Path $projectRoot 'company-defaults.json'
$policyDocument = Get-Content -LiteralPath $policyPath -Raw -Encoding utf8 | ConvertFrom-Json
$deploymentDocument = Get-Content -LiteralPath $deploymentPath -Raw -Encoding utf8 | ConvertFrom-Json
$disabledFeatures = @($policyDocument.features.PSObject.Properties |
    Where-Object { $_.Value -eq $false } | ForEach-Object { $_.Name })
$models = @([string]$deploymentDocument.llm.model) +
    @($deploymentDocument.llm.fallback_models | ForEach-Object { [string]$_ }) +
    @($deploymentDocument.llm.endpoints | ForEach-Object { [string]$_.model })
$models = @($models | Where-Object { $_ } | Select-Object -Unique)
$payloadFiles = @(Get-ChildItem -LiteralPath $payloadDirectory -File -Recurse)
$gitCommit = (& git rev-parse HEAD).Trim()
$gitDirty = [bool]@(& git status --porcelain)

$manifest = [ordered]@{
    product = 'ClaudeCat'
    version = $Version
    built_at = (Get-Date).ToUniversalTime().ToString('o')
    git_commit = $gitCommit
    git_dirty = $gitDirty
    feature_policy_sha256 = (Get-FileHash -LiteralPath $policyPath -Algorithm SHA256).Hash.ToLowerInvariant()
    disabled_features = $disabledFeatures
    company_deployment_sha256 = (Get-FileHash -LiteralPath $deploymentPath -Algorithm SHA256).Hash.ToLowerInvariant()
    allowed_model_count = $models.Count
    executable_sha256 = (Get-FileHash -LiteralPath $executable -Algorithm SHA256).Hash.ToLowerInvariant()
    payload_file_count = $payloadFiles.Count
    payload_size_bytes = [long](($payloadFiles | Measure-Object -Property Length -Sum).Sum)
    verification = $verification
    build_log = "build/release-logs/$([IO.Path]::GetFileName($logFile))"
    build_log_sha256 = (Get-FileHash -LiteralPath $logFile -Algorithm SHA256).Hash.ToLowerInvariant()
}
# Set-Content -Encoding utf8 writes a BOM on PowerShell 5.1, and a BOM makes
# json.load() (and most non-Windows JSON readers) fail. Write UTF-8 without one.
$manifestJson = $manifest | ConvertTo-Json -Depth 5
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($manifestFile, $manifestJson, $utf8NoBom)

Write-Host "Release completed: $executable"
Write-Host "Manifest: $manifestFile"
Write-Host "Build log: $logFile"
