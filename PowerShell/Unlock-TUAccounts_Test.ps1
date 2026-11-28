<#
.SYNOPSIS
Frees the TU accounts locked by an IAF build: unassigns the smoke-test VMs from the TU users, then flips the account blobs from *_Locked.json back to *_Unlocked.json.

.DESCRIPTION
Counterpart of Validate-TUAccounts_Test.ps1 (which locks the accounts in the Pre-Check stage).
Runs in the "Verify App Installation on VMs" stage of PROD_EXECUTE_LE_TESTSUITE_Test.jenkinsfile.

The accounts of the build are found in the container itself: every *_Locked.json blob carries the metadata
LockedByJob / LockedByBuild written by Validate-TUAccounts_Test.ps1.
Optional extra input: LEVMCreationData_<IAF_JOBNAME>_<IAF_BUILD>.json (VM DeviceName <-> TUAccount) under IAF_BUILD_BINARIESDIRECTORY.

Per locked account:
    1. every Citrix machine assigned to the account (from the VM file AND from a live broker lookup) is unassigned (Remove-BrokerUser)
    2. only if the account has no machine left -> <account>_Locked.json is renamed to <account>_Unlocked.json
    3. if the unassign failed the account stays Locked (so nobody gets an account that still owns a VM) and the script exits 1

The script is idempotent: no locked account for the build / already unlocked accounts are not an error, so it is safe to also call it from a pipeline post{} block.

.EXAMPLE
    .\Unlock-TUAccounts_Test.ps1 -CitrixCustomerId <id> -citrixClientId <id> -IAFBinariesDirectory C:\...\b -IAFJobName <job> -IAFBuild <n>

.NOTES
    FileName:    Unlock-TUAccounts_Test.ps1
    Required environment: PROD_SA_SECRET (or SA_SECRET) = storage key, ARCHIVESTORAGEACCOUNTNAME, citrixPassword
#>
[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)] [ValidateNotNullOrEmpty()] [string]$CitrixCustomerId,
    [Parameter(Mandatory = $true)] [ValidateNotNullOrEmpty()] [string]$citrixClientId,
    [string]$citrixPassword = $env:citrixPassword,

    [string]$IAFBinariesDirectory = $env:IAF_BUILD_BINARIESDIRECTORY,
    [string]$IAFJobName = $env:IAF_JOBNAME,
    [string]$IAFBuild = $env:IAF_BUILD,

    [string]$StorageAccountName = $env:ARCHIVESTORAGEACCOUNTNAME,
    [string]$ContainerName = $env:TUACCOUNTCONTAINERNAME,
    [string]$StorageAccountAccessKey = $env:PROD_SA_SECRET,

    # Optional - only needed for the fallback that removes the user by its Entra claim (same format Citrix-Add-Machine-LEVM.ps1 used to assign)
    [string]$Tenant = $env:LE_TENANT_ID,
    [string]$CitrixIdpInstanceId = $env:CitrixIdpInstanceId
)
Import-Module "$($env:WORKSPACE)/Scripts/CitrixConnect.psm1"
Import-Module (Join-Path $PSScriptRoot "..\Scripts\TUAccountStorage_Test.psm1") -Force   # az CLI based blob helpers

asnp citrix.* -ErrorAction SilentlyContinue

if (-not $IAFJobName -or -not $IAFBuild) {
    Write-Host "PS_ERROR_DESC= Unlock-TUAccounts: IAF job name / build number not provided."
    exit 1
}
if (-not $StorageAccountName -or -not $StorageAccountAccessKey) {
    Write-Host "PS_ERROR_DESC= Unlock-TUAccounts: storage account name / access key not provided."
    exit 1
}

$VMInfoPath = if ($IAFBinariesDirectory) { Join-Path $IAFBinariesDirectory "LEVMCreationData_${IAFJobName}_${IAFBuild}.json" } else { $null }

Initialize-TUStorage -AccountName $StorageAccountName -AccountKey $StorageAccountAccessKey

# Accounts locked by THIS build = Locked blobs stamped with this job/build (metadata written by Validate-TUAccounts_Test.ps1)
$LockedAccounts = @()
foreach ($b in (Get-TUBlobs -Container $ContainerName -Suffix '_Locked.json')) {
    if ($b.Metadata -and $b.Metadata.LockedByJob -eq $IAFJobName -and "$($b.Metadata.LockedByBuild)" -eq "$IAFBuild") {
        $acct = (Get-TUBlobText -Container $ContainerName -Name $b.Name | ConvertFrom-Json).Account_ID
        $LockedAccounts += [PSCustomObject]@{ TUAccount = $acct; LockedBlobName = $b.Name }
    }
}
if ($LockedAccounts.Count -eq 0) {
    Write-Host "No TU accounts are locked by $IAFJobName #${IAFBuild}. Nothing to unlock."
    exit 0
}
Write-Host "Accounts locked by $IAFJobName #${IAFBuild}: $($LockedAccounts.TUAccount -join ', ')"

Connect-Citrix | Out-Null

# VM info written by Citrix-Add-Machine-LEVM.ps1 (Apps[].TUAccount / Apps[].DeviceName)
$VMApps = @()
if ($VMInfoPath -and (Test-Path $VMInfoPath)) { $VMApps = @((Get-Content -Path $VMInfoPath -Raw | ConvertFrom-Json).Apps) }
else { Write-Host "VM info file $VMInfoPath not found - relying on the live Citrix lookup only." }


function Remove-UserFromMachine {
    param([string]$MachineName)

    $m = Get-BrokerMachine -MachineName $MachineName -ErrorAction SilentlyContinue
    if (-not $m) { Write-Host "  Machine $MachineName not found in Citrix (already decommissioned?) - nothing to unassign."; return $true }

    $users = @($m.AssociatedUserNames)
    if ($users.Count -eq 0) { Write-Host "  $MachineName has no user assigned."; return $true }

    foreach ($u in $users) {
        Write-Host "  Unassigning user '$u' from $MachineName"
        try{ 
            $oid    = ([regex]::Matches((Get-BrokerUser -Name $u).PrimaryClaim,'[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}') | Select -Last 1).Value
            Remove-BrokerUser -Name "AzureAD:$($CitrixIdpInstanceId)\$($env:LE_TENANT_ID)\$oid" -PrivateDesktop $MachineName
        }
        catch {
            try { Remove-BrokerUser -Name "AzureAD:$($CitrixIdpInstanceId)\$($env:LE_TENANT_ID)\$oid" -PrivateDesktop $MachineName -ErrorAction Stop }
            catch { Write-Host "  Remove-BrokerUser failed for '$u' on ${MachineName}: $($_.Exception.Message)" }
        }
    }

    # Fallback: remove by Entra claim (AzureAD:<idp>\<tenant>\<oid>) as it was assigned
    $m = Get-BrokerMachine -MachineName $MachineName
    
    $left = @($m.AssociatedUserNames).Count
    if ($left -eq 0) { Write-Host "  $MachineName is now free." -ForegroundColor Green; return $true }
    Write-Host "  $MachineName still has users assigned: $(@($m.AssociatedUserNames) -join ', ')"
    return $false
}

$Failed = @()
foreach ($lock in $LockedAccounts) {
    $account = $lock.TUAccount
    Write-Host "[Releasing $account]"

    # Machines: from the VM file + anything Citrix still has assigned to the account
    $machines = @($VMApps | Where-Object { $_.TUAccount -eq $account -and $_.DeviceName } | ForEach-Object { $_.DeviceName })
    $machines += @(Get-BrokerMachine -AssociatedUserName $account -ErrorAction SilentlyContinue | ForEach-Object { $_.MachineName })
    $machines = @($machines | Where-Object { $_ } | Select-Object -Unique)

    $vmsFree = $true
    foreach ($mn in $machines) { if (-not (Remove-UserFromMachine -MachineName $mn)) { $vmsFree = $false } }

    # Final check: account must own no machine before it goes back to the pool
    if ((Get-BrokerMachine -AssociatedUserName $account -ErrorAction SilentlyContinue | Measure-Object).Count -ne 0) { $vmsFree = $false }

    if (-not $vmsFree) {
        Write-Host "  $account still owns a VM - keeping it LOCKED."
        $Failed += $account
        continue
    }
    if (-not (Unlock-TUBlob -Container $ContainerName -LockedName $lock.LockedBlobName)) { $Failed += $account }
}

if ($Failed.Count -gt 0) {
    Write-Host "PS_ERROR_DESC= Failed to free TU account(s): $($Failed -join ', ') - they remain locked and need manual attention."
    exit 1
}

Write-Host "All TU accounts released and VMs unassigned."
