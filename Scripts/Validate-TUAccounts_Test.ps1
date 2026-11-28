<#
.SYNOPSIS
TEST version of Validate-TUAccounts.ps1. Picks and LOCKS TU accounts from a centralised Azure Blob container so parallel pipelines never get the same account.

.DESCRIPTION
Instead of reading configs\LE-TA.json, TU accounts are read from a central storage container (default: tuaccounts).
Each account is a blob:
    <account>_Unlocked.json   -> free to use   (content: { "Account_ID": "<upn>" })
    <account>_Locked.json     -> in use by a pipeline

For every app in AppsPublishList.json the script:
  1. picks an *_Unlocked.json account that also has no VM assigned in Citrix,
  2. claims it atomically (blob lease) so two builds can never take the same account,
  3. renames it to *_Locked.json,
  4. stamps TUAccountName on the app.
Each *_Locked.json blob is stamped with metadata (LockedByJob / LockedByBuild / LockedAt), so
Unlock-TUAccounts_Test.ps1 (Verify App Installation stage of the execute pipeline) can find the accounts of a build
directly in the container - no local file is needed.

If anything fails after accounts were locked, they are released again before the script exits.

.EXAMPLE
    .\Validate-TUAccounts_Test.ps1 -CitrixCustomerId <id> -citrixClientId <id>

.NOTES
    FileName:    Validate-TUAccounts_Test.ps1
    Based on:    Validate-TUAccounts.ps1 (original left untouched)
    Required environment (set by Jenkins):
        SA_SECRET (or PROD_SA_SECRET)   storage account access key  - never hardcode it
        ARCHIVESTORAGEACCOUNTNAME       storage account name
        TUACCOUNTCONTAINERNAME          container name (optional, default 'tuaccounts')
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$CitrixCustomerId,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$citrixClientId,

    [ValidateNotNullOrEmpty()]
    [string]$citrixPassword = $env:citrixPassword,

    [string]$StorageAccountName = $env:ARCHIVESTORAGEACCOUNTNAME,

    [string]$ContainerName = $env:TUACCOUNTCONTAINERNAME,

    [string]$StorageAccountAccessKey = $env:SA_SECRET
)
Import-Module "$($env:WORKSPACE)/Scripts/CitrixConnect.psm1"
Import-Module (Join-Path $PSScriptRoot "TUAccountStorage_Test.psm1") -Force   # az CLI based blob helpers (Az.Storage cmdlets fail on the agents)

if (-not $StorageAccountName -or -not $StorageAccountAccessKey) {
    Write-Host "PS_ERROR_DESC= Storage account name / access key not provided for the TU account container."
    exit 1
}

function Validate-VMAssignment {
    param ([string]$TU_account)
    # Number of machines already assigned to the user in Citrix
    return (Get-BrokerMachine -AssociatedUserName $TU_account | Measure-Object).Count
}

# Construct path for AppsPublishList.json file created in previous stage
$AppsPublishListFileName = "AppsPublishList.json"
$AppsPublishListFilePath = Join-Path -Path (Join-Path -Path $env:BUILD_ARTIFACTSTAGINGDIRECTORY -ChildPath "AppsPublishList") -ChildPath $AppsPublishListFileName

#Fetch the Count of apps to be deployed on intune
$AppsPublishList = Get-Content -Path $AppsPublishListFilePath | ConvertFrom-Json
$AppDeployCount = ($AppsPublishList | Measure-Object).Count

Initialize-TUStorage -AccountName $StorageAccountName -AccountKey $StorageAccountAccessKey

Write-Host "Fetching free TU accounts from container '$ContainerName' on '$StorageAccountName'"
$UnlockedBlobs = @(Get-TUBlobs -Container $ContainerName -Suffix '_Unlocked.json')
Write-Host "Unlocked account files found: $($UnlockedBlobs.Count)"

# Random order -> parallel builds start at different accounts and collide less
if ($UnlockedBlobs.Count -gt 1) { $UnlockedBlobs = @($UnlockedBlobs | Get-Random -Count $UnlockedBlobs.Count) }

# Read the account name of every free account file
$Candidates = @()
foreach ($blob in $UnlockedBlobs) {
    try {
        $account = (Get-TUBlobText -Container $ContainerName -Name $blob.Name | ConvertFrom-Json).Account_ID
        if ($account) { $Candidates += [PSCustomObject]@{ BlobName = $blob.Name; Account = $account } }
        else { Write-Warning "No Account_ID inside $($blob.Name), skipping." }
    }
    catch { Write-Warning "Cannot read $($blob.Name): $($_.Exception.Message)" }
}

# Connect to Citrix Cloud
Connect-Citrix

#Lock one account per app
$LockedAccounts = @()
foreach ($cand in $Candidates) {
    if ($LockedAccounts.Count -ge $AppDeployCount) { break }

    try {
        $account = $cand.Account

        # Account may be marked Unlocked but still own a VM (stale) -> never hand it out
        if ((Validate-VMAssignment -TU_account $account) -ne 0) {
            Write-Host "  $account is Unlocked but already has a VM assigned in Citrix, skipping."
            continue
        }

        $lockedName = Lock-TUBlob -Container $ContainerName -UnlockedName $cand.BlobName -Metadata @("LockedByJob=$($env:JOB_NAME)", "LockedByBuild=$($env:BUILD_NUMBER)", "LockedAt=$((Get-Date).ToString('s'))")
        if ($lockedName) {
            $LockedAccounts += [PSCustomObject]@{
                TUAccount      = $account
                LockedBlobName = $lockedName
                LockedByJob    = $env:JOB_NAME
                LockedByBuild  = $env:BUILD_NUMBER
                LockedAt       = (Get-Date).ToString('s')
            }
        }
    }
    catch { Write-Warning "Skipping $($cand.BlobName): $($_.Exception.Message)" }
}

Write-Host "Tu account Validation completed.."
Write-Host "Total accounts locked for this build: $($LockedAccounts.Count)"
Write-Host "Total Apps to be assigned : $AppDeployCount"

if ($LockedAccounts.Count -eq 0) {
    Write-Host "PS_ERROR_DESC= Aborting Pipeline. Error: All TU accounts are busy."
    exit 1
}

try {
    #Set the TU account to the AppsPublishList.json for each App
    $queue = [System.Collections.Queue]::new(@($LockedAccounts))
    foreach ($App in $AppsPublishList) {
        Write-Host "[Setting TU account for App: $($App.IntuneAppName)]"
        if ($queue.Count -gt 0) {
            $entry = $queue.Dequeue()
            $App | Add-Member -MemberType NoteProperty -Name "TUAccountName" -Value $entry.TUAccount -Force
            Write-Host "$($App.IntuneAppName) will be mapped to Test account: $($entry.TUAccount)"
        }
        else {
            Write-Host "Skipping: No TU account available for $($App.IntuneAppName) !"
        }
        Write-Host "[Assignation Completed for $($App.IntuneAppName)]"
    }

    # Save the updated JSON back to the file
    Write-Host "Updated the AppPublishList.json with the TU test accounts for each app!"
    $AppPublihFinal = $AppsPublishList | Where-Object { $null -ne $_.TUAccountName }
    ConvertTo-Json -InputObject @($AppPublihFinal) -Depth 10 | Set-Content $AppsPublishListFilePath
}
catch {
    # Do not leave accounts locked if this build cannot use them
    Write-Warning "Releasing the accounts locked by this build..."
    foreach ($l in $LockedAccounts) { $null = Unlock-TUBlob -Container $ContainerName -LockedName $l.LockedBlobName }
    Write-Host "PS_ERROR_DESC= Aborting Pipeline. Error: Failed to assign TU accounts to the AppsPublishList.json File: $_"
    exit 1
}
