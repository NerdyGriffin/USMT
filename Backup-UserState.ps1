#Requires -Version 5.1
<#
.SYNOPSIS
    Captures USMT user state (scanstate) from the local machine or a remote one.

.DESCRIPTION
    Config-driven backup pipeline for the USMT toolkit. Behavior comes from
    Config\Settings.psd1 and an optional -JobConfig; any parameter below overrides
    its configured value for this run (parameter > job > global > default).

    Local is the default: with no -SourceComputer the local machine is captured.
    Supplying -SourceComputer activates the remote (PSRemoting) path - scanstate
    still runs ON the source machine, and the store is transferred per the
    configured TransferMethod (see the transfer abstraction in DESIGN.md).

    scanstate never writes into the durable store directly. A local capture to
    a Local store goes to a unique folder under <MigStoreLocalPath>\.staging and
    replaces the store only when the capture is usable (exit 0 or 3). On a
    failed capture the existing store is left untouched and the scanstate logs
    are kept in <MigStoreLocalPath>\<StoreName>.failed\<timestamp>.

    scanstate always runs with /o /vsc /localonly /c and the configured verbosity.
    Exclude-rule XMLs (global DefaultExcludeRules plus any job/parameter
    ExcludeRules) are validated and applied at capture.

.PARAMETER SourceComputer
    Machine to capture from. Omit (or use the local name) to capture locally.

.PARAMETER Users
    'All' (default) captures every local profile. An explicit list
    (e.g. 'CONTOSO\jsmith','CONTOSO\ajones') restricts capture to those users
    via scanstate /ue:*\* + /ui:<user>.

.PARAMETER ExcludeRules
    Exclude-rule XML file names (from ExcludeRules\) to apply in addition to the
    global DefaultExcludeRules.

.PARAMETER SkipStaleProfileDays
    Opt-in: skip profiles not logged into within N days (scanstate /uel:N).
    0 (default) captures all users, including dormant ones.

.PARAMETER MigStoreName
    Store subfolder name. Defaults to the source computer name.

.PARAMETER MigStoreMode
    'Local' or 'Network' - overrides the configured store mode.

.PARAMETER MigStoreLocalPath
    Local store root override.

.PARAMETER MigStoreNetworkPath
    UNC store root override (required when the effective mode is Network).

.PARAMETER UsmtBinPath
    Directory holding the amd64 USMT binaries (override).

.PARAMETER LogRoot
    Transcript/log directory (override).

.PARAMETER RemoteStagingPath
    Working directory created on the remote machine (override).

.PARAMETER TransferMethod
    'Auto', 'AdminShare', or 'SessionPushPull' (override) for remote store copies.

.PARAMETER Verbosity
    scanstate /v level (override).

.PARAMETER JobConfig
    Path to a <name>.Migration.psd1 job file.

.PARAMETER Credential
    Credential for the remote PSSession. Defaults to the caller's Kerberos token.

.EXAMPLE
    .\Backup-UserState.ps1
    Captures all local profiles into the configured store.

.EXAMPLE
    .\Backup-UserState.ps1 -SourceComputer PC-OLD
    Captures all profiles on PC-OLD via PSRemoting.

.EXAMPLE
    .\Backup-UserState.ps1 -JobConfig .\Config\pc-old.Migration.psd1
    Runs a saved job definition.
#>
[CmdletBinding(SupportsShouldProcess)]
param (
    [string]$SourceComputer,

    [string[]]$Users,

    [string[]]$ExcludeRules,

    [int]$SkipStaleProfileDays,

    [string]$MigStoreName,

    [ValidateSet('Local', 'Network')]
    [string]$MigStoreMode,

    [string]$MigStoreLocalPath,

    [string]$MigStoreNetworkPath,

    [string]$UsmtBinPath,

    [string]$LogRoot,

    [string]$RemoteStagingPath,

    [ValidateSet('Auto', 'AdminShare', 'SessionPushPull')]
    [string]$TransferMethod,

    [int]$Verbosity,

    [string]$JobConfig,

    [System.Management.Automation.PSCredential]$Credential
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region Load modules
$moduleDir = Join-Path $PSScriptRoot 'Modules'
Import-Module (Join-Path $moduleDir 'UsmtConfig.psm1')  -Force
Import-Module (Join-Path $moduleDir 'UsmtLogging.psm1') -Force
Import-Module (Join-Path $moduleDir 'UsmtCore.psm1')    -Force
#endregion

#region Resolve configuration
$resolveParams = @{ Parameters = $PSBoundParameters }
if ($PSBoundParameters.ContainsKey('JobConfig') -and $JobConfig) {
    $resolveParams['JobConfigPath'] = $JobConfig
}
$config = Resolve-UsmtConfiguration @resolveParams

$sourceComputer = [string]$config.SourceComputer
$isLocal        = Test-UsmtLocalComputer -ComputerName $sourceComputer
$subjectLabel   = if ($isLocal) { $env:COMPUTERNAME } else { $sourceComputer }

# Store subfolder name defaults to the subject machine name.
$storeName = [string]$config.MigStoreName
if ([string]::IsNullOrWhiteSpace($storeName)) {
    $storeName = $subjectLabel
}

# Durable store path (where the store ultimately lives).
if ($config.MigStoreMode -eq 'Network') {
    if ([string]::IsNullOrWhiteSpace([string]$config.MigStoreNetworkPath)) {
        throw "MigStoreMode is 'Network' but MigStoreNetworkPath is not set. Set it in Config\Settings.psd1 or pass -MigStoreNetworkPath."
    }
    $storeRoot = [string]$config.MigStoreNetworkPath
} else {
    $storeRoot = [string]$config.MigStoreLocalPath
}
$storePath = Join-Path $storeRoot $storeName

# Working path (where scanstate actually writes; local to the subject machine).
$localStaged   = $false
$stagingRoot   = $null
$failedLogPath = $null
if (-not $isLocal) {
    $workPath = Join-Path (Join-Path $config.RemoteStagingPath 'MigStore') $storeName
} elseif ($config.MigStoreMode -eq 'Network') {
    # Local subject, network store: stage locally, then upload.
    $workPath = Join-Path $config.MigStoreLocalPath $storeName
} else {
    if ($storeName -ieq '.staging') {
        throw "MigStoreName '.staging' is reserved for in-progress local captures. Choose another store name."
    }
    # Local subject, local store: capture into a unique staging folder on the
    # store's own volume, then swap it into place only if the capture is usable.
    # scanstate /o must never write into the durable store directly - a failed
    # capture would destroy a previously-good store.
    $localStaged   = $true
    $runStamp      = Get-Date -Format FileDateTime
    $stagingRoot   = Join-Path $storeRoot '.staging'
    $workPath      = Join-Path $stagingRoot ('{0}.{1}-{2}' -f $storeName, $runStamp, [guid]::NewGuid().ToString('N').Substring(0, 8))
    $failedLogPath = Join-Path (Join-Path $storeRoot "$storeName.failed") $runStamp
}

# Resolve and validate exclude-rule XMLs (fail fast on a bad rule file).
$excludeXmlPaths = @()
foreach ($ruleName in @($config.EffectiveExcludeRules)) {
    if (-not $ruleName) { continue }
    $rulePath = Join-Path (Join-Path $config.RepoRoot 'ExcludeRules') $ruleName
    Test-UsmtXmlFile -Path $rulePath | Out-Null
    $excludeXmlPaths += $rulePath
}

# Normalize the user selection: 'All' (the default) means capture everyone.
$includeUser = @()
$usersValue = $config.Users
if ($usersValue) {
    $usersArr = @($usersValue)
    if (-not ($usersArr.Count -eq 1 -and $usersArr[0] -ieq 'All')) {
        $includeUser = $usersArr
    }
}
#endregion

Start-UsmtLog -ScriptName 'Backup-UserState' -LogRoot $config.LogRoot -ComputerName $subjectLabel | Out-Null

try {
    Write-Log "Backup starting for '$subjectLabel'." 'INFO'
    Write-Log "  Store        : $storePath" 'INFO'
    Write-Log "  Working path : $workPath" 'INFO'
    Write-Log "  Mode         : $($config.MigStoreMode) (local subject: $isLocal)" 'INFO'
    if ($includeUser.Count -gt 0) {
        Write-Log "  Users        : $($includeUser -join ', ')" 'INFO'
    } else {
        Write-Log "  Users        : All local profiles" 'INFO'
    }
    if ($excludeXmlPaths.Count -gt 0) {
        Write-Log "  ExcludeRules : $((@($config.EffectiveExcludeRules)) -join ', ')" 'INFO'
    }

    if (-not $PSCmdlet.ShouldProcess($subjectLabel, 'Run USMT ScanState and store user state')) {
        return
    }

    # Ensure the durable store root exists (single-hop, caller identity).
    if (-not (Test-Path -LiteralPath $storeRoot)) {
        New-Item -Path $storeRoot -ItemType Directory -Force | Out-Null
    }

    # Staging folders left by an interrupted run are reported, never deleted
    # here: one may belong to another capture that is still running.
    if ($localStaged -and (Test-Path -LiteralPath $stagingRoot)) {
        $leftover = @(Get-ChildItem -LiteralPath $stagingRoot -Directory -Force)
        if ($leftover.Count -gt 0) {
            Write-Log "Found $($leftover.Count) leftover staging folder(s) under $stagingRoot from earlier runs. If no other backup is running they can be deleted." 'WARN'
        }
    }

    # Set while the staging folder holds something not yet safely elsewhere (a
    # usable capture that could not be published, failure logs that could not
    # be archived, or the logs of a capture that was interrupted before it
    # returned an exit code), so the cleanup below keeps it instead of deleting it.
    $keepStaging = $false
    # True from the moment scanstate is started until its result is classified.
    $captureUnclassified = $false

    # scanstate leaves only its own destination out of the scan. The published
    # store now lives outside that destination, so exclude the store folders
    # under the root for this run; otherwise a root inside a migrated folder
    # (e.g. Documents) would have the existing store captured into the new one
    # on every run. Only store folders are excluded, never the root as a whole,
    # so user data that lives beside the stores is still captured.
    $storeExcludeXml = $null
    if ($localStaged) {
        if (-not (Test-Path -LiteralPath $stagingRoot)) {
            New-Item -Path $stagingRoot -ItemType Directory -Force | Out-Null
        }
        $candidate = "$workPath.exclude.xml"
        if (New-UsmtStoreExcludeXml -StoreRoot $storeRoot -StoreName $storeName -Path $candidate) {
            $storeExcludeXml = $candidate
            Test-UsmtXmlFile -Path $storeExcludeXml | Out-Null
            $excludeXmlPaths += $storeExcludeXml
            Write-Log "Excluding existing migration stores under $storeRoot from the capture." 'INFO'
        }
    }

    $session = New-UsmtSession -ComputerName $sourceComputer -Credential $Credential
    try {
        if ($session) {
            Write-Log "Connected to '$sourceComputer' via PSRemoting." 'INFO'
        }

        # Stage binaries + exclude XMLs on the subject machine.
        $staged = Copy-UsmtBinary -Session $session -BinPath $config.UsmtBinPath `
            -StagingPath $config.RemoteStagingPath -ExcludeXmlPath $excludeXmlPaths

        # Capture. Keep staging from here until the outcome is dealt with: if the
        # run is interrupted (Ctrl+C) or scanstate never returns an exit code,
        # staging holds the only copy of the scanstate logs.
        if ($localStaged) {
            $keepStaging = $true
            $captureUnclassified = $true
        }
        $scanExit = Invoke-UsmtScanState -Session $session -BinPath $staged.BinPath `
            -StorePath $workPath -ExcludeXmlPath $staged.ExcludeXmlPath `
            -Verbosity $config.Verbosity -IncludeUser $includeUser `
            -SkipStaleProfileDays $config.SkipStaleProfileDays

        # Classify the scanstate result. With /c, code 3 (USMT_WOULD_HAVE_FAILED)
        # means the capture completed but some non-fatal errors were skipped - a
        # usable store, not a failure. Only other non-zero codes are fatal.
        $scanDisposition = Get-UsmtExitDisposition -ExitCode $scanExit
        $captureUnclassified = $false
        # Where the scanstate logs of a failed run end up: beside the store for a
        # staged local capture, in the store folder itself otherwise.
        $failureLogLocation = if ($localStaged) { $failedLogPath } else { $storePath }
        switch ($scanDisposition) {
            'Success' {
                Write-Log "scanstate completed successfully." 'SUCCESS'
            }
            'CompletedWithSkips' {
                Write-Log "scanstate returned exit code 3: the capture completed, but /c skipped one or more non-fatal errors (e.g. locked or ACL-protected files). Review scan_all.log in $storePath to see what was skipped." 'WARN'
            }
            default {
                Write-Log "scanstate returned exit code $scanExit; transferring logs for diagnosis, then failing." 'ERROR'
            }
        }

        # Bring results to the durable store. On a usable capture
        # (Success/CompletedWithSkips) publish the whole store; on failure keep
        # ONLY the diagnostic logs, so a partial/unusable capture never overwrites
        # a previously-good store's payload (USMT\USMT.MIG) - the logs still come
        # back for diagnosis.
        if ($localStaged) {
            # Local subject, local store: the capture sits in an isolated staging
            # folder and the durable store has not been touched yet.
            if ($scanDisposition -eq 'Failure') {
                Write-Log "scanstate failed; the existing store (if any) at $storePath is untouched. Copying diagnostic logs to $failedLogPath ..." 'INFO'
                # Staging is still kept here, until the logs are safely archived:
                # if the copy fails or throws, it holds the only copy of them.
                try {
                    $rc = Copy-MigStore -Direction 'Upload' -WorkPath $workPath -StorePath $failedLogPath `
                        -File @('scan_all.log', 'list_all.log', 'prog_all.log', 'MigLog.xml')
                    if (-not (Test-UsmtRobocopyOk -ExitCode $rc)) {
                        throw "robocopy failed (exit $rc) copying diagnostic logs to '$failedLogPath'. scanstate itself returned exit code $scanExit; the existing store was not modified."
                    }
                } catch {
                    Write-Log "The diagnostic logs could not be copied to $failedLogPath. They have been kept, with the failed capture, at $workPath." 'ERROR'
                    throw
                }
                $keepStaging = $false
            } else {
                Write-Log "Publishing the capture to $storePath ..." 'INFO'
                try {
                    Publish-UsmtLocalStore -StagingPath $workPath -StorePath $storePath
                } catch {
                    $keepStaging = Test-Path -LiteralPath $workPath
                    if ($keepStaging) {
                        Write-Log "The capture succeeded but could not be published. It has been kept at $workPath." 'ERROR'
                    }
                    throw
                }
                $keepStaging = $false
                Write-Log "Store published." 'SUCCESS'
            }
        } elseif ($session -or ($workPath -ne $storePath)) {
            if ($scanDisposition -eq 'Failure') {
                Write-Log "scanstate failed; transferring diagnostic logs only (not the payload) to $storePath ..." 'INFO'
                $rc = Copy-MigStore -Direction 'Upload' -Session $session -ComputerName $sourceComputer `
                    -WorkPath $workPath -StorePath $storePath -TransferMethod $config.TransferMethod `
                    -File @('scan_all.log', 'list_all.log', 'prog_all.log', 'MigLog.xml')
            } else {
                Write-Log "Transferring store to $storePath ..." 'INFO'
                $rc = Copy-MigStore -Direction 'Upload' -Session $session -ComputerName $sourceComputer `
                    -WorkPath $workPath -StorePath $storePath -TransferMethod $config.TransferMethod
            }
            if (-not (Test-UsmtRobocopyOk -ExitCode $rc)) {
                $what = if ($scanDisposition -eq 'Failure') { 'diagnostic logs' } else { 'the store' }
                throw "robocopy failed (exit $rc) copying $what to '$storePath'."
            }
            Write-Log "Transfer complete." 'SUCCESS'
        }

        # A genuine failure means no usable store was produced. Codes 0 and 3 both
        # leave a usable store (3 = some non-fatal items skipped by /c).
        if ($scanDisposition -eq 'Failure') {
            throw "scanstate returned exit code $scanExit on '$subjectLabel'; no usable store was produced. Review scan_all.log in $failureLogLocation."
        }

        Write-Log "Backup complete. Store: $storePath" 'SUCCESS'
    } finally {
        if ($session) {
            Remove-PSSession $session
        }
        # Remove this run's staging folder (a failed or aborted capture; after a
        # publish it is already gone). Best effort: a cleanup problem must not
        # mask the real outcome of the run.
        if ($captureUnclassified -and (Test-Path -LiteralPath $workPath)) {
            try {
                Write-Log "The capture stopped before scanstate returned a result. The existing store (if any) is untouched; the partial capture and its logs have been kept at $workPath. Delete that folder once you have reviewed the logs." 'WARN'
            } catch {
                Write-Verbose "Could not log the retained staging path: $($_.Exception.Message)"
            }
        }
        if ($localStaged -and -not $keepStaging -and (Test-Path -LiteralPath $workPath)) {
            try {
                Remove-Item -LiteralPath $workPath -Recurse -Force -ErrorAction Stop
            } catch {
                Write-Log "Could not remove the staging folder $workPath ($($_.Exception.Message)). Delete it by hand." 'WARN'
            }
        }
        if ($storeExcludeXml -and (Test-Path -LiteralPath $storeExcludeXml)) {
            Remove-Item -LiteralPath $storeExcludeXml -Force -ErrorAction SilentlyContinue
        }
        # The shared .staging root itself is deliberately left in place, even
        # when empty: another capture may be about to write into it, and deleting
        # it here would make that run fail during setup.
    }
} finally {
    Stop-UsmtLog
}

# Reached only on the success path (a thrown error propagates out before here and
# terminates the script non-zero). Set a clean exit code so a benign robocopy
# result (e.g. exit 1 = "files copied") left in $LASTEXITCODE cannot be mistaken
# for failure by an automated caller.
exit 0
