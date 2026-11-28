<#
.SYNOPSIS
    This .psm1 module connects to the app catlogue and updates the status of the apps in the catalogue

.DESCRIPTION
    This .psm1 module connects to the app catlogue and updates the status of the apps in the catalogue

.NOTES
    FileName: UpdateCatalogue.psm1
    Author : Daniyal Ahmad
#>
#Fetch AppID from AppID.json
function Get-AppID{
        param(
        [string] $AppName
        )

        #Fetch the App IDs from the AppId.json in the binaries directory
        $AppIDJSONPath = Join-Path -Path $env:BUILD_BINARIESDIRECTORY -ChildPath "AppId.json"

        # Check if the JSON file exists
        if (Test-Path $AppIDJSONPath) {
            # Load JSON data
            $InputJson = Get-Content -Raw -Path $AppIDJSONPath | ConvertFrom-Json

            # Normalize: always wrap into .Apps
            if ($null -eq $InputJson.Apps) {
                # Legacy single app JSON → wrap it
                $AppInfoObject = [PSCustomObject]@{
                    Apps = @($InputJson)
                }
            }
            else {
                # Already has Apps → just keep as is
                $AppInfoObject = $InputJson
            }
        }
        else {
            Write-Host "PS_ERROR_DESC= JSON file at path '$jsonFilePath' does not exist."
            exit 1
        }
        $AppId = $AppInfoObject.Apps | Where-Object {$_.IntuneAppName -eq $AppName}| Select-Object AppId
        return $AppId.AppId
}

#Fetch all app info from catalogue
function Get-AppsInfo{
    param(
        [Parameter(Mandatory = $true)]
        [string]$AccessToken,

        [string]$AppID # Incase info required for one App based on AppID
    )

    $headers = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"        
    }

    #URL to fetch all the applications from catalogue
    if (-not ($AppID) -or ($AppID -ieq "All")){
        $base_uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/all"
        $response = Invoke-RestMethod -Method GET -Uri $base_uri -Headers $headers
        $total_pages = $response.total_pages
    }
    else{
        $base_uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/$AppID"
        $total_pages = 1
    }
    
    try{
        $AllApps = @() #Save the applications from app pages
        for ($i = 1; $i -le $total_pages; $i++) {
            $uri = $base_uri + "?page=$($i)"
            $result = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
            if( $total_pages -eq 1){return $result} #Incase AppID is given
            $AllApps = $AllApps + $result.applications
        }

        #return the list of all apps
        return $AllApps
    }
    catch{
        Write-Host "Failed to Fetch the Apps. Error: $_"
        return "Failed"
    }
}

#Get Catalogue Access Token
function Get-CatalogueAccessToken{
    param(
        $TenantId = $env:ARM_TENANT_ID,
        $clientId = $env:ARM_CLIENT_ID,
        $clientSecret
    )

    $tokenUrl = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
    $scope        = "$($env:APP_CATALOGUE_SCOPE_ID)/.default"
    $body = @{
        grant_type    = 'client_credentials'
        client_id     = $clientId
        client_secret = $clientSecret
        scope         = $scope
    }

    $maxRetries = 3

    for($i = 1; $i -le $maxRetries; $i++){
        try{
            $response = Invoke-RestMethod -Uri $tokenUrl -Method Post -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 60
            $access_token = $response.access_token
            return $access_token
        }
        catch{
            Write-Warning "Get-CatalogueAccessToken failed. Attempt $i of $maxRetries. Error: $_"

            if($i -eq $maxRetries){
                throw
            }

            Start-Sleep -Seconds 10
        }
    }
}

#Update the Catalogue phase with status for each App in case of "On-Hold"
function ConvertTo-AsciiJson {
    param([Parameter(Mandatory = $true)] $InputObject, [int]$Depth = 10)
    $json = $InputObject | ConvertTo-Json -Depth $Depth
    return [regex]::Replace($json, '[^\u0000-\u007F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}

function Update-CatlogueStatus {
    param(
        [Parameter(Mandatory = $true)] $AccessToken,
        [Parameter(Mandatory = $true)] $Apps,
        [Parameter(Mandatory = $true)] $REASON,
        $InputFilePath #Only if all the apps are failing
    )
    $Default_Reason = $REASON
    $en = [char]0x2013
    $REASON = $REASON.Split('-')
    $REASON = $REASON -join $en

    if ($env:PIPELINE_TYPE -eq "TEST") {
        Write-Host "Skipping Catlogue Entry as this is a test run!!"
        return
    }

    if ($Apps -eq "All" -and [string]::IsNullOrWhiteSpace($InputFilePath)) {
        throw "InputFilePath is required when Apps = 'All'."
    }

    $headers_update = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"
        "Content-Type"  = "application/json"
    }
    $headers_fetch = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"
    }

    $APPIDJSONFILEPATH = Join-Path -Path $env:BUILD_BINARIESDIRECTORY -ChildPath "AppId.json"
    $APPIDJSONCONTENT = (Get-Content -Raw -Path $APPIDJSONFILEPATH | ConvertFrom-Json).Apps

    if ($Apps -eq "All") {
        if (Test-Path $InputFilePath) {
            Write-Host "Reading apps from: $InputFilePath"
            $InputJson = Get-Content -Raw -Path $InputFilePath | ConvertFrom-Json
            if ($null -eq $InputJson.Apps) { $missingApps = $InputJson } else { $missingApps = $InputJson.Apps }
        }
        else {
            Write-Output "PS_ERROR_DESC= JSON file at path '$InputFilePath' does not exist."
            exit 1
        }
    }
    else { $missingApps = $Apps }

    Write-Host "[$REASON]"
    Write-Host "Updating Catalogue for Apps: $($missingApps.IntuneAppName -join ', ')"

    foreach ($App in $missingApps) {
        $AppName = $App.IntuneAppName
        $AppID = ($APPIDJSONCONTENT | Where-Object { $_.IntuneAppName -eq $AppName }).AppId
        if ($null -eq $AppID) { Write-Host "AppID not available for $AppName. Skipping Catalogue entry... "; continue }

        $Uri_Target_Platforms = "$($env:APP_CATALOGUE_BASE_URL)/applications/$($AppID)?fields=Target_Platforms"
        $response = Invoke-RestMethod -Method GET -Uri $Uri_Target_Platforms -Headers $headers_fetch -ErrorAction Stop

        $scopes_status = @()
        foreach ($scope in $response.Target_Platforms) {
            $scopes_status += [PSCustomObject]@{
                platform       = $scope
                new_status     = "On Hold"
                on_hold_reason = $REASON
            }
        }

        if (@($scopes_status).Count -gt 0) {
            $payload = @{ updates = $scopes_status }
            $payloadJson = ConvertTo-AsciiJson -InputObject $payload -Depth 10
            
            #MARK:======================= Remove after hyphen issue is fixed =======================================
            # switch ($Default_Reason) {
            #     "IAF - Evergreen Source download failed" {
            #         $payloadJson = ConvertTo-AsciiJson -InputObject $payload -Depth 10
            #     }

            #     "IAF - PSADT package creation failed" {
            #         $payloadJson = ConvertTo-AsciiJson -InputObject $payload -Depth 10
            #     }

            #     "IAF - Archival to Storage account failed" {
            #         $payloadJson = $payload | ConvertTo-Json -Depth 10
            #     }

            #     "IAF - Package Publish to Intune failed" {
            #         $payloadJson = $payload | ConvertTo-Json -Depth 10
            #     }

            #     "IAF - Set App dependency in Intune failed" {
            #         $payloadJson = ConvertTo-AsciiJson -InputObject $payload -Depth 10
            #     }

            #     "IAF - App Supersedence failed" {
            #         $payloadJson = ConvertTo-AsciiJson -InputObject $payload -Depth 10
            #     }

            #     "IAF - LE VM creation failed" {
            #         $payloadJson = ConvertTo-AsciiJson -InputObject $payload -Depth 10
            #     }

            #     "IAF - LE smoke Test script creation failed" {
            #         $payloadJson = $payload | ConvertTo-Json -Depth 10
            #     }

            #     "IAF - LE Smoke Test execution failed" {
            #         $payloadJson = $payload | ConvertTo-Json -Depth 10
            #     }

            #     "IAF - WDAC XML creation failed" {
            #         $payloadJson = ConvertTo-AsciiJson -InputObject $payload -Depth 10
            #     }

            #     "IAF - Qualys Vulnerability identified" {
            #         $payloadJson = $payload | ConvertTo-Json -Depth 10
            #     }

            #     "IAF - CrowdStrike malware identified" {
            #         $payloadJson = $payload | ConvertTo-Json -Depth 10
            #     }

            #     default {
            #         $payloadJson = $payload | ConvertTo-Json -Depth 10
            #     }
            # }
            #MARK:==============================================================

            try {
                $uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/$($AppID)/workflow"
                $status = Invoke-RestMethod -Method PATCH -Uri $uri -Headers $headers_update -Body $payloadJson -ErrorAction Stop

                if ($status.results.success) { Write-Host "[$AppName ($AppID)] -> Catalogue Update [Completed]" }
                else { Write-Host "[$AppName ($AppID)] -> Catalogue Update [Failed]" }
            }
            catch {
                Write-Output "PS_ERROR_DESC= Failed to update catalogue for $AppName $AppID : $_"
                exit 1
            }
        }
        else { "[$AppName ($AppID)] -> No Scope detected [Failed]" }
    }
}

#Update the Catalogue with Complete status for each App during different phases (Packaging, DEV, AO/IAT)
function Update-CatlogueWorkflowStatus {
    param(
        [Parameter(Mandatory = $true)]
        $AccessToken,
        [Parameter(Mandatory = $true)]
        $App,
        [Parameter(Mandatory = $true)]
        $ValidatePhase
    )

    if ($env:PIPELINE_TYPE -eq "TEST"){
        Write-Host "Skipping Catlogue Entry as this is a test run!!"
        return
    }

    ###########################################################
    # Headers for updating and fetching the Apps status in catlogue
    ###########################################################
    $headers_update = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"
        "Content-Type" = "application/json"
    }

    $headers_fetch = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"        
    }

    $AppID = $App.AppID
    $IntuneAppName = $App.IntuneAppName

    #Fetch the platforms
    $Uri_Target_Platforms = "$($env:APP_CATALOGUE_BASE_URL)/applications/$($AppID)?fields=Target_Platforms"
    $response = Invoke-RestMethod -Method GET -Uri $Uri_Target_Platforms -Headers $headers_fetch -ErrorAction Stop

    #returns $null if already in $ValidatePhase
    $resultobj = Get-WorkflowStatus -AccessToken $AccessToken -AppID $AppID -Target_Platforms $response.Target_Platforms -Target_Phase $ValidatePhase

    #Skip incase of already in Valid Phase
    if($null -eq $resultobj){
        Write-Host "Skipping Catlogue Entry as phase already in $ValidatePhase"
        return
    }

    $update_platform = @(($resultobj | Where-Object {$_.CurrentPhase -ne $_.ExpectedPhase}).Platform)

    $scopes_status = @()
    foreach ($scope in $update_platform) {

        # Build the scope level object
        $data = [PSCustomObject]@{
            platform   = $scope
            new_status = "Complete"
        }

        $scopes_status += $data
    }

    if (@($scopes_status).Count -gt 0){

        $payload = @{
            updates = $scopes_status
        }

        $payloadJson = $payload | ConvertTo-Json -Depth 10
        
        #URL to update workflow status.
        try{
            $uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/$($AppID)/workflow"
            $status = Invoke-RestMethod -Method PATCH -Uri $uri -Headers $headers_update -Body $payloadJson -ErrorAction Stop
            $status.results
            #Check if the App ID has been added to the Catalogue
            if($status.results.success){
                Write-Host "[$IntuneAppName ($AppID)] -> Phase Changed to $($status.results.new_phase)"
            }else{
                Write-Host "[$IntuneAppName ($AppID)] -> Phase 'Failed' to change. Error: $($status.results.message)"
            }
        }
        catch{
            Write-Output "PS_ERROR_DESC= Failed to change phase in catalogue for AppID $AppID : $($_.Exception.Message)"
            Exit 1
        }
    }
    else{
        Write-Host "[$IntuneAppName ($AppID)] -> No Scope detected [Failed]"
        Exit 1
    }
}

#Validate the workflow pahse status
function Get-WorkflowStatus {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AccessToken,

        [Parameter(Mandatory = $true)]
        [int]$AppID,

        [Parameter(Mandatory = $true)]
        [array]$Target_Platforms,

        [Parameter(Mandatory = $true)]
        [string]$Target_Phase
    )

    # Set Headers for workflow fetch API
    $headers_fetch = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"
    }

    # Dictionary containing workflow field names based on platforms
    $platform_field_dict = @{
        "Cloud AVC"   = "AVCC_Workflow_Phase"
        "AMC GEN2"    = "AMC_Workflow_Phase"
        "Cloud RAPPS" = "Cloud_RAPPS_Workflow_Phase"
    }

    # Workflow fields to fetch
    $Target_Platforms_worflow_fields = foreach ($platform in $Target_Platforms) {
        $platform_field_dict[$platform]
    }

    $Uri_Target_Platforms_workflow = "$($env:APP_CATALOGUE_BASE_URL)/applications/$($AppID)?fields=$($Target_Platforms_worflow_fields -join ',')"

    $response_workflow = Invoke-RestMethod `
        -Method GET `
        -Uri $Uri_Target_Platforms_workflow `
        -Headers $headers_fetch `
        -ErrorAction Stop

    $InvalidPlatforms = @()

    foreach ($platform in $Target_Platforms) {

        $field = $platform_field_dict[$platform]
        $currentPhase = $response_workflow.$field

        if ($currentPhase -ne $Target_Phase) {
            $InvalidPlatforms += [PSCustomObject]@{
                Platform      = $platform
                CurrentPhase  = $currentPhase
                ExpectedPhase = $Target_Phase
            }
        }
    }

    return $InvalidPlatforms
}

#Update the Catalogue with status for each App
function Update-FinalPackageLocation {
    param(
        [Parameter(Mandatory = $true)]
        $AccessToken,
        [Parameter(Mandatory = $true)]
        $AppID,
        [Parameter(Mandatory = $true)]
        $URL
    )

    if ($env:PIPELINE_TYPE -eq "TEST"){
        Write-Host "Skipping Catlogue Entry as this is a test run!!"
        return
    }
    ###########################################################
    # Headers and URO for updating the Apps status in catlogue
    ###########################################################
    $headers = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"
        "Content-Type" = "application/json"
    }
    #URL to create a new App ID.
    $uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/bulk-update"

    Write-Host "Updating Catalogue for Final package location: $URL" 
    
    # Build the updates object
    $updates = @{
        Final_package_location = $URL
    }

    # Build the inner object
    $dataload = [PSCustomObject]@{
        AppID   = $AppID.ToString()
        updates = $updates
    }

    # Wrap in array
    $data = @($dataload)

    # Wrap in final payload object
    $payload = @{
        data = $data
    }

    # Convert to JSON
    $payloadJson = $payload | ConvertTo-Json -Depth 10

    $status = Invoke-RestMethod -Method POST -Uri $uri -Headers $headers -Body $payloadJson 
    #Check if the App ID has been added to the Catalogue
    if($status.failed_count -gt 0 ){
        Write-Host "Catalogue Update [Failed]"
    }else{
        Write-Host "Catalogue Update [Completed]"
    }
}

#Update the Catalogue with status for each App
function Update-PhaseTime {
    param(
        [Parameter(Mandatory = $true)]
        $AccessToken,
        [Parameter(Mandatory = $true)]
        $Time,
        [Parameter(Mandatory = $true)]
        $Phase_Field,
        [Parameter(Mandatory = $true)]
        $AppID
    )
    if ($env:PIPELINE_TYPE -eq "TEST"){
        Write-Host "Skipping Catlogue Entry as this is a test run!!"
        return
    }
    ###########################################################
    # Headers and URO for updating the Apps status in catlogue
    ###########################################################
    $headers = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"
        "Content-Type" = "application/json"
    }
    #URL to create a new App ID.
    $uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/bulk-update"

    Write-Host "Updating Catalogue for $Phase_Field : $Time" 
    
    # Build the updates object
    $updates = @{
        $Phase_Field = $Time
    }

    # Build the inner object
    $dataload = [PSCustomObject]@{
        AppID   = $AppID.ToString()
        updates = $updates
    }

    # Wrap in array
    $data = @($dataload)

    # Wrap in final payload object
    $payload = @{
        data = $data
    }

    # Convert to JSON
    $payloadJson = $payload | ConvertTo-Json -Depth 10

    $status = Invoke-RestMethod -Method POST -Uri $uri -Headers $headers -Body $payloadJson 
    #Check if the App ID has been added to the Catalogue
    if($status.failed_count -gt 0 ){
        Write-Host "Catalogue Update [Failed]"
        Write-Host "Failed to update AppIDs [$AppID]"
    }else{
        Write-Host "Catalogue Update [Completed]"
        Write-Host "Updated Catalogue for AppIDs [$AppID]"
    }
}

#Update Catalogue for LE Test Group
function Update-CatalogueforLETest_Group {
    param(
        [Parameter(Mandatory = $true)]
        $AccessToken,
        [Parameter(Mandatory = $true)]
        $AppID,
        [Parameter(Mandatory = $true)]
        $IAF_LE_TEST_GROUP_NAME,
        [Parameter(Mandatory = $true)]
        $IAF_LE_TEST_GROUP_ID
    )

    ###########################################################
    # Headers and URO for updating the Apps status in catlogue
    ###########################################################
    $headers = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"
        "Content-Type" = "application/json"
    }
    #URL to create a new App ID.
    $uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/bulk-update"

    Write-Host "Updating Catalogue for the LE Test group details [$IAF_LE_TEST_GROUP_NAME]" 
    
    # Build the updates object
    $updates = @{
        IAF_LETest_Entra_Group = $IAF_LE_TEST_GROUP_NAME
        IAF_LETest_Entra_Group_Entra_ID = $IAF_LE_TEST_GROUP_ID
    }

    # Build the inner object
    $dataload = [PSCustomObject]@{
        AppID   = $AppID.ToString()
        updates = $updates
    }

    # Wrap in array
    $data = @($dataload)

    # Wrap in final payload object
    $payload = @{
        data = $data
    }

    # Convert to JSON
    $payloadJson = $payload | ConvertTo-Json -Depth 10

    $status = Invoke-RestMethod -Method POST -Uri $uri -Headers $headers -Body $payloadJson 
    #Check if the App ID has been added to the Catalogue
    if($status.failed_count -gt 0 ){
        Write-Host "Catalogue Update [Failed]"
    }else{
        Write-Host "Catalogue Update [Completed]"
    }
}

#Update Catalogue for Intune Application Name and ID
function Update-ApplicationDetails {
    param(
        [Parameter(Mandatory = $true)]
        $AccessToken,
        [Parameter(Mandatory = $true)]
        $AppID,
        [Parameter(Mandatory = $true)]
        $Intune_Application_name,
        [Parameter(Mandatory = $true)]
        $Intune_Application_id
    )

    ###########################################################
    # Headers and URO for updating the Apps status in catlogue
    ###########################################################
    $headers = @{
        "accept"        = "application/json"
        "Authorization" = "Bearer $AccessToken"
        "Content-Type" = "application/json"
    }
    #URL to create a new App ID.
    $uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/bulk-update"

    Write-Host "Updating catalogue [Name: $($Intune_Application_name) | Object ID: $($Intune_Application_id)]" 
    
    # Build the updates object
    $updates = @{
        Application_Intune_Name = $Intune_Application_name
        Application_Intune_ID = $Intune_Application_id
    }

    # Build the inner object
    $dataload = [PSCustomObject]@{
        AppID   = $AppID.ToString()
        updates = $updates
    }

    # Wrap in array
    $data = @($dataload)

    # Wrap in final payload object
    $payload = @{
        data = $data
    }

    # Convert to JSON
    $payloadJson = $payload | ConvertTo-Json -Depth 10

    $status = Invoke-RestMethod -Method POST -Uri $uri -Headers $headers -Body $payloadJson 
    #Check if the App ID has been added to the Catalogue
    if($status.failed_count -gt 0 ){
        Write-Host "Catalogue Update [Failed]"
        return $false
    }else{
        Write-Host "Catalogue Update [Completed]"
        return $true
    }
}

#Upload an Attachment to catalogue
function Add-CatalogueAttachment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$AccessToken,

        [Parameter(Mandatory)]
        [int]$AppID,

        [Parameter(Mandatory)]
        [string]$FilePath
    )

    if (!(Test-Path $FilePath)) {
        throw "File not found: $FilePath"
    }

    $Uri = "$($env:APP_CATALOGUE_BASE_URL)/applications/$AppID/attachments"

    Add-Type -AssemblyName System.Net.Http

    $Client = $null
    $Content = $null

    try {
        $Client = New-Object System.Net.Http.HttpClient

        $Client.DefaultRequestHeaders.Authorization =
            New-Object System.Net.Http.Headers.AuthenticationHeaderValue(
                "Bearer",
                $AccessToken
            )

        $Client.DefaultRequestHeaders.Accept.ParseAdd("*/*")

        $Content = New-Object System.Net.Http.MultipartFormDataContent

        $FileBytes = [System.IO.File]::ReadAllBytes($FilePath)

        $FileContent = New-Object System.Net.Http.ByteArrayContent(,$FileBytes)

        $MimeType = switch ([System.IO.Path]::GetExtension($FilePath).ToLower()) {
            ".txt" { "text/plain" }
            ".log" { "text/plain" }
            ".json" { "application/json" }
            ".zip" { "application/zip" }
            default { "application/octet-stream" }
        }

        $FileContent.Headers.ContentType =
            [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse($MimeType)

        $Content.Add(
            $FileContent,
            "file",
            [System.IO.Path]::GetFileName($FilePath)
        )

        $Response = $Client.PostAsync($Uri, $Content).Result

        $ResponseBody = $Response.Content.ReadAsStringAsync().Result

        [PSCustomObject]@{
            Success    = $Response.IsSuccessStatusCode
            StatusCode = [int]$Response.StatusCode
            Reason     = $Response.ReasonPhrase
            Body       = $ResponseBody
        }
    }
    finally {
        if ($Content) {
            $Content.Dispose()
        }
        if ($Client) {
            $Client.Dispose()
        }
    }
}