# VMware New Server Builder

A PowerCLI + Web UI automation toolkit for provisioning one or multiple VMware vSphere VMs from **VM Templates** and **OS Customization Specs**, with **vSphere Backup & Metadata Tagging**, driven by a static JSON configuration and a Scheduled Task CSV queue.

## Web Interface

### Server Specification Form
Dropdowns are dynamically populated from `config/vmware-config.json` (vCenter, Cluster, Datastore, Folder, Template, OS Customization Spec, Port Group, and required Backup/Environment/Criticality tags).

![Server Specification Form](docs/images/web-ui-form.png)

### Multi-VM Build Queue & CSV Preview
Queue one or multiple VMs (using **Clone +1** to auto-increment hostnames and IP addresses), preview the generated CSV, download it, or click **Save to Scheduled Queue** to drop it directly into `queue/` for the Scheduled Task.

![Build Queue and CSV Preview](docs/images/web-ui-queue-csv.png)

## Architecture

1. **Static Configuration (`config/vmware-config.json`)**
   Defines vCenters, Clusters, Datastores, Folders, Port Groups (with default subnet/gateway/DNS), VM Templates, OS Customization Specs, Sizing Presets, and required vSphere Tag Categories (`Backup-Policy`, `Environment`, `Criticality`).
2. **Web Interface (`web/` + `Start-ServerBuilderWeb.ps1`)**
   Reads `config/vmware-config.json` to populate cascading dropdowns, validates one or multiple VM build requests (with a **Clone +1** helper for rapid multi-VM entry), and either downloads a CSV or saves it directly into `queue/`.
3. **PowerCLI Builder (`Invoke-VmServerBuilder.ps1`)**
   Processes a single `-CsvPath` or all CSVs in `queue/`. For each VM row:
   - Validates target vCenter inventory, template, customization spec, port group, and tags.
   - Clones the OS Customization Spec into a temporary non-persistent spec when static IP settings are specified (so master specs are never mutated).
   - Deploys the VM (`New-VM`), configures vCPU/RAM/Notes (`Set-VM`), assigns the Port Group (`Set-NetworkAdapter`), adds any extra data disk (`New-HardDisk`), applies vSphere Tags (`New-TagAssignment`), and optionally powers on the VM (`Start-VM`).
   - Archives processed CSVs and per-run results reports to `processed/` or `failed/`, with logs in `logs/`.
4. **Scheduled Task (`Register-VmBuilderScheduledTask.ps1`)**
   Registers a Windows Scheduled Task that runs `Invoke-VmServerBuilder.ps1 -Unattended` on a recurring interval.

## Quick Start

### 1. Customize Static Configuration
Edit [vmware-config.json](config/vmware-config.json) to match your vCenter FQDNs, clusters, datastores, folders, port groups, templates, customization specs, and backup tag names.

### 2. Launch the Web UI
```powershell
.\Start-ServerBuilderWeb.ps1 -Port 8085 -OpenBrowser
```
Fill out the server specification, click **+ Add VM to Build Queue** for one or multiple VMs, and click **Save to Scheduled Queue** (or **Download CSV**).

### 3. Test with `-WhatIf` (Dry Run)
```powershell
.\Invoke-VmServerBuilder.ps1 -CsvPath .\samples\sample-build.csv -WhatIf
```

### 4. Configure Unattended Credentials & Scheduled Task
Store your vCenter service account credential using `Microsoft.PowerShell.SecretManagement`:
```powershell
Install-Module Microsoft.PowerShell.SecretManagement, Microsoft.PowerShell.SecretStore -Scope CurrentUser
Register-SecretVault -Name LocalStore -ModuleName Microsoft.PowerShell.SecretStore -DefaultVault
Set-Secret -Name 'vCenter-Automation' -Secret (Get-Credential)
```
Then register the Scheduled Task (run as the same account that owns the SecretStore vault):
```powershell
.\Register-VmBuilderScheduledTask.ps1 -SecretName 'vCenter-Automation' -IntervalMinutes 15
```

## Prerequisites
- PowerShell 7.x (recommended) or Windows PowerShell 5.1
- `VMware.PowerCLI` (or `VCF.PowerCLI`) 13.0+
- Optional: `Microsoft.PowerShell.SecretManagement` + `Microsoft.PowerShell.SecretStore` for unattended Scheduled Task credentials
- Optional: `Pester` v5+ for running tests (`Invoke-Pester .\tests\`)
