<#
.SYNOPSIS
    This script processes the AppsPackageList.json file in the pipeline working folder to create the app package folder and download the installer executable.

.DESCRIPTION
    This script processes the AppsPackageList.json file in the pipeline working folder to create the app package folder and download the installer executable.

.EXAMPLE
    .\Save-Installer.ps1

.NOTES
    FileName:    Save-Installer.ps1
    Author:      Nickolaj Andersen
    Contact:     @NickolajA
    Created:     2022-04-04
    Updated:     2024-03-04

    Version history:
    1.0.0 - (2022-04-04) Script created
    1.0.1 - (2023-06-14) Added support for download setup files from storage account
    1.0.2 - (2024-03-04) Added support for decompressing downloaded setup archive files and finding setup file within archive
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [ValidateNotNullOrEmpty()]
    [string]$StorageAccountAccessKey = $env:SA_SECRET,
    
    [ValidateNotNullOrEmpty()]
    [string]$GITHUB_PAT = $env:GIT_PAT_PSW
)
Process {
    # Functions
    function Save-File {
        param (
            [parameter(Mandatory = $true, HelpMessage = "Specify the download URL.")]
            [ValidateNotNullOrEmpty()]
            [string]$URI,
    
            [parameter(Mandatory = $true, HelpMessage = "Specify the download path.")]
            [ValidateNotNullOrEmpty()]
            [string]$Path,

            [parameter(Mandatory = $true, HelpMessage = "Specify the output file name of downloaded file.")]
            [ValidateNotNullOrEmpty()]
            [string]$Name
        )
        Begin {
            # Force usage of TLS 1.2 connection
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

            # Set TLS to different versions incase of VideoLan VLC
            if ($Name -like "*vlc*"){[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls, [Net.SecurityProtocolType]::Tls11, [Net.SecurityProtocolType]::Tls12, [Net.SecurityProtocolType]::Tls13}

            # Disable the Invoke-WebRequest progress bar for faster downloads
            $ProgressPreference = [System.Management.Automation.ActionPreference]::SilentlyContinue

            # Initialize download retry variables
            $RetryCount = 0
            $RetryLimit = 3
            $RetryDelay = 5
        }
        Process {
            # Create path if it doesn't exist
            if (-not(Test-Path -Path $Path -PathType "Container")) {
                Write-Output -InputObject "Attempting to create provided path: $($Path)"

                try {
                    $NewPath = New-Item -Path $Path -ItemType "Container" -ErrorAction "Stop"
                }
                catch [System.Exception] {
                    Write-Warning -Message "Failed to create '$($Path)' with error message: $($_.Exception.Message)"
                }
            }

            # Download installer file with retry logic
            do {
                try {
                    $OutFilePath = Join-Path -Path $Path -ChildPath $Name
                    if ($URI -match "github\.developer\.allianz\.io/(.*)/releases") {
                        $GitHubtoken = $GITHUB_PAT
                        $repo = $matches[1]  # Extracted Repo Address
                        $headers = New-Object "System.Collections.Generic.Dictionary[[String],[String]]"
                        $headers.Add("Authorization", "token $GitHubtoken")
                       
                        # Invoke-WebRequest parameters
                        Write-Verbose -Message "Determining latest release ID"
                        $releases = "https://github.developer.allianz.io/api/v3/repos/$repo/releases/latest"
                        $id = ((Invoke-WebRequest $releases -Headers $headers -UseBasicParsing | ConvertFrom-Json)[0].assets | where-object { $_.name -eq $Name })[0].id			
                        
                        #Create a download URL
                        $download = "https://" + $GitHubtoken + ":@github.developer.allianz.io/api/v3/repos/$repo/releases/assets/$id"
                        Write-Verbose -Message "Download URL of latest release with ID : https://github.developer.allianz.io/api/v3/repos/$repo/releases/assets/$id"
                        $URI = $download
                        $headers.Add("Accept", "application/octet-stream")
				    } 
                    Invoke-WebRequest -Uri $URI -OutFile $OutFilePath -Headers $headers -UseBasicParsing -UserAgent "wget" -ErrorAction "Stop"
                }
                catch [System.Exception] {
                    Write-Warning -Message "Failed to download file from  https://github.developer.allianz.io/api/v3/repos/$repo/releases/assets/$id with error message: $($_.Exception.Message)"
                    Write-Warning -Message "Retrying in $($RetryDelay) seconds"
                    Start-Sleep -Seconds $RetryDelay
                    $RetryCount++
                }
            }
            while ($RetryCount -lt $RetryLimit -and -not(Test-Path -Path $OutFilePath))
        }
    }
    function Save-WingetInstaller{
        param(
            [parameter(Mandatory = $true, HelpMessage = "Specify the App ID for winget download.")]
            [ValidateNotNullOrEmpty()]
            [string]$AppID,
        
            [parameter(Mandatory = $true, HelpMessage = "Specify the download path.")]
            [ValidateNotNullOrEmpty()]
            [string]$Path,

            [parameter(Mandatory = $true, HelpMessage = "Specify the download path.")]
            [ValidateNotNullOrEmpty()]
            [string]$IntuneAppName,

            [parameter(Mandatory = $true, HelpMessage = "Specify the download installer file type.")]
            [ValidateNotNullOrEmpty()]
            [string]$InstallerType
        )
        # $AppID = $App.AppId; $Path=$AppSetupFolderPath; $InstallerType = $App.InstallerType


        $AppListPath = Join-Path -Path $env:BUILD_SOURCESDIRECTORY -ChildPath "appList.json"
        $AppListContent = Get-Content -Path $AppListPath | ConvertFrom-Json
        $CommandLine = ($AppListContent.Apps | Where-Object {$_.IntuneAppName -eq $IntuneAppName}).Commandline
        $InstallerType = if ($InstallerType -match '^\.' ) { $InstallerType } else { ".$InstallerType" }

        #Email HTML template path incase of installer type mismatch
        $IntuneTemplateFileName = "EmailTemplates\WingetInstallerNotification.html"
        $TemplatePath = Join-Path -Path (Join-Path -Path $env:BUILD_SOURCESDIRECTORY -ChildPath "configs") -ChildPath $IntuneTemplateFileName  # Path to the HTML template
        $EmailjsonPath = Join-Path -Path (Join-Path -Path $env:BUILD_SOURCESDIRECTORY -ChildPath "configs") -ChildPath "EmailRecipients.json"
        $Recipientdata = Get-Content $EmailjsonPath | ConvertFrom-Json

        $EmailTo = $Recipientdata.WingetInstallerFailure.To
        $EmailCC = $Recipientdata.WingetInstallerFailure.CC

        # Output Object for installed file
        $Download = [PSCustomObject]@{
            "FileName" = $null
            "status" = $null
        }

        #Download the winget installer files
        $WingetDownloader = winget download $AppId @($CommandLine -split ' ') --download-directory $Path --source winget --accept-source-agreements --accept-package-agreements

        #Get File name fo the installer
        $InstallerFile = (Get-ChildItem $AppSetupFolderPath -File | Where-Object { $_.Extension -eq $InstallerType}|Select-Object -First 1).Name

        if($InstallerFile){
            $Download.FileName = $InstallerFile
            $Download.status = "Success"
        }
        else{
            #Fetch non-installer files
            $InstallerFile = (Get-ChildItem $AppSetupFolderPath -File | Where-Object { $_.Extension -ne $InstallerType}).Name
            $Download.FileName = $InstallerFile
            $Download.status = "Failed"

            # Read the HTML Template
            $HTMLTemplate = Get-Content -Path $TemplatePath -Raw
            $FileListHtml = ($InstallerFile | ForEach-Object {" <li> $_</li>"}) -join "`n"

            # Inject Email content Rows into Template
            $HTMLReport =  $HTMLTemplate -replace "{{ExpectedInstallerType}}", $InstallerType -replace "{{FileListHtml}}", $FileListHtml
            $Subject = "PLEASE IGNORE: Review Required: [$IntuneAppName] Unexpected Installer Files Received"
            Send-ScriptNotificationEmail -Subject $Subject -Recipient $EmailTo -Body $HTMLReport -CC $EmailCC -TMUusername $env:SMTP_USERNAME -TMUpassword $env:SMTP_PASSWORD
        }

        #Remove non-installer files
        Get-ChildItem $Path -File | Where-Object { $_.Extension -ne $InstallerType} | Remove-Item -Force

        return $Download

    }
    function Get-StorageAccountBlobContent {
        param (
            [parameter(Mandatory = $true, HelpMessage = "Specify the storage account name.")]
            [ValidateNotNullOrEmpty()]
            [string]$StorageAccountName,
    
            [parameter(Mandatory = $true, HelpMessage = "Specify the storage account container name.")]
            [ValidateNotNullOrEmpty()]
            [string]$ContainerName,

            [parameter(Mandatory = $true, HelpMessage = "Specify the name of the blob.")]
            [ValidateNotNullOrEmpty()]
            [string]$BlobName,

            [parameter(Mandatory = $true, HelpMessage = "Specify the download path.")]
            [ValidateNotNullOrEmpty()]
            [string]$Path,

            [parameter(Mandatory = $true, HelpMessage = "Specify the output file name of downloaded file.")]
            [ValidateNotNullOrEmpty()]
            [string]$NewName
        )
        process {
            # Create path if it doesn't exist
            if (-not(Test-Path -Path $Path -PathType "Container")) {
                Write-Output -InputObject "Attempting to create provided path: $($Path)"

                try {
                    $NewPath = New-Item -Path $Path -ItemType "Container" -ErrorAction "Stop"
                }
                catch [System.Exception] {
                    throw "$($MyInvocation.MyCommand): Failed to create '$($Path)' with error message: $($_.Exception.Message)"
                }
            }

            # Create storage account context using access key
            $StorageAccountContext = New-AzStorageContext -StorageAccountName $StorageAccountName -StorageAccountKey $StorageAccountAccessKey
    
            try {
                # Retrieve the setup installer file from storage account
                Write-Output -InputObject "Downloading '$($BlobName)' in container '$($ContainerName)' from storage account: $($StorageAccountName)"
                $SetupFile = Get-AzStorageBlobContent -Context $StorageAccountContext -Container $ContainerName -Blob $BlobName -Destination $Path -Force -ErrorAction "Stop"

                # Rename downloaded file
                $SetupFilePath = Join-Path -Path $Path -ChildPath $BlobName
                if (Test-Path -Path $SetupFilePath) {
                    try {
                        Write-Output -InputObject "Renaming downloaded setup file to: $($NewName)"
                        Rename-Item -Path $SetupFilePath -NewName $NewName -Force -ErrorAction "Stop"
                    }
                    catch [System.Exception] {
                        throw "$($MyInvocation.MyCommand): Failed to rename downloaded setup file with error message: $($_.Exception.Message)"
                    }
                }
                else {
                    throw "$($MyInvocation.MyCommand): Could not find file after attempted download operation from storage account"
                }
            }
            catch [System.Exception] {
                throw "$($MyInvocation.MyCommand): Failed to download file from '$($URI)' with error message: $($_.Exception.Message)"
            }
        }
    }
    function Send-ScriptNotificationEmail {
        param(
            [Parameter(Mandatory = $true)]$Subject,
            [Parameter(Mandatory = $true)]$Recipient,
            [Parameter(Mandatory = $true)]$CC,
            [Parameter(Mandatory = $true)]$Body,
            [Parameter(Mandatory = $true)]$TMUusername,
            [Parameter(Mandatory = $true)]$TMUpassword
        )
        #Set Variables
        $smtpServer = "tmu-cs.mail.allianz"
        $smtpFrom = "extern.iaftu01_non-personal-identity@allianz.com"
        $messageSubject = $Subject
    
        $UserName = $TMUusername
        $Password = ConvertTo-SecureString $TMUpassword -AsPlainText -Force
        $credentials = New-Object System.Management.Automation.PSCredential($UserName, $Password)
    
        Send-MailMessage -SmtpServer $smtpServer -Credential $credentials -Cc $CC -Port "587" -From $smtpFrom -To $Recipient -Subject $messageSubject -Body $Body -BodyAsHtml -UseSsl -Priority High
    }

    Import-Module "$($env:WORKSPACE)/Scripts/UpdateCatalogue.psm1"

    # Intitialize variables
    $AppsPrepareListFileName = "AppsPrepareList.json"
    $AppsPrepareListFilePath = Join-Path -Path $env:BUILD_BINARIESDIRECTORY -ChildPath $AppsPrepareListFileName

    # Read content from AppsDownloadList.json file created in previous stage
    $AppsDownloadListFileName = "AppsDownloadList.json"
    $AppsDownloadListFilePath = Join-Path -Path (Join-Path -Path $env:BUILD_ARTIFACTSTAGINGDIRECTORY -ChildPath "AppsDownloadList") -ChildPath $AppsDownloadListFileName
    if (Test-Path -Path $AppsDownloadListFilePath) {
        # Construct list of applications to be processed in the next stage
        $AppsPrepareList = New-Object -TypeName "System.Collections.ArrayList"
        
        # Read content from AppsDownloadList.json file and convert from JSON format
        Write-Output -InputObject "Reading contents from: $($AppsDownloadListFilePath)"
        $AppsDownloadList = Get-Content -Path $AppsDownloadListFilePath | ConvertFrom-Json

        # Process each application in list and download installer
        foreach ($App in $AppsDownloadList) {
            Write-Output -InputObject "[APPLICATION: $($App.IntuneAppName)] - Initializing"

            # Construct directory structure for setup installers of the current app item based on pipeline workspace directory path and app package folder name property
            $AppSetupFolderPath = Join-Path -Path $env:PIPELINE_WORKSPACE -ChildPath "Installers\$($App.AppFolderName)"

            # Construct directory structure for downloaded icons of current app item based on pipeline workspace directory path and app package folder name property
            $AppIconFolderPath = Join-Path -Path $env:PIPELINE_WORKSPACE -ChildPath "Icons\$($App.AppFolderName)"

            try {
                # Save installer based on the source type
                switch ($App.AppSource) {
                    "StorageAccount" {
                        Write-Output -InputObject "Attempting to download '$($App.BlobName)' from: $($App.URI)"
                        Get-StorageAccountBlobContent -StorageAccountName $App.StorageAccountName -ContainerName $App.StorageAccountContainerName -BlobName $App.BlobName -Path $AppSetupFolderPath -NewName $App.AppSetupFileName -ErrorAction "Stop"
                    }
                    "Winget" {
                        Write-Output -InputObject "Attempting to download '$($App.AppSetupFileName)' from: winget"
                        $WingetDownload = Save-WingetInstaller -AppID $App.AppId -Path $AppSetupFolderPath -IntuneAppName $App.IntuneAppName -InstallerType $App.InstallerType  -ErrorAction "Stop"
                        if($WingetDownload.status -eq "Success"){$App.AppSetupFileName = $WingetDownload.FileName}
                        else {Write-Output "Incorrect Installer files detected for $($App.IntuneAppName) [$((($WingetDownload | Select-Object -ExpandProperty FileName) -join ', '))]"; continue}
                    }
                    default {
                        Write-Output -InputObject "Attempting to download '$($App.AppSetupFileName)' from: $($App.URI)"
                        Save-File -URI $App.URI -Path $AppSetupFolderPath -Name $App.AppSetupFileName -ErrorAction "Stop"
                    }
                }
                if($WingetDownload.status -eq "Failed"){$WingetDownload = $null;continue}
                Write-Output -InputObject "Successfully downloaded installer"

                try {
                    # Save icon file if provided
                    if ($App.IconURI) {
                        Write-Output -InputObject "Attempting to download icon file from: $($App.IconURI)"
                        Save-File -URI $App.IconURI -Path $AppIconFolderPath -Name "Icon.png" -ErrorAction "Stop"
                        Write-Output -InputObject "Successfully downloaded icon file"
                    }

                    try {
                        # Construct path to downloaded setup file
                        $AppSetupFilePath = Join-Path -Path $AppSetupFolderPath -ChildPath $App.AppSetupFileName
    
                        # Expand compressed installer file if required
                        Write-Output -InputObject "Checking if downloaded file is a zip file"
                        if (($App.FileExtension -like "zip") -or ([System.IO.Path]::GetExtension($AppSetupFilePath).TrimStart(".") -like "zip")) {
                            Write-Output -InputObject "Attempting to expand downloaded zip file"

                            $InstallerType = $App.InstallerType
                            $InstallerType = if ($InstallerType -match '^\.' ) { $InstallerType } else { ".$InstallerType" }
                            if($InstallerType -eq ".zip" -and $App.AppSource -eq "Winget"){
                                Write-Output -InputObject "Installer Type [Winget] = '.zip' . Unzip not required!!"
                            }
                            else{
                                Expand-Archive -Path $AppSetupFilePath -DestinationPath $AppSetupFolderPath -ErrorAction "Stop"
                                Write-Output -InputObject "Successfully expanded zip file"
                            }
    
                            try {
                                # Find applicable setup file name based on known extensions within extracted archive
                                $AppSetupFileName = Get-ChildItem -Path $AppSetupFolderPath -File | Where-Object {  $PSItem.Extension -like ".msix" -or $PSItem.Extension -like ".exe" -or $PSItem.Extension -like ".msi" -or $PSItem.Extension -like ".msp" -or $PSItem.Extension -like ".ps1" -or $PSItem.Extension -like $InstallerType} | Sort-Object -Property "LastModified" -Descending | Select-Object -First 1 -ExpandProperty "Name" #$AppSetupFileName = Get-ChildItem -Path $AppSetupFolderPath -File | Where-Object { $PSItem.Extension -like ".exe" -or $PSItem.Extension -like ".msi" } | Select-Object -ExpandProperty "Name"
                            }
                            catch [System.Exception] {
                                Write-Warning -Message "Failed to find valid setup file within expanded zip file with error message: $($_.Exception.Message)"
                            }
    
                            try {
                                # Remove downloaded zip file after successful expansion
                                
                                if(-not($InstallerType -eq ".zip" -and $App.AppSource -eq "Winget")){
                                    Write-Output -InputObject "Removing downloaded zip file"
                                    Remove-Item -Path $AppSetupFilePath -Force -ErrorAction "Stop" -Confirm:$false
                                }
                                
                            }
                            catch [System.Exception] {
                                Write-Warning -Message "Failed to remove downloaded zip file with error message: $($_.Exception.Message)"
                            }
                        }
                        else {
                            Write-Output -InputObject "No need to expand downloaded file, file extension is not a zip file"
    
                            # Handle setup file name variable
                            $AppSetupFileName = $App.AppSetupFileName
                        }
                    }
                    catch [System.Exception] {
                        Write-Warning -Message "Failed to expand downloaded zip file with error message: $($_.Exception.Message)"
                    }
    
                    # Validate setup installer was successfully downloaded
                    $AppSetupFilePath = Join-Path -Path $AppSetupFolderPath -ChildPath $AppSetupFileName
                    if (Test-Path -Path $AppSetupFilePath) {
                        # Construct new application custom object with required properties
                        $AppListItem = [PSCustomObject]@{
                            "IntuneAppName" = $App.IntuneAppName
                            "IntuneAppNamingConvention" = $App.IntuneAppNamingConvention
                            "AppPublisher" = $App.AppPublisher
                            "AppFolderName" = $App.AppFolderName
                            "AppSetupFileName" = $AppSetupFileName
                            "AppSetupFolderPath" = $AppSetupFolderPath
                            "AppSetupVersion" = $App.AppSetupVersion
                            "IconURL" = $App.IconURL
                        }
    
                        # Add to list of applications to be published
                        $AppsPrepareList.Add($AppListItem) | Out-Null
                    }
                    else {
                        Write-Warning -Message "Could not detect downloaded setup installer"
                        Write-Warning -Message "Application will not be added to app prepare list"
                    }
    
                    # Handle current application output completed message
                    Write-Output -InputObject "[APPLICATION: $($App.IntuneAppName)] - Completed"
                }
                catch [System.Exception] {
                    Write-Warning -Message "Failed to download icon file with error message: $($_.Exception.Message)"
                }
            }
            catch [System.Exception] {
                Write-Warning -Message "Failed to download content for application: $($App.IntuneAppName)"
                Write-Warning -Message "Application will not be added to app prepare list"
            }
        }

        # Construct new json file with new applications to be published
        $token = Get-CatalogueAccessToken -clientSecret $env:CLIENT_SECRET #Created token for catalogue entry

        if ($AppsPrepareList.Count -ge 1) {
            $AppsPrepareListJSON = $AppsPrepareList | ConvertTo-Json -Depth 3
            Write-Output -InputObject "Creating '$($AppsPrepareListFileName)' in: $($AppsPrepareListFilePath)"
            Write-Output -InputObject "App list file contains the following items: $($AppsPrepareList.IntuneAppName -join ", ")"
            Out-File -InputObject $AppsPrepareListJSON -FilePath $AppsPrepareListFilePath -NoClobber -Force

            #Update catalogue only for failed apps
            $FailedApps = $AppsDownloadList | Where-Object { $_.IntuneAppName -notin $AppsPrepareList.IntuneAppName }
            if($FailedApps.Count -ne 0) {
                Write-Output -InputObject "Failed Apps: $($FailedApps.IntuneAppName -join ', ')"
                Update-CatlogueStatus -AccessToken $token -Apps $FailedApps -Reason "IAF - Evergreen Source download failed"
            }

        }

        # Handle next stage execution or not if no new applications are to be published
        if ($AppsPrepareList.Count -eq 0) {
            # Don't allow pipeline to continue
            Write-Output -InputObject "No new applications to be prepared, aborting pipeline"
            $BinaryLocation = Join-Path -Path $env:BUILD_BINARIESDIRECTORY -ChildPath "AppsDownloadList.json"
            Update-CatlogueStatus -AccessToken $token -Apps "All" -InputFilePath $BinaryLocation  -Reason "IAF - Evergreen Source download failed"
        }
        else {
            #Set the Packaging_Phase_Start_Time
            $timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.ffffffZ")
            foreach ($app in $AppsPrepareList) {
                $AppID = Get-AppID -AppName $app.IntuneAppName
                Write-Host "Updating Packaging Phase Start Time for $($app.IntuneAppName) [$AppID]"
                Update-PhaseTime -AccessToken $token -Time $timestamp  -Phase_Field "Packaging_Phase_Start_Time" -AppID $AppID
            }
            # Allow pipeline to continue
            Write-Output -InputObject "Allow pipeline to continue"
        }
    }
    else {
        Write-Output -InputObject "PS_ERROR_DESC= Failed to locate required $($AppsDownloadListFileName) file in build artifacts staging directory, aborting pipeline"
        exit 1
    }
}
