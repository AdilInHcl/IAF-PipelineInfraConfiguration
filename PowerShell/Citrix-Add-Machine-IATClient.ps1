<#
.SYNOPSIS
This script connects to citrix using a service principal and creates virtual machines for IAT testing.

.DESCRIPTION
This script connects to citrix using a service principal and creates virtual machines based on LE VM Creation JSON input.
Each user is resolved before anything is created, every VM is tracked by its AD account (not by list position),
and the user assignment is retried until Citrix DaaS has synced the machine. A failure for one user does not stop the others.

.NOTES
    FileName:    Citrix-Add-Machine-IATClient.ps1
    Author:      Daniyal Ahmad
    Created:     2026-02-04
#>
param(
    [string]$CitrixCustomerId,
    [string]$CatalogName,
    [string]$Tenant,
    [string]$SubscriptionId,
    [string]$resourceGroupName,
    [string]$clientId,
    [string]$clientSecret = $env:LE_CLIENT_SECRET,
    [string]$citrixClientId,
    [String]$citrixPassword = $env:citrixPassword,
    [string]$DeliveryGroupName,
    [string]$CitrixIdpInstanceId
)
Import-Module Az.Accounts
Import-Module "$($env:WORKSPACE)/Scripts/CitrixConnect.psm1"
Set-ExecutionPolicy Bypass -Scope Process -Force
asnp citrix.*

# Tunables
$ProvisioningTimeoutMinutes = 60
$ProvisioningPollSeconds    = 15
$AssignRetryCount           = 8
$AssignRetrySeconds         = 30

function Invoke-WithRetry {
    # Runs the script block until it succeeds; rethrows the last error after $Attempts tries
    param([scriptblock]$Action, [int]$Attempts = 3, [int]$DelaySeconds = 10, [string]$What = 'operation')
    for ($try = 1; $try -le $Attempts; $try++) {
        try { return (& $Action) }
        catch {
            if ($try -ge $Attempts) { throw }
            Write-Host "$What failed (attempt $try of $Attempts): $($_.Exception.Message) - retrying in $DelaySeconds s"
            Start-Sleep -Seconds $DelaySeconds
        }
    }
}

#Fetch the json file where all the information regarding VM is present
$IATVMCreationFileName = "APP_IAT.json"
$IATVMCreationDataFilePath = Join-Path -Path $env:BUILD_BINARIESDIRECTORY -ChildPath $IATVMCreationFileName

#Outfile name
$IATVMAssignationStatusFileName = "APP_IAT_ASSIGNATION_STATUS.json"
$IATVMAssignationStatusFilePath = Join-Path -Path $env:BUILD_BINARIESDIRECTORY -ChildPath $IATVMAssignationStatusFileName

#Count How many VMs reguired
$IATVMCreationData = Get-Content -Path $IATVMCreationDataFilePath | ConvertFrom-Json
Write-Host "Apps detected for IAT :  [$($IATVMCreationData.Apps.IntuneAppName)]"

# Map to track user-machine assignments
$vmEmailMap = New-Object System.Collections.Generic.List[object]

foreach ($App in $IATVMCreationData.Apps) {
    foreach ($user in @($App.Users)) {
        if (-not $user) { continue }
        $vmEmailMap.Add([PSCustomObject]@{
            User = $user
            Device = $null
            Status = $null
            IntuneAppName = $App.IntuneAppName
            AppID = $App.AppID
            Claim = $null      # internal, removed from the output file
            Account = $null    # internal
            Machine = $null    # internal (broker machine name)
        })
    }
}

##########################################################################################################
#                                    Login to Citrix
##########################################################################################################
try {
    Connect-Citrix
}
catch{
    Write-Output "PS_ERROR_DESC= Failed to Connect to Citrix Error: $_"
    exit 1
}

##########################################################################################################
#                                    Resolve the users BEFORE creating anything
##########################################################################################################
$guidRegex = '[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}'

foreach ($entry in $vmEmailMap) {
    try {
        $brokerUsers = @(Invoke-WithRetry -What "Get-BrokerUser $($entry.User)" -Attempts 3 -DelaySeconds 10 -Action {
            $u = @(Get-BrokerUser -Name $entry.User -ErrorAction Stop)
            if ($u.Count -eq 0) { throw 'User not found in Citrix' }
            $u
        })
        $oid = $null
        foreach ($bu in $brokerUsers) {
            $guids = [regex]::Matches([string]$bu.PrimaryClaim, $guidRegex)
            if ($guids.Count) { $oid = $guids[$guids.Count - 1].Value; break }
        }
        if (-not $oid) { throw "Could not extract OID from PrimaryClaim: $($brokerUsers[0].PrimaryClaim)" }
        $entry.Claim = "AzureAD:$CitrixIdpInstanceId\$Tenant\$oid"
    }
    catch {
        Write-Warning "Skipping user $($entry.User) - $($_.Exception.Message)"
        $entry.Status = "Failed"
    }
}

$toCreate = @($vmEmailMap | Where-Object { $_.Status -ne 'Failed' })
$VDICount = $toCreate.Count

Write-Host "Catalog Name: $CatalogName"
Write-Host "Number of users detected: $($vmEmailMap.Count), resolvable: $VDICount"

function Save-Status {
    $out = $vmEmailMap | Select-Object User, Device, Status, IntuneAppName, AppID
    ConvertTo-Json -InputObject @($out) -Depth 3 | Out-File -FilePath $IATVMAssignationStatusFilePath -Encoding utf8
}

if ($VDICount -eq 0) {
    Save-Status
    Write-Output "PS_ERROR_DESC= None of the users could be resolved in Citrix"
    exit 1
}

##########################################################################################################
#                                    Add VM to the Machine Catlogue
##########################################################################################################
try {
    $adaccounts = New-AcctADAccount -IdentityPoolName $CatalogName -Count $VDICount -UseServiceAccount -ErrorAction Stop
    $accounts = @($adaccounts.SuccessfulAccounts | Where-Object { $_ })
    if (@($adaccounts.FailedAccounts | Where-Object { $_ }).Count) {
        Write-Warning "$(@($adaccounts.FailedAccounts).Count) AD account(s) failed: $((@($adaccounts.FailedAccounts) | ForEach-Object { "$($_.ADAccountName) $($_.DiagnosticInformation)" }) -join '; ')"
    }
    if ($accounts.Count -eq 0) { throw "No AD account was created" }

    # Pair each user with exactly one AD account; users without an account are failed
    for ($i = 0; $i -lt $toCreate.Count; $i++) {
        if ($i -lt $accounts.Count) { $toCreate[$i].Account = $accounts[$i] }
        else { $toCreate[$i].Status = 'Failed'; Write-Warning "No AD account for $($toCreate[$i].User)" }
    }

    Write-Host "Creating the virtual machine(s)... "
    $provTaskId = New-ProvVM -ADAccountName @($accounts | ForEach-Object { $_.ADAccountName }) -ProvisioningSchemeName $CatalogName -RunAsynchronously -ErrorAction Stop

    # Wait for the provisioning task to finish before listing the VMs
    $deadline = (Get-Date).AddMinutes($ProvisioningTimeoutMinutes)
    do {
        Start-Sleep -Seconds $ProvisioningPollSeconds
        $provtask = $null
        try { $provtask = Get-ProvTask -TaskId $provTaskId -ErrorAction Stop }
        catch { Write-Host "Could not read provisioning task: $($_.Exception.Message)" }
        if ($provtask) { Write-Host "Provisioning: $($provtask.TaskProgress)% ($($provtask.TaskState))" }
    } while ((-not $provtask -or $provtask.Active) -and (Get-Date) -lt $deadline)

    if ($provtask -and $provtask.Active) { Write-Warning "Provisioning still running after $ProvisioningTimeoutMinutes min - continuing with the VMs created so far" }
    if ($provtask -and $provtask.TerminatingError) { Write-Warning "Provisioning task reported: $($provtask.TerminatingError)" }
}
catch{
    Write-Output "PS_ERROR_DESC= Failed to Create VM Error: $_"
    Save-Status
    exit 1
}

##########################################################################################################
#                                    Add VM to the Delivery Group
##########################################################################################################
try {
    Write-Host "Getting Provisioning Scheme Uid... " -NoNewline
    $ProvSchemeUid = (Get-ProvScheme -ProvisioningSchemeName $CatalogName -ErrorAction Stop).ProvisioningSchemeUid.Guid
    Write-Host "$ProvSchemeUid found"

    Write-Host "Finding Catalog's UId... " -NoNewline
    $Uid = (Get-BrokerCatalog -CatalogName $CatalogName -ErrorAction Stop).Uid
    Write-Host "$Uid found"

    $dg = Get-BrokerDesktopGroup -DesktopGroupName $DeliveryGroupName -ErrorAction Stop
    if (-not $dg) { throw "Delivery Group '$DeliveryGroupName' not found" }

    # Only the VMs created by this run (matched by AD account SID)
    $sids = @($toCreate | Where-Object { $_.Account } | ForEach-Object { [string]$_.Account.ADAccountSid })
    $ProvVMS = @(Invoke-WithRetry -What 'Get-ProvVM' -Action {
        Get-ProvVM -ProvisioningSchemeUid $ProvSchemeUid -MaxRecordCount 10000 -ErrorAction Stop | Where-Object { $sids -contains [string]$_.ADAccountSid }
    })
}
catch{
    Write-Output "PS_ERROR_DESC= Failed to Add VM to Delivery Group Error: $_"
    Save-Status
    exit 1
}

Write-Host "Assigning newly created machines to $CatalogName and $DeliveryGroupName..."
foreach ($entry in @($toCreate | Where-Object { $_.Account -and $_.Status -ne 'Failed' })) {
    $pv = $ProvVMS | Where-Object { [string]$_.ADAccountSid -eq [string]$entry.Account.ADAccountSid } | Select-Object -First 1
    if (-not $pv) {
        Write-Warning "VM for $($entry.User) was not created (AD account $($entry.Account.ADAccountName))"
        $entry.Status = 'Failed'
        continue
    }
    $entry.Device = $pv.VMName
    try {
        Invoke-WithRetry -What "Lock $($pv.VMName)" -Action {
            Lock-ProvVM -ProvisioningSchemeUid $ProvSchemeUid -Tag 'Brokered' -VMID @($pv.VMId) -ErrorAction Stop | Out-Null
        }
        $bm = Invoke-WithRetry -What "Add $($pv.VMName) to catalog" -Action {
            $existing = Get-BrokerMachine -SID $pv.ADAccountSid -ErrorAction SilentlyContinue
            if ($existing) { $existing } else { New-BrokerMachine -CatalogUid $Uid -MachineName $pv.ADAccountSid -ErrorAction Stop }
        }
        $entry.Machine = $bm
        Invoke-WithRetry -What "Add $($pv.VMName) to Delivery Group" -Action {
            Add-BrokerMachine -InputObject $bm -DesktopGroup $dg.Name -ErrorAction Stop | Out-Null
        }
        Write-Host "$($pv.VMName) added to catalog and Delivery Group"
    }
    catch {
        Write-Warning "Failed to add $($pv.VMName) to catalog/Delivery Group: $($_.Exception.Message)"
        $entry.Status = 'Failed'
    }
}

$ready = @($toCreate | Where-Object { $_.Machine -and $_.Status -ne 'Failed' })

#Giving time to sync the machines' power state with Studio and PowerON the machine.
if ($ready.Count) {
    Write-Host "Wait for machines to sync their power states with Citrix DaaS"
    Start-Sleep -Seconds 120
}

Write-Host "Turning ON the newly created Machines..."
foreach ($entry in $ready) {
    try {
        Invoke-WithRetry -What "Power on $($entry.Device)" -Attempts 3 -Action {
            New-BrokerHostingPowerAction -Action TurnOn -MachineName $entry.Machine.MachineName -ErrorAction Stop | Out-Null
        }
    }
    catch { Write-Warning "Could not power on $($entry.Device): $($_.Exception.Message) (not fatal)" }   # starts when the user launches the desktop
}
Write-Host "Vms Turned On... [$(($ready | ForEach-Object { $_.Device }) -join ', ')]"

##########################################################################################################
#                                 Map User to the the VM created
##########################################################################################################
Write-Host "Assigning Users to the VDIs based on the Email Addresses Provided..."

foreach ($entry in $ready) {
    Write-Host "Assigning user $($entry.User) to machine $($entry.Device)"
    try {
        # DaaS may not know the machine yet - retry, trying the VM name and the broker machine name
        Invoke-WithRetry -What "Assign $($entry.User)" -Attempts $AssignRetryCount -DelaySeconds $AssignRetrySeconds -Action {
            $assigned = $false
            foreach ($target in @($entry.Machine.MachineName, $entry.Device) | Select-Object -Unique) {
                try { Add-BrokerUser -Name $entry.Claim -PrivateDesktop $target -ErrorAction Stop | Out-Null; $assigned = $true; break }
                catch {
                    if ($_.Exception.Message -match 'already') { $assigned = $true; break }
                    $lastError = $_
                }
            }
            if (-not $assigned) { throw $lastError }
        }
        $entry.Status = "Assigned"
        Write-Host "Assigned: $($entry.User) to $($entry.Device)"
    }
    catch {
        Write-Host "Error: Failed to assign $($entry.User) to $($entry.Device) - $_"
        $entry.Status = "Failed"
    }
}

##########################################################################################################
#                                 # Tagging with expiration and owner
##########################################################################################################
$toTag = @($vmEmailMap | Where-Object { $_.Status -eq 'Assigned' })
if ($toTag.Count) {
    Import-Module Az.Accounts -Force
    # Wait for sync with Azure
    Write-Host "Waiting for Azure sync before tagging..."
    Start-Sleep -Seconds 60

    try {
        $secureKey = ConvertTo-SecureString -String $clientSecret -AsPlainText -Force
        $AzureCredential = New-Object System.Management.Automation.PSCredential($clientId, $secureKey)

        Disable-AzContextAutosave | Out-Null
        Invoke-WithRetry -What 'Azure login' -Action {
            Connect-AzAccount -Credential $AzureCredential -Tenant $Tenant -Subscription $SubscriptionId -ServicePrincipal -ErrorAction Stop | Out-Null
        }
        Write-Host "Successfully logged in to Azure" -ForegroundColor Green

        $expirationDate = (Get-Date).AddDays(5).ToString('yyyy-MM-dd')

        foreach ($userinfo in $toTag) {
            $owner = $userinfo.User
            $vmName = $userinfo.Device
            try {
                # The VM can take a while to show up in Azure
                $vm = Invoke-WithRetry -What "Get-AzVM $vmName" -Attempts 4 -DelaySeconds 20 -Action {
                    Get-AzVM -ResourceGroupName $resourceGroupName -Name $vmName -ErrorAction Stop
                }
                $tags = @{}
                if ($vm.Tags) { foreach ($k in @($vm.Tags.Keys)) { $tags[$k] = $vm.Tags[$k] } }
                $tags["ExpirationDate"] = $expirationDate
                $tags["Owner"] = $owner
                $tags["ExtendCount"] = "0"

                Invoke-WithRetry -What "Tag $vmName" -Action {
                    Set-AzResource -ResourceId $vm.Id -Tag $tags -Force -ErrorAction Stop | Out-Null
                }
                Write-Host "$($vm.Name) tagged with Owner=$owner and ExpirationDate=$expirationDate"
            }
            catch {
                # The user can already work - only the expiry tag is missing, so do not fail the whole run
                Write-Warning "PS_ERROR_DESC= PSFailed to tag $vmName (tag manually) $_"
            }
        }
    }
    catch {
        Write-Warning "PS_ERROR_DESC= Azure login failed, VMs were not tagged (tag manually) $_"
    }
}

#Update the IAT List with the user, devices and apps mapping
Write-Host "Mapped the users with Devices"
Save-Status

$failedCount = @($vmEmailMap | Where-Object { $_.Status -ne 'Assigned' }).Count
Write-Host "Assigned: $($vmEmailMap.Count - $failedCount) / $($vmEmailMap.Count)"
if ($toTag.Count -eq 0) { Write-Output "PS_ERROR_DESC= No user could be assigned to a VM"}
