<#
.SYNOPSIS
Blob helpers for the centralised TU account container, implemented with the Azure CLI (az).

.DESCRIPTION
Az.Storage cmdlets (Get-AzStorageBlob ...) fail on the agents with
  "Method not found: ... Azure.Storage.Blobs.Specialized.BlobBaseClient.GetProperties"
(assembly version conflict inside the PowerShell session). `az` runs as a separate process, so it cannot conflict.

The storage key is passed through the AZURE_STORAGE_KEY environment variable (never on the command line).
#>

function Invoke-Az {
    param([Parameter(Mandatory)][string[]]$AzArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'   # native stderr must not become a terminating error
    try {
        $out = & az @AzArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    [PSCustomObject]@{ ExitCode = $code; Output = (($out | ForEach-Object { "$_" }) -join "`n").Trim() }
}

function Initialize-TUStorage {
    param([Parameter(Mandatory)][string]$AccountName, [Parameter(Mandatory)][string]$AccountKey)
    $env:AZURE_STORAGE_ACCOUNT = $AccountName
    $env:AZURE_STORAGE_KEY     = $AccountKey
    Remove-Item Env:\AZURE_STORAGE_CONNECTION_STRING, Env:\AZURE_STORAGE_SAS_TOKEN -ErrorAction SilentlyContinue
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw "Azure CLI (az) not found on this agent." }
}

# Returns objects { Name; Metadata } for blobs whose name ends with $Suffix
function Get-TUBlobs {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Suffix)
    $r = Invoke-Az -AzArgs @('storage','blob','list','--container-name',$Container,'--include','m','--num-results','*','--auth-mode','key','-o','json')
    if ($r.ExitCode -ne 0) { throw "az storage blob list failed: $($r.Output)" }
    $items = $r.Output | ConvertFrom-Json
    @($items | Where-Object { $_.name -like "*$Suffix" } | ForEach-Object {
        [PSCustomObject]@{ Name = $_.name; Metadata = $_.metadata }
    })
}

function Get-TUBlobText {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Name)
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        $r = Invoke-Az -AzArgs @('storage','blob','download','--container-name',$Container,'--name',$Name,'--file',$tmp,'--overwrite','true','--no-progress','--auth-mode','key','-o','none')
        if ($r.ExitCode -ne 0) { throw "az storage blob download failed for ${Name}: $($r.Output)" }
        Get-Content -Path $tmp -Raw
    }
    finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

function Send-TUBlobText {
    param([string]$Container, [string]$Name, [string]$Text, [string[]]$Metadata = @())
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
        $a = @('storage','blob','upload','--container-name',$Container,'--name',$Name,'--file',$tmp,'--overwrite','true','--no-progress','--auth-mode','key','-o','none')
        if ($Metadata.Count -gt 0) { $a += '--metadata'; $a += $Metadata }
        $r = Invoke-Az -AzArgs $a
        if ($r.ExitCode -ne 0) { throw "az storage blob upload failed for ${Name}: $($r.Output)" }
    }
    finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

# Atomically claim <x>_Unlocked.json (blob lease) and turn it into <x>_Locked.json carrying the owner metadata.
# Returns the Locked blob name, or $null when another build already holds / took the account.
function Lock-TUBlob {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$UnlockedName, [string[]]$Metadata = @())

    if ($UnlockedName -notmatch '_Unlocked\.json$') { throw "Blob name '$UnlockedName' does not end with '_Unlocked.json'." }
    $LockedName = $UnlockedName -replace '_Unlocked\.json$', '_Locked.json'

    # The lease is the atomic claim: only ONE caller can hold it
    $l = Invoke-Az -AzArgs @('storage','blob','lease','acquire','--container-name',$Container,'--blob-name',$UnlockedName,'--lease-duration','60','--auth-mode','key','-o','tsv')
    if ($l.ExitCode -ne 0 -or -not $l.Output) { Write-Host "  $UnlockedName is being claimed by another build (or is gone), skipping."; return $null }
    $leaseId = $l.Output.Trim()

    try {
        $text = Get-TUBlobText -Container $Container -Name $UnlockedName
        Send-TUBlobText -Container $Container -Name $LockedName -Text $text -Metadata $Metadata

        $d = Invoke-Az -AzArgs @('storage','blob','delete','--container-name',$Container,'--name',$UnlockedName,'--lease-id',$leaseId,'--auth-mode','key','-o','none')
        if ($d.ExitCode -ne 0) { throw "could not delete $UnlockedName : $($d.Output)" }
        Write-Host "  Account Locked: $UnlockedName -> $LockedName" -ForegroundColor Green
        return $LockedName
    }
    catch {
        Write-Warning "  Failed to lock ${UnlockedName}: $($_.Exception.Message)"
        $null = Invoke-Az -AzArgs @('storage','blob','delete','--container-name',$Container,'--name',$LockedName,'--auth-mode','key','-o','none')
        $null = Invoke-Az -AzArgs @('storage','blob','lease','release','--container-name',$Container,'--blob-name',$UnlockedName,'--lease-id',$leaseId,'--auth-mode','key','-o','none')
        return $null
    }
}

# <x>_Locked.json -> <x>_Unlocked.json (owner metadata dropped). Returns $true on success / already unlocked.
function Unlock-TUBlob {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$LockedName)

    $UnlockedName = $LockedName -replace '_Locked\.json$', '_Unlocked.json'
    $e = Invoke-Az -AzArgs @('storage','blob','exists','--container-name',$Container,'--name',$LockedName,'--auth-mode','key','--query','exists','-o','tsv')
    if ($e.ExitCode -eq 0 -and $e.Output -ne 'true') { Write-Host "  $LockedName not found - already unlocked."; return $true }

    try {
        $text = Get-TUBlobText -Container $Container -Name $LockedName
        Send-TUBlobText -Container $Container -Name $UnlockedName -Text $text
        $d = Invoke-Az -AzArgs @('storage','blob','delete','--container-name',$Container,'--name',$LockedName,'--auth-mode','key','-o','none')
        if ($d.ExitCode -ne 0) { throw "could not delete ${LockedName}: $($d.Output)" }
        Write-Host "  Account Unlocked: $LockedName -> $UnlockedName" -ForegroundColor Green
        return $true
    }
    catch { Write-Warning "  Failed to unlock ${LockedName}: $($_.Exception.Message)"; return $false }
}

Export-ModuleMember -Function Initialize-TUStorage, Get-TUBlobs, Get-TUBlobText, Lock-TUBlob, Unlock-TUBlob
