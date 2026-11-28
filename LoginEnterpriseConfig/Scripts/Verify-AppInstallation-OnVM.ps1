[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$SubscriptionId,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ClientId,

    [ValidateNotNullOrEmpty()]
    [string]$ClientSecret = $env:PROD_CLIENT_SECRET_LE,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$TenantId,

    [parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ResourceGroupName
)

try {
    Write-Host "Starting app installation verification via Allianz Registry"
    
    # Ensure the Input file exists
    $vmCreationDataFileName = "LEVMCreationData_$env:IAF_JOBNAME`_$env:IAF_BUILD.json" # // LE Vm info file
    $sourceJsonFileName = "LEAppList_$env:IAF_JOBNAME`_$env:IAF_BUILD.json"    
    $sourceJsonFile = Join-Path -Path $env:LEConfigJsonPath -ChildPath $sourceJsonFileName
    $destJsonFile = Join-Path -Path $env:IAF_BUILD_BINARIESDIRECTORY -ChildPath $vmCreationDataFileName
    
    Write-Host "Source JSON: $sourceJsonFile"
    Write-Host "Destination JSON: $destJsonFile"
    
    # Check if files exist
    if (-not (Test-Path $sourceJsonFile)) {
        Write-Output "PS_ERROR_DESC= Source JSON file not found at: $sourceJsonFile"
        exit 1
    }
    
    if (-not (Test-Path $destJsonFile)) {
        Write-Output "PS_ERROR_DESC= Destination JSON file not found at: $destJsonFile"
        exit 1
    }
    
    # Read JSON files
    $sourceData = Get-Content -Path $sourceJsonFile -Raw | ConvertFrom-Json
    $destData = Get-Content -Path $destJsonFile -Raw | ConvertFrom-Json
    
    Write-Host "Source apps count: $(@($sourceData.Apps).Count)"
    Write-Host "Destination apps count: $(@($destData.Apps).Count)"
    
    # MARK: Authenticate with Azure for checking app installation status on VMs
    Write-Host "Authenticating with Azure"
    $SecurePassword = ConvertTo-SecureString $ClientSecret -AsPlainText -Force
    $Credential = New-Object System.Management.Automation.PSCredential ($ClientId, $SecurePassword)
    Connect-AzAccount -ServicePrincipal -Tenant $TenantId -Credential $Credential | Out-Null
    Select-AzSubscription -SubscriptionId $SubscriptionId | Out-Null
    
    $installedCount = 0

    #Wait params for Scan to complete
    $maxRetries = 2 #attempts
    $delayMinutes = 10 #minutes
    $UnderScanningDevices = $destData.Apps
    for ($retryCount = 0; $retryCount -le $maxRetries; $retryCount++) {
    
        # Process each app in destination JSON
        foreach ($destApp in $UnderScanningDevices) {
            $familyId = $destApp.FamilyID
            $deviceName = $destApp.DeviceName
            
            # Find matching app in source JSON by FamilyID
            $sourceApp = $sourceData.Apps | Where-Object { $_.FamilyID -eq $familyId }
            
            if (-not $sourceApp) {
                Write-Host "Warning: No matching app found in source JSON for FamilyID: $familyId"
                $destApp | Add-Member -NotePropertyName "InstallationCheck" -NotePropertyValue "Failed" -Force
                continue
            }
            
            $packageName = $sourceApp.PackageName
            $intuneAppName = $sourceApp.IntuneAppName
            $remidiation
            
            Write-Host "Verifying: $intuneAppName (FamilyID: $familyId, Package: $packageName) on VM: $deviceName"
            
            try {
                # Build registry check script
                $script = @"
`$path = "HKLM:\SOFTWARE\AllianzPackages\$packageName"
`$props = Get-ItemProperty -Path `$path -ErrorAction SilentlyContinue
if (`$props -ne `$null) {
    `$output = [PSCustomObject]@{
        PackageName  = "$packageName"
        Installed    = `$props.Installed
        PackageMode  = `$props.PackageMode
        InstallDate  = `$props.InstallDate
        Revision     = `$props.PackageRevision
        Platform     = `$props.Platform
        Version      = `$props.Version
        PSADTVersion = `$props.'PSADT Version'
    }
    `$output | ConvertTo-Json -Compress
} else {
    Write-Output '{"Error":"Package not found or missing properties."}'
}
"@
            
                # Execute on VM
                $command = Invoke-AzVMRunCommand -ResourceGroupName $ResourceGroupName -Name $deviceName -CommandId 'RunPowerShellScript' -ScriptString $script -ErrorAction Stop
                $result = $command.Value[0].Message.Trim()
                
                # Parse JSON result
                try {
                    $json = $result | ConvertFrom-Json -ErrorAction Stop
                    
                    if ($json.Error) {
                        $destApp | Add-Member -NotePropertyName "InstallationCheck" -NotePropertyValue "Failed" -Force
                        Write-Host "Result: Not installed"
                    } else {
                        $destApp | Add-Member -NotePropertyName "InstallationCheck" -NotePropertyValue "Pass" -Force
                        Write-Host "Result: Installed (Version: $($json.Version))"
                        $installedCount++ 
                    }
                } catch {
                    $destApp | Add-Member -NotePropertyName "InstallationCheck" -NotePropertyValue "Failed" -Force
                    Write-Host "Result: Invalid JSON returned (marked as Failed)"  
                    Start-Sleep -Seconds 90
                }
                
            } catch {
                $destApp | Add-Member -NotePropertyName "InstallationCheck" -NotePropertyValue "Failed" -Force
                Write-Host "  Result: Verification failed (marked as Failed)"
                Start-Sleep -Seconds 90
            }
        }

        #Skip the Iteration  of the Completed Scan
        $UnderScanningDevices = $UnderScanningDevices | Where-Object {$_.InstallationCheck -eq 'Failed'}

        #Check if devices in running status and Initiate a sleep before retry
        if(@($UnderScanningDevices).count -gt 0){
            Write-Host "Waiting for the App(s) [$($UnderScanningDevices.IntuneAppName)] to get installed on VM(s). Waiting $delayMinutes minutes before retrying... (Attempt $($retryCount+1))"
            Start-Sleep -Seconds ($delayMinutes * 60)
        }
        else{
            break
        }
    }
    
    # Save updated JSON
    $updatedJson = $destData | ConvertTo-Json -Depth 10
    Set-Content -Path $destJsonFile -Value $updatedJson

    
    $notInstalledCount = @($destData.Apps).Count - $installedCount
    
    Write-Host "Verification complete. Installed: $installedCount, Not installed: $notInstalledCount"
    Write-Host "Updated file: $destJsonFile"

    if ($installedCount -eq 0){
        Write-Output "No Apps were installed"
    }

    # MARK: Authenticate with Azure for install log upload
    Write-Host "Authenticating with Azure"
    $SecurePassword = ConvertTo-SecureString $ClientSecret -AsPlainText -Force
    $Credential = New-Object System.Management.Automation.PSCredential ($ClientId, $SecurePassword)
    Connect-AzAccount -ServicePrincipal -Tenant $TenantId -Credential $Credential | Out-Null
    Select-AzSubscription -SubscriptionId $SubscriptionId | Out-Null

    #Upload logs to azure for installation
    foreach ($App in $destData.Apps){
        $familyId = $App.FamilyID
        $deviceName = $App.DeviceName
        $appId = $App.AppID
        $intuneAppName = $App.IntuneAppName

        $sourceLogFolder = "C:\ProgramData\AZMDM\AppLogs"        
        $DestinationFolder = Join-Path -Path "C:/" -ChildPath (Join-Path -Path "$($familyId)_$($intuneAppName)" -ChildPath "Install")

        $StorageAccountKey = $env:PROD_SA_SECRET
        $StorageAccountName = $env:ARCHIVESTORAGEACCOUNTNAME # storage account name
        $ContainerName = $env:IAFPKGLOGSCONTAINERNAME
        
        $script = @"
`$InstallLogFile = Get-ChildItem -Path $sourceLogFolder |
    Where-Object { `$_.Name -like "*$($intuneAppName)*_Install.log" } |
    Sort-Object LastWriteTime -Descending

`$InstallLogFilename = "$($appId)_`$(`$InstallLogFile.Name)"

New-Item -Path $DestinationFolder -ItemType Directory -Force | Out-Null
foreach(`$file in `$InstallLogFile){
    Copy-Item -Path  `$file.FullName -Destination $DestinationFolder -Force
}

`$CopiedLogFile = Get-ChildItem -Path $DestinationFolder |
    Where-Object { `$_.Name -like "*$($intuneAppName)*_Install.log" } |
    Sort-Object LastWriteTime -Descending

if(@(`$CopiedLogFile).Count -gt 0){
    try {
        `$BlobName = "$($familyId)_$($intuneAppName)/Install"
        `$upload = az storage blob upload-batch --account-name $StorageAccountName --account-key $StorageAccountKey --destination $ContainerName --source $DestinationFolder --destination-path `$BlobName --overwrite 2>`$null
         Write-Output "File uploaded to $($ContainerName)/`$(`$BlobName)"
    }
    catch [System.Exception] {
        throw "Failed to retrieve storage account context. Error message: `$(`$_.Exception.Message)"
    }
}
else{
    Write-Output "Install Log not available"
}
"@      
        try{
            $upload_response = Invoke-AzVMRunCommand -ResourceGroupName $ResourceGroupName -Name $deviceName -CommandId 'RunPowerShellScript' -ScriptString $script -ErrorAction Stop
            Write-Host $upload_response.Value[0].Message.Trim()
        }
        catch{
            Write-Host "Failed to upload install logs for $intuneAppName : $($_.Exception.Message)"
        }
        

    }

    
} 
catch {
    Write-Host "Error during app installation verification: $($_.Exception.Message)"
    Write-Output "PS_ERROR_DESC= Error in Verify-AppInstallation-OnVM.ps1 script: $_"
    exit 1
}