Import-Module "$($env:WORKSPACE)\LoginEnterpriseConfig\Scripts\AppUpgradeDetection.psm1"
Import-Module "$($env:WORKSPACE)\LoginEnterpriseConfig\Scripts\AppCatalogueManager.psm1"
Import-Module "$($env:WORKSPACE)/Scripts/UpdateCatalogue.psm1"

$JsonFilePath = Join-Path $env:LEConfigJsonPath -ChildPath $env:LE_VM_inputFileName 

function AppScopeTag{
   param(
        [parameter(Mandatory = $true)]
        [string]$IntuneAppName
    )

    try {
      #Applist.json to fetch the app folder name
        $APPLISTJSONFILENAME = "appList.json"
        $IAF_Source_BINARIESDIRECTORY = "C:\\IntuneAPPFactory\\_work\\$env:IAF_JOBNAME\\$env:IAF_BUILD\\s" 
        Write-Host "IAF Source Directory : $IAF_Source_BINARIESDIRECTORY"
        $APPLISTJSONFILEPATH = Join-Path -Path $IAF_Source_BINARIESDIRECTORY -ChildPath $APPLISTJSONFILENAME

        $APPLISTJSONFILECONTENT = (Get-Content -Path $APPLISTJSONFILEPATH | ConvertFrom-Json).Apps
        
        #============= Put inside Loop =========
        
        $AppFoldername = ($APPLISTJSONFILECONTENT | Where-Object {$_.IntuneAppName -eq $IntuneAppName}).AppFolderName

        $AppJsonPath = Join-path -Path ( Join-Path -Path $IAF_Source_BINARIESDIRECTORY -child "Apps") -ChildPath ( Join-Path -Path $AppFoldername -child "App.json")

        $AppJson = Get-Content -Path $AppJsonPath | ConvertFrom-Json

        $AppScopeTag= $AppJson.Information.ScopeTagName

        $tags = $AppScopeTag | ConvertTo-Json
        return $tags
    }
    catch {
      Write-Output "PS_ERROR_DESC= Error in while reading AO e-mail for Application from applist json in checkappCatalogueStatus.ps1 script: $_"
      exit 1 
    }
        
}
# Updates phase to 'Dev Testing' and sets AMC_Status to 'In Progress' via bulk-update endpoint.
# Called when an app moves from Packaging into the test pipeline.
function Update-AppCataloguePhase {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AccessToken,
        [Parameter(Mandatory = $true)]
        [string]$IntuneAppName,
        [Parameter(Mandatory = $true)]
        [string]$AppID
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

    $Uri_Target_Platforms = "$($env:APP_CATALOGUE_BASE_URL)/applications/$($AppID)?fields=Target_Platforms"
    $response = Invoke-RestMethod -Method GET -Uri $Uri_Target_Platforms -Headers $headers_fetch -ErrorAction Stop

    $scopes_status = @()
    foreach ($scope in $response.Target_Platforms) {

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
                Write-Host "[$IntuneAppName ($AppID)] -> Phase 'Failed' to changed. Error: $($status.results.message)"
            }
        }
        catch{
            Write-Output "PS_ERROR_DESC= Failed to change phase in catalogue for AppID $AppID : $($_.Exception.Message)"
            Exit 1
        }
    }
    else{
        Write-Host "[$IntuneAppName ($AppID)] -> No Scope detected [Failed]"
    }
}
# Get credentials from environment variables
$Username = $env:APP_CATALOGUE_USERNAME
$Password = $env:APP_CATALOGUE_SECRET
try {
    Write-Host "=== App Catalogue Service Check Started ==="
    Write-Host "Reading apps JSON from: $JsonFilePath"
    
    # Validate JSON file exists
    if (-not (Test-Path $JsonFilePath)) {
        Write-Output "PS_ERROR_DESC= JSON file not found at: $JsonFilePath"
        exit 1
    }
    
    # Load JSON data
    $jsonObject = Get-Content -Path $JsonFilePath | ConvertFrom-Json
    $appsList = $jsonObject.Apps
    
    Write-Host "Total apps to check: $($appsList.Count)"
    
    $AccessToken = Get-CatalogueAccessToken -clientSecret $env:CLIENT_SECRET
    
    # Process each app
    foreach ($app in $appsList) {
        $AppId = $app.AppId
        Write-Host "App Id : $AppId"
        $IntuneAppName = $app.IntuneAppName
        
        Write-Host "`n--- Checking: $IntuneAppName (AppId: $AppId) ---"
        
        try {
            # Query App Catalogue to get current phase/status
            #$catalogueStatus = Get-AppCatalogueStatus -AccessToken $AccessToken -AppID $AppId
            
            #Write-Host "  Phase: $($catalogueStatus.Phase)"
            #Write-Host "  Status: $($catalogueStatus.Status)"
            #$result = Update-AppCataloguePhase -AccessToken $AccessToken -IntuneAppName $IntuneAppName -AppID $AppId
            Write-Host "App status change from packaging to Dev testing : $result"
            
        } catch {
            Write-Output "PS_ERROR_DESC= An unexpected error occurred while updating App Catalogue status for $IntuneAppName : $($_.Exception.Message)"
            exit 1
        }
    }
} catch {
    Write-Output "PS_ERROR_DESC= Error in App Catalogue Service Check: $($_.Exception.Message)"
    exit 1
}
