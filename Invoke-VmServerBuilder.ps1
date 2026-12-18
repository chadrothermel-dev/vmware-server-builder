<#
.SYNOPSIS
    Builds one or more VMware vSphere VMs from a CSV queue using VM Templates,
    Guest Customization Specs, and vSphere Backup/Metadata Tags.

.DESCRIPTION
    Designed to run interactively or unattended via Windows Task Scheduler.
    Reads static environment metadata and shared folder paths from
    config/vmware-config.json and provisions VMs defined in one or more CSV files.

    Queue & Protection Guarantees:
      - Uses a shared queue directory (UNC or local) configured in vmware-config.json
        or via -QueueDirectory.
      - Acquires a queue lock file (.vmbuilder.lock) so overlapping runs never collide.
      - Always processes and archives the LATEST CSV file completely before moving
        to the next CSV file.
      - Performs pre-flight schema, duplicate VM, IP/CIDR, tag, and datastore
        free-space checks before provisioning.
      - Sends failure notifications (Windows Event Log, Webhook, and/or Email)
        when any build or connection error occurs.

.PARAMETER CsvPath
    Path to a single CSV file containing VM build requests.

.PARAMETER QueueDirectory
    Path to a shared or local directory containing queued CSV files (*.csv).
    Defaults to paths.queueDirectory in config/vmware-config.json.

.PARAMETER ConfigPath
    Path to the static JSON configuration file. Defaults to ./config/vmware-config.json.

.PARAMETER LogDirectory
    Path to the directory for log files. Defaults to paths.logDirectory in config/vmware-config.json.

.PARAMETER ProcessedDirectory
    Path where successfully processed CSVs and result reports are archived.
    Defaults to paths.processedDirectory in config/vmware-config.json.

.PARAMETER FailedDirectory
    Path where CSVs with one or more failed rows are archived.
    Defaults to paths.failedDirectory in config/vmware-config.json.

.PARAMETER Credential
    PSCredential used to authenticate to vCenter(s).

.PARAMETER SecretName
    Name of a secret stored in Microsoft.PowerShell.SecretManagement (recommended
    for unattended Scheduled Task execution).

.PARAMETER Unattended
    Suppresses interactive prompts. Fails if credentials cannot be resolved non-interactively.

.EXAMPLE
    PS C:\> .\Invoke-VmServerBuilder.ps1 -CsvPath .\samples\sample-build.csv -WhatIf
    Performs a dry run against the sample CSV without modifying vCenter.

.EXAMPLE
    PS C:\> .\Invoke-VmServerBuilder.ps1 -SecretName "vCenter-Automation" -Unattended
    Processes queued CSV files (latest first) unattended using SecretManagement.

.NOTES
    Requires: VMware.PowerCLI (or VCF.PowerCLI) 13.0+, PowerShell 5.1 or 7.x
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium', DefaultParameterSetName = 'Queue')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'SingleFile')]
    [ValidateNotNullOrEmpty()]
    [string]$CsvPath,

    [Parameter(Mandatory = $false, ParameterSetName = 'Queue')]
    [string]$QueueDirectory,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config\vmware-config.json'),

    [Parameter(Mandatory = $false)]
    [string]$LogDirectory,

    [Parameter(Mandatory = $false)]
    [string]$ProcessedDirectory,

    [Parameter(Mandatory = $false)]
    [string]$FailedDirectory,

    [Parameter(Mandatory = $false)]
    [PSCredential]$Credential,

    [Parameter(Mandatory = $false)]
    [string]$SecretName,

    [Parameter(Mandatory = $false)]
    [switch]$Unattended
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region Helper Functions

function Resolve-ConfiguredPath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)]
        [string]$OverridePath,

        [Parameter(Mandatory = $false)]
        [string]$ConfigValue,

        [Parameter(Mandatory = $true)]
        [string]$DefaultRelativePath
    )

    $chosen = if (-not [string]::IsNullOrWhiteSpace($OverridePath)) {
        $OverridePath
    } elseif (-not [string]::IsNullOrWhiteSpace($ConfigValue)) {
        $ConfigValue
    } else {
        $DefaultRelativePath
    }

    if ([System.IO.Path]::IsPathRooted($chosen)) {
        return $chosen
    }
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot $chosen))
}

function Write-BuilderLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $false)]
        [ValidateSet('INFO', 'WARN', 'ERROR', 'SUCCESS')]
        [string]$Level = 'INFO',

        [Parameter(Mandatory = $false)]
        [string]$LogFile
    )

    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $entry = "[$timestamp] [$Level] $Message"

    switch ($Level) {
        'ERROR'   { Write-Error -Message $entry -ErrorAction Continue }
        'WARN'    { Write-Warning -Message $entry }
        'SUCCESS' { Write-Information -MessageData $entry -InformationAction Continue }
        default   { Write-Verbose -Message $entry; Write-Information -MessageData $entry -InformationAction Continue }
    }

    if ($LogFile) {
        $parent = Split-Path -Path $LogFile -Parent
        if ($parent -and -not (Test-Path -Path $parent)) {
            $null = New-Item -Path $parent -ItemType Directory -Force
        }
        Add-Content -Path $LogFile -Value $entry -Encoding UTF8
    }
}

function Send-FailureNotification {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Config,

        [Parameter(Mandatory = $true)]
        [string]$Subject,

        [Parameter(Mandatory = $true)]
        [string]$Body,

        [Parameter(Mandatory = $false)]
        [string]$LogFile
    )

    $notif = $Config.notifications
    if (-not $notif -or -not [bool]$notif.notifyOnFailure) {
        return
    }

    # 1. Windows Event Log
    if ([bool]$notif.writeWindowsEventLog) {
        try {
            $sourceName = 'VMwareServerBuilder'
            if (-not [System.Diagnostics.EventLog]::SourceExists($sourceName)) {
                # Fallback to Application if non-admin cannot register a new event source
                $sourceName = 'Application'
            }
            Write-EventLog -LogName 'Application' -Source $sourceName -EventId 5001 -EntryType Error -Message "$Subject`n`n$Body" -ErrorAction Stop
        }
        catch {
            Write-BuilderLog -Message "Failed to write Windows Event Log: $($_.Exception.Message)" -Level 'WARN' -LogFile $LogFile
        }
    }

    # 2. Webhook (Teams / Slack / Generic JSON)
    if ($notif.webhook -and [bool]$notif.webhook.enabled -and -not [string]::IsNullOrWhiteSpace($notif.webhook.url)) {
        try {
            $payload = @{
                title   = $Subject
                text    = $Body
                host    = $env:COMPUTERNAME
                logFile = $LogFile
                utcTime = (Get-Date).ToUniversalTime().ToString('o')
            } | ConvertTo-Json -Depth 4
            $null = Invoke-RestMethod -Uri $notif.webhook.url -Method Post -ContentType 'application/json' -Body $payload -TimeoutSec 15
        }
        catch {
            Write-BuilderLog -Message "Failed to send webhook notification: $($_.Exception.Message)" -Level 'WARN' -LogFile $LogFile
        }
    }

    # 3. SMTP Email
    if ($notif.email -and [bool]$notif.email.enabled -and -not [string]::IsNullOrWhiteSpace($notif.email.smtpServer)) {
        try {
            $mailParams = @{
                SmtpServer = $notif.email.smtpServer
                Port       = if ($notif.email.port) { [int]$notif.email.port } else { 25 }
                From       = $notif.email.from
                To         = @($notif.email.to)
                Subject    = $Subject
                Body       = $Body
                UseSsl     = [bool]$notif.email.useSsl
                ErrorAction = 'Stop'
            }
            Send-MailMessage @mailParams
        }
        catch {
            Write-BuilderLog -Message "Failed to send email notification: $($_.Exception.Message)" -Level 'WARN' -LogFile $LogFile
        }
    }
}

function ConvertFrom-SubnetOrCidr {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SubnetMaskOrCidr
    )

    $trimmed = $SubnetMaskOrCidr.Trim()
    if ($trimmed -match '^/?(\d{1,2})$') {
        $prefix = [int]$Matches[1]
        if ($prefix -lt 0 -or $prefix -gt 32) {
            throw "Invalid CIDR prefix length: '$SubnetMaskOrCidr'. Must be between 0 and 32."
        }
        if ($prefix -eq 0) {
            return '0.0.0.0'
        }
        $maskInt = ([uint32]::MaxValue) -shl (32 - $prefix)
        $bytes = @(
            (($maskInt -shr 24) -band 0xFF),
            (($maskInt -shr 16) -band 0xFF),
            (($maskInt -shr 8) -band 0xFF),
            ($maskInt -band 0xFF)
        )
        return ($bytes -join '.')
    }

    [ipaddress]$parsed = $null
    if ([ipaddress]::TryParse($trimmed, [ref]$parsed)) {
        return $parsed.IPAddressToString
    }

    throw "Invalid subnet mask or CIDR value: '$SubnetMaskOrCidr'."
}

function ConvertTo-BooleanFlag {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [object]$Value,

        [Parameter(Mandatory = $false)]
        [bool]$Default = $true
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace("$Value")) {
        return $Default
    }
    switch ("$Value".Trim().ToLowerInvariant()) {
        'true'  { return $true }
        '1'     { return $true }
        'yes'   { return $true }
        'y'     { return $true }
        'false' { return $false }
        '0'     { return $false }
        'no'    { return $false }
        'n'     { return $false }
        default { return $Default }
    }
}

function Test-BuildCsvRows {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Rows,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Config
    )

    $requiredColumns = @('VMName', 'vCenter', 'Cluster', 'Datastore', 'Template', 'PortGroup')
    $actualColumns = $Rows[0].PSObject.Properties.Name
    foreach ($col in $requiredColumns) {
        if ($actualColumns -notcontains $col) {
            throw "CSV is missing required column '$col'."
        }
    }

    $seenVmNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $validDiskFormats = @('Thin', 'Thick', 'EagerZeroedThick')
    $rowErrors = [System.Collections.Generic.List[string]]::new()

    $rowNum = 1
    foreach ($row in $Rows) {
        $rowNum++
        $vmName = "$($row.VMName)".Trim()
        if ([string]::IsNullOrWhiteSpace($vmName)) {
            $rowErrors.Add("Row ${rowNum}: VMName is empty.")
            continue
        }
        if ($vmName -notmatch '^[a-zA-Z0-9._-]+$') {
            $rowErrors.Add("Row ${rowNum} ($vmName): VMName contains invalid characters.")
        }
        if (-not $seenVmNames.Add($vmName)) {
            $rowErrors.Add("Row ${rowNum} ($vmName): Duplicate VMName within the same CSV.")
        }

        foreach ($req in $requiredColumns) {
            if ([string]::IsNullOrWhiteSpace("$($row.$req)")) {
                $rowErrors.Add("Row ${rowNum} ($vmName): Missing required value for '$req'.")
            }
        }

        if ($Config.tagCategories.backup.required -and [string]::IsNullOrWhiteSpace("$($row.BackupTag)")) {
            $rowErrors.Add("Row ${rowNum} ($vmName): BackupTag is required.")
        }
        if ($Config.tagCategories.environment.required -and [string]::IsNullOrWhiteSpace("$($row.EnvironmentTag)")) {
            $rowErrors.Add("Row ${rowNum} ($vmName): EnvironmentTag is required.")
        }

        if ($row.PSObject.Properties['DiskFormat'] -and -not [string]::IsNullOrWhiteSpace("$($row.DiskFormat)")) {
            if ($validDiskFormats -notcontains $row.DiskFormat.Trim()) {
                $rowErrors.Add("Row ${rowNum} ($vmName): Invalid DiskFormat '$($row.DiskFormat)'. Allowed: $($validDiskFormats -join ', ').")
            }
        }

        if ($row.PSObject.Properties['IPAddress'] -and -not [string]::IsNullOrWhiteSpace("$($row.IPAddress)")) {
            $ip = $row.IPAddress.Trim()
            if ($ip -ne 'DHCP') {
                [ipaddress]$parsedIp = $null
                if (-not [ipaddress]::TryParse($ip, [ref]$parsedIp)) {
                    $rowErrors.Add("Row ${rowNum} ($vmName): Invalid IPAddress '$ip'.")
                }
                if (-not $row.PSObject.Properties['SubnetMask'] -or [string]::IsNullOrWhiteSpace("$($row.SubnetMask)")) {
                    $rowErrors.Add("Row ${rowNum} ($vmName): SubnetMask is required for static IP '$ip'.")
                } else {
                    try {
                        $null = ConvertFrom-SubnetOrCidr -SubnetMaskOrCidr $row.SubnetMask
                    } catch {
                        $rowErrors.Add("Row ${rowNum} ($vmName): $($_.Exception.Message)")
                    }
                }
            }
        }
    }

    if ($rowErrors.Count -gt 0) {
        throw ("CSV pre-flight validation failed:`n - " + ($rowErrors -join "`n - "))
    }
}

function Resolve-VCenterFolder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FolderPath,

        [Parameter(Mandatory = $true)]
        $Server
    )

    $segments = $FolderPath.Trim('/') -split '/' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    if ($segments.Count -eq 0) {
        return (Get-Folder -Name 'vm' -Type VM -Server $Server | Select-Object -First 1)
    }

    $currentFolder = Get-Folder -Name 'vm' -Type VM -Server $Server | Select-Object -First 1
    foreach ($segment in $segments) {
        $nextFolder = Get-Folder -Name $segment -Location $currentFolder -Type VM -Server $Server -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $nextFolder) {
            throw "vCenter VM folder segment '$segment' in path '$FolderPath' was not found."
        }
        $currentFolder = $nextFolder
    }

    return $currentFolder
}

function Resolve-BuilderCredential {
    [CmdletBinding()]
    [OutputType([PSCredential])]
    param(
        [Parameter(Mandatory = $false)]
        [PSCredential]$ProvidedCredential,

        [Parameter(Mandatory = $false)]
        [string]$SecretName,

        [Parameter(Mandatory = $false)]
        [switch]$Unattended
    )

    if ($ProvidedCredential) {
        return $ProvidedCredential
    }

    if (-not [string]::IsNullOrWhiteSpace($SecretName)) {
        if (-not (Get-Module -ListAvailable -Name 'Microsoft.PowerShell.SecretManagement')) {
            throw "SecretName '$SecretName' was specified, but module 'Microsoft.PowerShell.SecretManagement' is not installed."
        }
        Import-Module -Name 'Microsoft.PowerShell.SecretManagement' -ErrorAction Stop
        $secret = Get-Secret -Name $SecretName -ErrorAction Stop
        if ($secret -is [PSCredential]) {
            return $secret
        }
        throw "Secret '$SecretName' is not a PSCredential object."
    }

    if ($Unattended) {
        return $null
    }

    return (Get-Credential -Message 'Enter vCenter credentials for VMware Server Builder')
}

function Initialize-PowerCLIModule {
    [CmdletBinding()]
    param()

    $powerCliModules = @('VMware.VimAutomation.Core', 'VMware.PowerCLI', 'VCF.PowerCLI')
    $loaded = $false
    foreach ($mod in $powerCliModules) {
        if (Get-Module -ListAvailable -Name $mod) {
            Import-Module -Name $mod -ErrorAction Stop
            $loaded = $true
            break
        }
    }

    if (-not $loaded) {
        throw 'VMware PowerCLI is not installed. Install it via: Install-Module -Name VMware.PowerCLI -Scope CurrentUser'
    }

    $null = Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Scope Session -Confirm:$false -ErrorAction SilentlyContinue
}

function New-VmFromBuilderRow {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Row,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Config,

        [Parameter(Mandatory = $true)]
        $Server,

        [Parameter(Mandatory = $true)]
        [string]$LogFile
    )

    $vmName = $Row.VMName.Trim()
    $clusterName = $Row.Cluster.Trim()
    $datastoreName = $Row.Datastore.Trim()
    $templateName = $Row.Template.Trim()
    $portGroupName = $Row.PortGroup.Trim()
    $specName = if ($Row.PSObject.Properties['CustomizationSpec'] -and -not [string]::IsNullOrWhiteSpace($Row.CustomizationSpec)) {
        $Row.CustomizationSpec.Trim()
    } else {
        $null
    }

    # Check if VM already exists
    $existingVm = Get-VM -Name $vmName -Server $Server -ErrorAction SilentlyContinue
    if ($existingVm) {
        throw "VM '$vmName' already exists on vCenter '$($Server.Name)'."
    }

    # Validate required backup tag if configured
    $backupCategory = $Config.tagCategories.backup.categoryName
    $backupRequired = [bool]$Config.tagCategories.backup.required
    $backupTagName = if ($Row.PSObject.Properties['BackupTag']) { "$($Row.BackupTag)".Trim() } else { '' }
    if ($backupRequired -and [string]::IsNullOrWhiteSpace($backupTagName)) {
        throw "BackupTag is required for VM '$vmName' (category: '$backupCategory')."
    }

    # Resolve vSphere inventory objects
    $cluster = Get-Cluster -Name $clusterName -Server $Server -ErrorAction Stop
    $datastore = Get-Datastore -Name $datastoreName -Server $Server -ErrorAction Stop
    $template = Get-Template -Name $templateName -Server $Server -ErrorAction Stop

    # Resource sizing & datastore capacity check
    $vCpu = if ($Row.PSObject.Properties['vCPU'] -and -not [string]::IsNullOrWhiteSpace($Row.vCPU)) { [int]$Row.vCPU } else { [int]$Config.defaults.vCpu }
    $memoryGB = if ($Row.PSObject.Properties['MemoryGB'] -and -not [string]::IsNullOrWhiteSpace($Row.MemoryGB)) { [int]$Row.MemoryGB } else { [int]$Config.defaults.memoryGB }
    $diskFormat = if ($Row.PSObject.Properties['DiskFormat'] -and -not [string]::IsNullOrWhiteSpace($Row.DiskFormat)) { $Row.DiskFormat.Trim() } else { $Config.defaults.diskFormat }
    $extraDiskGB = if ($Row.PSObject.Properties['ExtraDiskGB'] -and -not [string]::IsNullOrWhiteSpace($Row.ExtraDiskGB)) { [int]$Row.ExtraDiskGB } else { 0 }
    $powerOn = ConvertTo-BooleanFlag -Value $Row.PowerOn -Default ([bool]$Config.defaults.powerOnAfterBuild)

    $minFreeGB = if ($Config.paths -and $null -ne $Config.paths.minDatastoreFreeGB) { [double]$Config.paths.minDatastoreFreeGB } else { 20 }
    $requiredSpaceGB = $minFreeGB + $extraDiskGB
    if ($datastore.FreeSpaceGB -lt $requiredSpaceGB) {
        throw "Datastore '$datastoreName' has $([math]::Round($datastore.FreeSpaceGB, 2)) GB free, below required ${requiredSpaceGB} GB threshold."
    }

    $targetFolder = $null
    if ($Row.PSObject.Properties['Folder'] -and -not [string]::IsNullOrWhiteSpace($Row.Folder)) {
        $targetFolder = Resolve-VCenterFolder -FolderPath $Row.Folder.Trim() -Server $Server
    }

    $portGroup = Get-VDPortgroup -Name $portGroupName -Server $Server -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $portGroup) {
        $portGroup = Get-VirtualPortGroup -Name $portGroupName -Server $Server -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if (-not $portGroup) {
        throw "PortGroup '$portGroupName' not found on vCenter '$($Server.Name)'."
    }

    # Resolve Tags before creating VM so we fail fast on missing tags
    $tagsToAssign = [System.Collections.Generic.List[object]]::new()
    if (-not [string]::IsNullOrWhiteSpace($backupTagName)) {
        $tag = Get-Tag -Name $backupTagName -Category $backupCategory -Server $Server -ErrorAction Stop
        $tagsToAssign.Add($tag)
    }
    if ($Row.PSObject.Properties['EnvironmentTag'] -and -not [string]::IsNullOrWhiteSpace($Row.EnvironmentTag)) {
        $envCat = $Config.tagCategories.environment.categoryName
        $tagsToAssign.Add((Get-Tag -Name $Row.EnvironmentTag.Trim() -Category $envCat -Server $Server -ErrorAction Stop))
    }
    if ($Row.PSObject.Properties['CriticalityTag'] -and -not [string]::IsNullOrWhiteSpace($Row.CriticalityTag)) {
        $critCat = $Config.tagCategories.criticality.categoryName
        $tagsToAssign.Add((Get-Tag -Name $Row.CriticalityTag.Trim() -Category $critCat -Server $Server -ErrorAction Stop))
    }

    # Guest Customization Spec (clone to non-persistent temp spec if static IP is given)
    $tempSpec = $null
    $effectiveSpec = $null
    try {
        if ($specName) {
            $baseSpec = Get-OSCustomizationSpec -Name $specName -Server $Server -ErrorAction Stop
            $ipAddress = if ($Row.PSObject.Properties['IPAddress']) { "$($Row.IPAddress)".Trim() } else { '' }

            if (-not [string]::IsNullOrWhiteSpace($ipAddress) -and $ipAddress -ne 'DHCP') {
                $subnetRaw = if ($Row.PSObject.Properties['SubnetMask'] -and -not [string]::IsNullOrWhiteSpace($Row.SubnetMask)) {
                    $Row.SubnetMask
                } else {
                    throw "SubnetMask is required when static IPAddress '$ipAddress' is specified for '$vmName'."
                }
                $subnetMask = ConvertFrom-SubnetOrCidr -SubnetMaskOrCidr $subnetRaw
                $gateway = if ($Row.PSObject.Properties['Gateway']) { "$($Row.Gateway)".Trim() } else { '' }
                $dnsList = @()
                if ($Row.PSObject.Properties['DNS'] -and -not [string]::IsNullOrWhiteSpace($Row.DNS)) {
                    $dnsList = $Row.DNS -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
                }

                $tempSpecName = "TEMP-$vmName-$(Get-Date -Format 'yyyyMMddHHmmss')"
                if ($PSCmdlet.ShouldProcess($vmName, "Clone OSCustomizationSpec '$specName' to '$tempSpecName' with IP $ipAddress")) {
                    $tempSpec = New-OSCustomizationSpec -Spec $baseSpec -Name $tempSpecName -Type NonPersistent -Server $Server
                    $nicMapping = Get-OSCustomizationNicMapping -OSCustomizationSpec $tempSpec | Select-Object -First 1

                    $nicParams = @{
                        OSCustomizationNicMapping = $nicMapping
                        IpMode                    = 'UseStaticIP'
                        IpAddress                 = $ipAddress
                        SubnetMask                = $subnetMask
                        Confirm                   = $false
                    }
                    if (-not [string]::IsNullOrWhiteSpace($gateway)) {
                        $nicParams['DefaultGateway'] = $gateway
                    }
                    if ($dnsList.Count -gt 0) {
                        $nicParams['Dns'] = $dnsList
                    }
                    $null = Set-OSCustomizationNicMapping @nicParams
                    $effectiveSpec = $tempSpec
                }
            } else {
                $effectiveSpec = $baseSpec
            }
        }

        if (-not $PSCmdlet.ShouldProcess($vmName, "Deploy VM from template '$templateName' on cluster '$clusterName' / datastore '$datastoreName'")) {
            return [pscustomobject]@{
                VMName    = $vmName
                vCenter   = $Server.Name
                Status    = 'WhatIf'
                Message   = "Would deploy from '$templateName' ($vCpu vCPU, $memoryGB GB RAM, PG: $portGroupName, BackupTag: $backupTagName)"
                Timestamp = (Get-Date -Format 'o')
            }
        }

        $newVmParams = @{
            Name              = $vmName
            Template          = $template
            ResourcePool      = $cluster
            Datastore         = $datastore
            DiskStorageFormat = $diskFormat
            Server            = $Server
            Confirm           = $false
        }
        if ($targetFolder) {
            $newVmParams['Location'] = $targetFolder
        }
        if ($effectiveSpec) {
            $newVmParams['OSCustomizationSpec'] = $effectiveSpec
        }

        Write-BuilderLog -Message "Deploying VM '$vmName' from template '$templateName'..." -Level 'INFO' -LogFile $LogFile
        $vm = New-VM @newVmParams

        $notesText = if ($Row.PSObject.Properties['Notes'] -and -not [string]::IsNullOrWhiteSpace($Row.Notes)) {
            "$($Config.defaults.notesPrefix) | $($Row.Notes.Trim())"
        } else {
            "$($Config.defaults.notesPrefix) | Built $(Get-Date -Format 'yyyy-MM-dd')"
        }

        $null = Set-VM -VM $vm -NumCpu $vCpu -MemoryGB $memoryGB -Notes $notesText -Confirm:$false

        $nic = Get-NetworkAdapter -VM $vm | Select-Object -First 1
        if ($nic) {
            $null = Set-NetworkAdapter -NetworkAdapter $nic -Portgroup $portGroup -Confirm:$false
        }

        if ($extraDiskGB -gt 0) {
            Write-BuilderLog -Message "Adding ${extraDiskGB}GB ($diskFormat) extra disk to '$vmName'..." -Level 'INFO' -LogFile $LogFile
            $null = New-HardDisk -VM $vm -CapacityGB $extraDiskGB -StorageFormat $diskFormat -Confirm:$false
        }

        foreach ($tag in $tagsToAssign) {
            $null = New-TagAssignment -Entity $vm -Tag $tag -Confirm:$false
        }

        if ($powerOn) {
            Write-BuilderLog -Message "Powering on VM '$vmName'..." -Level 'INFO' -LogFile $LogFile
            $null = Start-VM -VM $vm -Confirm:$false
        }

        Write-BuilderLog -Message "Successfully built VM '$vmName' on '$($Server.Name)'." -Level 'SUCCESS' -LogFile $LogFile
        return [pscustomobject]@{
            VMName    = $vmName
            vCenter   = $Server.Name
            Status    = 'Succeeded'
            Message   = "Deployed ($vCpu vCPU, ${memoryGB}GB RAM, PG: $portGroupName, BackupTag: $backupTagName, PowerOn: $powerOn)"
            Timestamp = (Get-Date -Format 'o')
        }
    }
    finally {
        if ($tempSpec) {
            Remove-OSCustomizationSpec -OSCustomizationSpec $tempSpec -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
}

#endregion Helper Functions

#region Main Execution

if (-not (Test-Path -Path $ConfigPath)) {
    throw "Static configuration file not found at '$ConfigPath'."
}

$config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$pathsCfg = $config.paths

$QueueDirectory     = Resolve-ConfiguredPath -OverridePath $QueueDirectory     -ConfigValue $pathsCfg.queueDirectory     -DefaultRelativePath 'queue'
$ProcessedDirectory = Resolve-ConfiguredPath -OverridePath $ProcessedDirectory -ConfigValue $pathsCfg.processedDirectory -DefaultRelativePath 'processed'
$FailedDirectory    = Resolve-ConfiguredPath -OverridePath $FailedDirectory    -ConfigValue $pathsCfg.failedDirectory    -DefaultRelativePath 'failed'
$LogDirectory       = Resolve-ConfiguredPath -OverridePath $LogDirectory       -ConfigValue $pathsCfg.logDirectory       -DefaultRelativePath 'logs'

$runDate = Get-Date -Format 'yyyyMMdd'
$logFile = Join-Path $LogDirectory "vm-builder-$runDate.log"

$lockFilePath = $null
$lockAcquired = $false

try {
    # Verify shared queue directory is reachable in Queue mode
    if ($PSCmdlet.ParameterSetName -eq 'Queue') {
        if (-not (Test-Path -Path $QueueDirectory)) {
            $null = New-Item -Path $QueueDirectory -ItemType Directory -Force
        }

        $lockFilePath = Join-Path $QueueDirectory '.vmbuilder.lock'
        if ((Test-Path -Path $lockFilePath) -and -not $WhatIfPreference) {
            $lockItem = Get-Item -Path $lockFilePath
            if ($lockItem.LastWriteTime -gt (Get-Date).AddHours(-4)) {
                Write-BuilderLog -Message "Active queue lock found at '$lockFilePath'. Another builder run is in progress; exiting cleanly." -Level 'WARN' -LogFile $logFile
                exit 0
            }
            Write-BuilderLog -Message "Removing stale queue lock (>4h old) at '$lockFilePath'." -Level 'WARN' -LogFile $logFile
            Remove-Item -Path $lockFilePath -Force -ErrorAction SilentlyContinue
        }

        if (-not $WhatIfPreference) {
            "PID=$PID Host=$env:COMPUTERNAME Started=$((Get-Date).ToString('o'))" | Set-Content -Path $lockFilePath -Encoding UTF8
            $lockAcquired = $true
        }
    }

    # Collect CSV files to process (always latest file first)
    $csvFiles = @()
    if ($PSCmdlet.ParameterSetName -eq 'SingleFile') {
        if (-not (Test-Path -Path $CsvPath)) {
            throw "CSV file not found at '$CsvPath'."
        }
        $csvFiles = @(Get-Item -Path $CsvPath)
    } else {
        $csvFiles = @(
            Get-ChildItem -Path $QueueDirectory -Filter '*.csv' -File |
                Where-Object { $_.Name -notlike '*.tmp' } |
                Sort-Object -Property LastWriteTime -Descending
        )
    }

    if ($csvFiles.Count -eq 0) {
        Write-BuilderLog -Message "No CSV build files found in '$QueueDirectory'. Exiting cleanly." -Level 'INFO' -LogFile $logFile
        exit 0
    }

    Initialize-PowerCLIModule
    $resolvedCred = Resolve-BuilderCredential -ProvidedCredential $Credential -SecretName $SecretName -Unattended:$Unattended

    $overallFailures = 0
    $failureDetails = [System.Collections.Generic.List[string]]::new()

    foreach ($csvFile in $csvFiles) {
        Write-BuilderLog -Message "Processing latest queued CSV: $($csvFile.FullName)" -Level 'INFO' -LogFile $logFile
        $rows = @(Import-Csv -Path $csvFile.FullName)
        if ($rows.Count -eq 0) {
            Write-BuilderLog -Message "CSV '$($csvFile.Name)' is empty. Archiving as processed." -Level 'WARN' -LogFile $logFile
            if (-not $WhatIfPreference -and $PSCmdlet.ParameterSetName -eq 'Queue') {
                if (-not (Test-Path -Path $ProcessedDirectory)) { $null = New-Item -Path $ProcessedDirectory -ItemType Directory -Force }
                Move-Item -Path $csvFile.FullName -Destination (Join-Path $ProcessedDirectory $csvFile.Name) -Force
            }
            continue
        }

        $results = [System.Collections.Generic.List[object]]::new()

        try {
            Test-BuildCsvRows -Rows $rows -Config $config
        }
        catch {
            $overallFailures++
            $validationErr = $_.Exception.Message
            Write-BuilderLog -Message "Pre-flight validation failed for '$($csvFile.Name)': $validationErr" -Level 'ERROR' -LogFile $logFile
            $failureDetails.Add("$($csvFile.Name): $validationErr")

            foreach ($r in $rows) {
                $results.Add([pscustomobject]@{
                    VMName    = $r.VMName
                    vCenter   = $r.vCenter
                    Status    = 'Failed'
                    Message   = "Pre-flight validation error: $validationErr"
                    Timestamp = (Get-Date -Format 'o')
                })
            }

            if (-not $WhatIfPreference) {
                if (-not (Test-Path -Path $FailedDirectory)) { $null = New-Item -Path $FailedDirectory -ItemType Directory -Force }
                $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
                $baseName = [System.IO.Path]::GetFileNameWithoutExtension($csvFile.Name)
                $results | Export-Csv -Path (Join-Path $FailedDirectory "$baseName-results-$stamp.csv") -NoTypeInformation -Encoding UTF8
                if ($PSCmdlet.ParameterSetName -eq 'Queue') {
                    Move-Item -Path $csvFile.FullName -Destination (Join-Path $FailedDirectory "$baseName-$stamp.csv") -Force
                }
            }
            continue
        }

        $rowsByVCenter = $rows | Group-Object -Property vCenter

        foreach ($vcGroup in $rowsByVCenter) {
            $vcName = $vcGroup.Name.Trim()
            $viServer = $null
            try {
                Write-BuilderLog -Message "Connecting to vCenter '$vcName'..." -Level 'INFO' -LogFile $logFile
                $connectParams = @{
                    Server      = $vcName
                    ErrorAction = 'Stop'
                }
                if ($resolvedCred) {
                    $connectParams['Credential'] = $resolvedCred
                }
                $viServer = Connect-VIServer @connectParams

                foreach ($row in $vcGroup.Group) {
                    try {
                        $result = New-VmFromBuilderRow -Row $row -Config $config -Server $viServer -LogFile $logFile -WhatIf:$WhatIfPreference
                        $results.Add($result)
                    }
                    catch {
                        $overallFailures++
                        $errMsg = $_.Exception.Message
                        Write-BuilderLog -Message "Failed building VM '$($row.VMName)': $errMsg" -Level 'ERROR' -LogFile $logFile
                        $failureDetails.Add("$($csvFile.Name) | $($row.VMName): $errMsg")
                        $results.Add([pscustomobject]@{
                            VMName    = $row.VMName
                            vCenter   = $vcName
                            Status    = 'Failed'
                            Message   = $errMsg
                            Timestamp = (Get-Date -Format 'o')
                        })
                    }
                }
            }
            catch {
                $vcErr = $_.Exception.Message
                Write-BuilderLog -Message "Failed connecting to vCenter '$vcName': $vcErr" -Level 'ERROR' -LogFile $logFile
                $failureDetails.Add("$($csvFile.Name) | vCenter '$vcName': $vcErr")
                foreach ($row in $vcGroup.Group) {
                    $overallFailures++
                    $results.Add([pscustomobject]@{
                        VMName    = $row.VMName
                        vCenter   = $vcName
                        Status    = 'Failed'
                        Message   = "vCenter connection error: $vcErr"
                        Timestamp = (Get-Date -Format 'o')
                    })
                }
            }
            finally {
                if ($viServer) {
                    Disconnect-VIServer -Server $viServer -Confirm:$false -ErrorAction SilentlyContinue
                }
            }
        }

        # Complete and archive this CSV before moving to the next CSV
        $hasFileFailures = ($results | Where-Object { $_.Status -eq 'Failed' }).Count -gt 0
        $destDir = if ($hasFileFailures) { $FailedDirectory } else { $ProcessedDirectory }

        if (-not $WhatIfPreference) {
            if (-not (Test-Path -Path $destDir)) {
                $null = New-Item -Path $destDir -ItemType Directory -Force
            }
            $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
            $baseName = [System.IO.Path]::GetFileNameWithoutExtension($csvFile.Name)
            $reportPath = Join-Path $destDir "$baseName-results-$stamp.csv"
            $results | Export-Csv -Path $reportPath -NoTypeInformation -Encoding UTF8

            if ($PSCmdlet.ParameterSetName -eq 'Queue') {
                $archivedCsvPath = Join-Path $destDir "$baseName-$stamp.csv"
                Move-Item -Path $csvFile.FullName -Destination $archivedCsvPath -Force
                Write-BuilderLog -Message "Finished and archived '$($csvFile.Name)' to '$archivedCsvPath'. Report: '$reportPath'" -Level 'INFO' -LogFile $logFile
            }
        }

        $results | Format-Table -AutoSize
    }

    if ($overallFailures -gt 0) {
        $summary = "Completed with $overallFailures failure(s):`n" + ($failureDetails -join "`n")
        Write-BuilderLog -Message $summary -Level 'WARN' -LogFile $logFile
        if (-not $WhatIfPreference) {
            Send-FailureNotification -Config $config -Subject "VMware Server Builder Failure ($overallFailures error(s))" -Body $summary -LogFile $logFile
        }
        exit 1
    }

    Write-BuilderLog -Message 'All queued VM builds completed successfully.' -Level 'SUCCESS' -LogFile $logFile
    exit 0
}
catch {
    $fatalMsg = "Fatal error in Invoke-VmServerBuilder: $($_.Exception.Message)"
    Write-BuilderLog -Message $fatalMsg -Level 'ERROR' -LogFile $logFile
    if ($config -and -not $WhatIfPreference) {
        Send-FailureNotification -Config $config -Subject 'VMware Server Builder Fatal Error' -Body $fatalMsg -LogFile $logFile
    }
    exit 1
}
finally {
    if ($lockAcquired -and $lockFilePath -and (Test-Path -Path $lockFilePath)) {
        Remove-Item -Path $lockFilePath -Force -ErrorAction SilentlyContinue
    }
}

#endregion Main Execution
