<#
.SYNOPSIS
    Builds one or more VMware vSphere VMs from a CSV queue using VM Templates,
    Guest Customization Specs, and vSphere Backup/Metadata Tags.

.DESCRIPTION
    Designed to run interactively or unattended via Windows Task Scheduler.
    Reads static environment metadata from config/vmware-config.json and
    provisions VMs defined in one or more CSV files.

    For each VM row, the script:
      1. Validates target vCenter, Cluster, Datastore, Folder, Template, PortGroup, and Tags.
      2. Clones the selected OS Customization Spec to a temporary non-persistent spec
         when static IP settings are provided (avoiding mutation of master specs).
      3. Deploys the VM from template with the requested vCPU, RAM, disk format, and extra disk.
      4. Assigns the target network port group and required vSphere tags (e.g., Backup-Policy).
      5. Optionally powers on the VM and writes an audit log + per-run results CSV.

    When processing a queue directory (-QueueDirectory), completed CSVs are moved
    to the processed/ (or failed/) folder so subsequent scheduled runs do not
    re-provision the same VMs.

.PARAMETER CsvPath
    Path to a single CSV file containing VM build requests.

.PARAMETER QueueDirectory
    Path to a directory containing queued CSV files (*.csv). Defaults to ./queue.

.PARAMETER ConfigPath
    Path to the static JSON configuration file. Defaults to ./config/vmware-config.json.

.PARAMETER LogDirectory
    Path to the directory for log files. Defaults to ./logs.

.PARAMETER ProcessedDirectory
    Path where successfully processed CSVs and result reports are archived. Defaults to ./processed.

.PARAMETER FailedDirectory
    Path where CSVs with one or more failed rows are archived. Defaults to ./failed.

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
    PS C:\> .\Invoke-VmServerBuilder.ps1 -QueueDirectory .\queue -SecretName "vCenter-Automation" -Unattended
    Processes all queued CSV files unattended using a SecretManagement credential.

.NOTES
    Requires: VMware.PowerCLI (or VCF.PowerCLI) 13.0+, PowerShell 5.1 or 7.x
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium', DefaultParameterSetName = 'Queue')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'SingleFile')]
    [ValidateNotNullOrEmpty()]
    [string]$CsvPath,

    [Parameter(Mandatory = $false, ParameterSetName = 'Queue')]
    [ValidateNotNullOrEmpty()]
    [string]$QueueDirectory = (Join-Path $PSScriptRoot 'queue'),

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config\vmware-config.json'),

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$LogDirectory = (Join-Path $PSScriptRoot 'logs'),

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ProcessedDirectory = (Join-Path $PSScriptRoot 'processed'),

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$FailedDirectory = (Join-Path $PSScriptRoot 'failed'),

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

    # Resource sizing
    $vCpu = if ($Row.PSObject.Properties['vCPU'] -and -not [string]::IsNullOrWhiteSpace($Row.vCPU)) { [int]$Row.vCPU } else { [int]$Config.defaults.vCpu }
    $memoryGB = if ($Row.PSObject.Properties['MemoryGB'] -and -not [string]::IsNullOrWhiteSpace($Row.MemoryGB)) { [int]$Row.MemoryGB } else { [int]$Config.defaults.memoryGB }
    $diskFormat = if ($Row.PSObject.Properties['DiskFormat'] -and -not [string]::IsNullOrWhiteSpace($Row.DiskFormat)) { $Row.DiskFormat.Trim() } else { $Config.defaults.diskFormat }
    $extraDiskGB = if ($Row.PSObject.Properties['ExtraDiskGB'] -and -not [string]::IsNullOrWhiteSpace($Row.ExtraDiskGB)) { [int]$Row.ExtraDiskGB } else { 0 }
    $powerOn = ConvertTo-BooleanFlag -Value $Row.PowerOn -Default ([bool]$Config.defaults.powerOnAfterBuild)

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

        # Pick a host in the cluster or target the cluster ResourcePool
        $newVmParams = @{
            Name                 = $vmName
            Template             = $template
            ResourcePool         = $cluster
            Datastore            = $datastore
            DiskStorageFormat    = $diskFormat
            Server               = $Server
            Confirm              = $false
        }
        if ($targetFolder) {
            $newVmParams['Location'] = $targetFolder
        }
        if ($effectiveSpec) {
            $newVmParams['OSCustomizationSpec'] = $effectiveSpec
        }

        Write-BuilderLog -Message "Deploying VM '$vmName' from template '$templateName'..." -Level 'INFO' -LogFile $LogFile
        $vm = New-VM @newVmParams

        # Configure vCPU, RAM, and Notes
        $notesText = if ($Row.PSObject.Properties['Notes'] -and -not [string]::IsNullOrWhiteSpace($Row.Notes)) {
            "$($Config.defaults.notesPrefix) | $($Row.Notes.Trim())"
        } else {
            "$($Config.defaults.notesPrefix) | Built $(Get-Date -Format 'yyyy-MM-dd')"
        }

        $null = Set-VM -VM $vm -NumCpu $vCpu -MemoryGB $memoryGB -Notes $notesText -Confirm:$false

        # Configure Network Adapter Port Group
        $nic = Get-NetworkAdapter -VM $vm | Select-Object -First 1
        if ($nic) {
            $null = Set-NetworkAdapter -NetworkAdapter $nic -Portgroup $portGroup -Confirm:$false
        }

        # Add extra hard disk if requested
        if ($extraDiskGB -gt 0) {
            Write-BuilderLog -Message "Adding ${extraDiskGB}GB ($diskFormat) extra disk to '$vmName'..." -Level 'INFO' -LogFile $LogFile
            $null = New-HardDisk -VM $vm -CapacityGB $extraDiskGB -StorageFormat $diskFormat -Confirm:$false
        }

        # Apply vSphere Tags (Backup-Policy, Environment, Criticality)
        foreach ($tag in $tagsToAssign) {
            $null = New-TagAssignment -Entity $vm -Tag $tag -Confirm:$false
        }

        # Power on VM if requested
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

$runDate = Get-Date -Format 'yyyyMMdd'
$logFile = Join-Path $LogDirectory "vm-builder-$runDate.log"

if (-not (Test-Path -Path $ConfigPath)) {
    throw "Static configuration file not found at '$ConfigPath'."
}

$config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

# Collect CSV files to process
$csvFiles = @()
if ($PSCmdlet.ParameterSetName -eq 'SingleFile') {
    if (-not (Test-Path -Path $CsvPath)) {
        throw "CSV file not found at '$CsvPath'."
    }
    $csvFiles = @(Get-Item -Path $CsvPath)
} else {
    if (-not (Test-Path -Path $QueueDirectory)) {
        $null = New-Item -Path $QueueDirectory -ItemType Directory -Force
    }
    $csvFiles = @(Get-ChildItem -Path $QueueDirectory -Filter '*.csv' -File | Sort-Object LastWriteTime)
}

if ($csvFiles.Count -eq 0) {
    Write-BuilderLog -Message "No CSV build files found to process. Exiting cleanly." -Level 'INFO' -LogFile $logFile
    exit 0
}

Initialize-PowerCLIModule
$resolvedCred = Resolve-BuilderCredential -ProvidedCredential $Credential -SecretName $SecretName -Unattended:$Unattended

$overallFailures = 0

foreach ($csvFile in $csvFiles) {
    Write-BuilderLog -Message "Processing build CSV: $($csvFile.FullName)" -Level 'INFO' -LogFile $logFile
    $rows = @(Import-Csv -Path $csvFile.FullName)
    if ($rows.Count -eq 0) {
        Write-BuilderLog -Message "CSV '$($csvFile.Name)' is empty. Skipping." -Level 'WARN' -LogFile $logFile
        continue
    }

    $results = [System.Collections.Generic.List[object]]::new()
    $rowsByVCenter = $rows | Group-Object -Property vCenter

    foreach ($vcGroup in $rowsByVCenter) {
        $vcName = $vcGroup.Name.Trim()
        if ([string]::IsNullOrWhiteSpace($vcName)) {
            foreach ($row in $vcGroup.Group) {
                $overallFailures++
                $results.Add([pscustomobject]@{
                    VMName    = $row.VMName
                    vCenter   = ''
                    Status    = 'Failed'
                    Message   = 'Missing vCenter value in CSV row.'
                    Timestamp = (Get-Date -Format 'o')
                })
            }
            continue
        }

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

    # Archive CSV and export results when running from QueueDirectory (and not -WhatIf)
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
            Write-BuilderLog -Message "Archived '$($csvFile.Name)' to '$archivedCsvPath'. Report: '$reportPath'" -Level 'INFO' -LogFile $logFile
        }
    }

    $results | Format-Table -AutoSize
}

if ($overallFailures -gt 0) {
    Write-BuilderLog -Message "Completed with $overallFailures failure(s)." -Level 'WARN' -LogFile $logFile
    exit 1
}

Write-BuilderLog -Message 'All queued VM builds completed successfully.' -Level 'SUCCESS' -LogFile $logFile
exit 0

#endregion Main Execution
