#Requires -Modules Pester

BeforeAll {
    $script:ProjectRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:ConfigPath = Join-Path $script:ProjectRoot 'config\vmware-config.json'
    $script:SampleCsvPath = Join-Path $script:ProjectRoot 'samples\sample-build.csv'
    $script:BuilderScriptPath = Join-Path $script:ProjectRoot 'Invoke-VmServerBuilder.ps1'
    $script:TaskScriptPath = Join-Path $script:ProjectRoot 'Register-VmBuilderScheduledTask.ps1'
    $script:WebScriptPath = Join-Path $script:ProjectRoot 'Start-ServerBuilderWeb.ps1'
}

Describe 'VMware Server Builder Configuration & Assets' {
    It 'Has a valid vmware-config.json with required sections' {
        Test-Path -Path $script:ConfigPath | Should -BeTrue
        $config = Get-Content -Path $script:ConfigPath -Raw | ConvertFrom-Json
        $config.vCenters.Count | Should -BeGreaterThan 0
        $config.templates.Count | Should -BeGreaterThan 0
        $config.customizationSpecs.Count | Should -BeGreaterThan 0
        $config.tagCategories.backup.categoryName | Should -Not -BeNullOrEmpty
        $config.tagCategories.backup.tags.Count | Should -BeGreaterThan 0
        $config.paths.queueDirectory | Should -Not -BeNullOrEmpty
        $config.notifications | Should -Not -BeNullOrEmpty
    }

    It 'Has a valid sample-build.csv with all required columns' {
        Test-Path -Path $script:SampleCsvPath | Should -BeTrue
        $rows = @(Import-Csv -Path $script:SampleCsvPath)
        $rows.Count | Should -Be 3
        $expectedCols = @(
            'VMName', 'vCenter', 'Cluster', 'Datastore', 'Folder', 'Template',
            'CustomizationSpec', 'vCPU', 'MemoryGB', 'DiskFormat', 'ExtraDiskGB',
            'PortGroup', 'IPAddress', 'SubnetMask', 'Gateway', 'DNS',
            'BackupTag', 'EnvironmentTag', 'CriticalityTag', 'PowerOn', 'Notes'
        )
        $actualCols = $rows[0].PSObject.Properties.Name
        foreach ($col in $expectedCols) {
            $actualCols | Should -Contain $col
        }
    }

    It 'Has zero PowerShell syntax errors across all scripts' {
        $scripts = @($script:BuilderScriptPath, $script:TaskScriptPath, $script:WebScriptPath)
        foreach ($path in $scripts) {
            Test-Path -Path $path | Should -BeTrue
            $tokens = $null
            $errors = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            $errors.Count | Should -Be 0 -Because "Script $path should parse cleanly without syntax errors"
        }
    }
}
