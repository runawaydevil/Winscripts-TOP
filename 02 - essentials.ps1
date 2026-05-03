<#
.SYNOPSIS
    essentials.ps1

.DESCRIPTION
    Verifica e instala uma coleção grande de aplicativos essenciais para Windows.

    Estratégia:
      1. Detecta instalação existente via:
         - Comandos no PATH
         - Registro Uninstall do Windows
         - Pacotes Appx/Microsoft Store
         - Chocolatey local
         - Scoop local
         - winget list por ID, quando aplicável
      2. Se não estiver instalado, tenta instalar por:
         - winget
         - Chocolatey
         - Scoop
      3. Se não houver pacote confiável, registra como instalação manual.

.NOTES
    Recomendado rodar depois do script "01 - First Installs.ps1",
    que deve garantir winget, choco e scoop.

    Execute como Administrador:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\essentials.ps1"

    Teste sem instalar:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\essentials.ps1" -WhatIf

    Instalar apenas alguns:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\essentials.ps1" -Only "Brave","Firefox","Git","Visual Studio Code"

    Pular alguns:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\essentials.ps1" -Skip "Driver Easy","Adobe Creative Cloud"

    Abrir páginas oficiais dos itens sem pacote:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\essentials.ps1" -OpenManualPages

    Validar IDs de pacotes sem instalar:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\essentials.ps1" -ValidateCatalogOnly

.WARNING
    Alguns instaladores proprietários podem abrir UI mesmo com --silent.
    Driver Easy, Adobe Creative Cloud, Revo Pro e NVIDIA App podem exigir login,
    licença, assinatura ou confirmação do fornecedor.
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string[]]$Only,
    [string[]]$Skip,

    [ValidateSet('winget','choco','scoop')]
    [string[]]$DefaultManagerOrder = @('winget','choco','scoop'),

    [switch]$OpenManualPages,

    [switch]$NoWingetDetection,

    [switch]$NoChocolateyDetection,

    [switch]$NoScoopDetection,

    [switch]$ValidateCatalogOnly,

    [string]$LogDirectory = "$env:ProgramData\FirstInstalls\Logs"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:Summary = New-Object System.Collections.Generic.List[object]
$script:RegistryApps = $null
$script:AppxPackages = $null
$script:Failures = 0
$script:CatalogFindings = New-Object System.Collections.Generic.List[object]

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Status {
    param(
        [ValidateSet('INFO','OK','WARN','ERROR','SKIP')]
        [string]$Level,
        [string]$Message
    )

    $color = switch ($Level) {
        'INFO'  { 'Cyan' }
        'OK'    { 'Green' }
        'WARN'  { 'Yellow' }
        'ERROR' { 'Red' }
        'SKIP'  { 'DarkGray' }
    }

    Write-Host ("[{0}] {1}" -f $Level, $Message) -ForegroundColor $color
}

function Add-Summary {
    param(
        [string]$Name,
        [string]$Status,
        [string]$Method = '',
        [string]$Message = '',
        [object]$App,
        [string]$Category = '',
        [string]$PackageTried = ''
    )

    if ($App) {
        if ([string]::IsNullOrWhiteSpace($Name)) { $Name = $App.Name }
        if ([string]::IsNullOrWhiteSpace($Category)) { $Category = $App.Category }
        if ([string]::IsNullOrWhiteSpace($PackageTried)) { $PackageTried = Get-AppPackageSummary -App $App }
    }

    $script:Summary.Add([pscustomobject]@{
        Name         = $Name
        Category     = $Category
        Status       = $Status
        Method       = $Method
        PackageTried = $PackageTried
        Message      = $Message
    }) | Out-Null
}

function Test-CommandAvailable {
    param([Parameter(Mandatory)][string]$CommandName)
    return [bool](Get-Command $CommandName -ErrorAction SilentlyContinue)
}

function Refresh-EnvironmentPath {
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')

    $parts = @()
    if ($machinePath) { $parts += ($machinePath -split ';') }
    if ($userPath) { $parts += ($userPath -split ';') }
    if ($env:Path) { $parts += ($env:Path -split ';') }

    $env:Path = ($parts | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique) -join ';'
}

function Get-AppPackageSummary {
    param([Parameter(Mandatory)]$App)

    $parts = @()
    if ($App.WingetIds -and $App.WingetIds.Count -gt 0) { $parts += "winget:$($App.WingetIds -join ',')" }
    if ($App.ChocoIds -and $App.ChocoIds.Count -gt 0) { $parts += "choco:$($App.ChocoIds -join ',')" }
    if ($App.ScoopIds -and $App.ScoopIds.Count -gt 0) { $parts += "scoop:$($App.ScoopIds -join ',')" }
    if ($App.ManualUrl) { $parts += "manual:$($App.ManualUrl)" }

    return ($parts -join '; ')
}

function ConvertTo-SafeRegex {
    param([Parameter(Mandatory)][string]$Text)
    return [Regex]::Escape($Text).Replace('\ ', '\s+')
}

function Test-AppMatchesFilter {
    param([Parameter(Mandatory)]$App)

    if ($Only -and $Only.Count -gt 0) {
        $matchOnly = $false
        foreach ($item in $Only) {
            if ($App.Name -eq $item -or $App.Name -like $item) {
                $matchOnly = $true
                break
            }
        }

        if (-not $matchOnly) {
            return $false
        }
    }

    if ($Skip -and $Skip.Count -gt 0) {
        foreach ($item in $Skip) {
            if ($App.Name -eq $item -or $App.Name -like $item) {
                return $false
            }
        }
    }

    return $true
}

function Get-FilteredApps {
    param([Parameter(Mandatory)][object[]]$Apps)
    return @($Apps | Where-Object { Test-AppMatchesFilter -App $_ })
}

function Add-CatalogFinding {
    param(
        [string]$AppName,
        [string]$Category = '',
        [string]$Manager = '',
        [string]$Package = '',
        [string]$Status,
        [string]$Message = ''
    )

    $script:CatalogFindings.Add([pscustomobject]@{
        App      = $AppName
        Category = $Category
        Manager  = $Manager
        Package  = $Package
        Status   = $Status
        Message  = $Message
    }) | Out-Null
}

function Get-InstalledRegistryApps {
    if ($null -ne $script:RegistryApps) {
        return $script:RegistryApps
    }

    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )

    $apps = foreach ($path in $paths) {
        Get-ItemProperty -Path $path -ErrorAction SilentlyContinue |
            Where-Object {
                ($_.PSObject.Properties.Name -contains 'DisplayName') -and
                -not [string]::IsNullOrWhiteSpace($_.DisplayName)
            } |
            Select-Object DisplayName, DisplayVersion, Publisher, InstallLocation, UninstallString
    }

    $script:RegistryApps = @($apps)
    return $script:RegistryApps
}

function Get-InstalledAppxPackagesSafe {
    if ($null -ne $script:AppxPackages) {
        return $script:AppxPackages
    }

    try {
        $script:AppxPackages = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue)
    }
    catch {
        $script:AppxPackages = @(Get-AppxPackage -ErrorAction SilentlyContinue)
    }

    return $script:AppxPackages
}

function Test-RegistryInstalled {
    param([string[]]$Patterns)

    if (-not $Patterns -or $Patterns.Count -eq 0) {
        return $false
    }

    $apps = Get-InstalledRegistryApps

    foreach ($pattern in $Patterns) {
        if ([string]::IsNullOrWhiteSpace($pattern)) { continue }

        $escaped = ConvertTo-SafeRegex -Text $pattern
        if ($apps | Where-Object {
            ($_.PSObject.Properties.Name -contains 'DisplayName') -and
            $_.DisplayName -match $escaped
        }) {
            return $true
        }
    }

    return $false
}

function Test-AppxInstalled {
    param([string[]]$Patterns)

    if (-not $Patterns -or $Patterns.Count -eq 0) {
        return $false
    }

    $packages = Get-InstalledAppxPackagesSafe

    foreach ($pattern in $Patterns) {
        if ([string]::IsNullOrWhiteSpace($pattern)) { continue }

        $escaped = ConvertTo-SafeRegex -Text $pattern
        if ($packages | Where-Object {
            (($_.PSObject.Properties.Name -contains 'Name') -and $_.Name -match $escaped) -or
            (($_.PSObject.Properties.Name -contains 'PackageFullName') -and $_.PackageFullName -match $escaped) -or
            (($_.PSObject.Properties.Name -contains 'PackageFamilyName') -and $_.PackageFamilyName -match $escaped)
        }) {
            return $true
        }
    }

    return $false
}

function Invoke-NativeCommand {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$Arguments,
        [int[]]$SuccessExitCodes = @(0)
    )

    $display = "$FilePath $($Arguments -join ' ')"
    Write-Status INFO $display

    $output = & $FilePath @Arguments 2>&1
    $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }

    if ($output) {
        $output | ForEach-Object { Write-Verbose $_ }
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = ($output -join [Environment]::NewLine)
        Success  = ($SuccessExitCodes -contains $exitCode)
    }
}

function Test-WingetInstalled {
    param([string[]]$Ids)

    if ($NoWingetDetection -or -not (Test-CommandAvailable 'winget')) {
        return $false
    }

    foreach ($id in @($Ids)) {
        if ([string]::IsNullOrWhiteSpace($id)) { continue }

        try {
            $result = Invoke-NativeCommand -FilePath 'winget' -Arguments @(
                'list',
                '--id', $id,
                '--exact',
                '--disable-interactivity',
                '--accept-source-agreements'
            ) -SuccessExitCodes @(0,1)

            if ($result.Output -match [Regex]::Escape($id)) {
                return $true
            }
        }
        catch {
            Write-Verbose "winget list falhou para ${id}: $($_.Exception.Message)"
        }
    }

    return $false
}

function Test-ChocoInstalled {
    param([string[]]$Ids)

    if ($NoChocolateyDetection -or -not (Test-CommandAvailable 'choco')) {
        return $false
    }

    foreach ($id in @($Ids)) {
        if ([string]::IsNullOrWhiteSpace($id)) { continue }

        try {
            $result = Invoke-NativeCommand -FilePath 'choco' -Arguments @(
                'list',
                '--local-only',
                '--exact',
                $id,
                '--limit-output'
            ) -SuccessExitCodes @(0,1)

            if ($result.Output -match ('^{0}\|' -f [Regex]::Escape($id))) {
                return $true
            }
        }
        catch {
            Write-Verbose "choco list falhou para ${id}: $($_.Exception.Message)"
        }
    }

    return $false
}

function Test-ScoopInstalled {
    param([string[]]$Ids)

    if ($NoScoopDetection -or -not (Test-CommandAvailable 'scoop')) {
        return $false
    }

    foreach ($id in @($Ids)) {
        if ([string]::IsNullOrWhiteSpace($id)) { continue }

        try {
            $plainName = ($id -split '/')[-1]
            $result = Invoke-NativeCommand -FilePath 'scoop' -Arguments @('list', $plainName) -SuccessExitCodes @(0,1)

            if ($result.Output -match [Regex]::Escape($plainName)) {
                return $true
            }
        }
        catch {
            Write-Verbose "scoop list falhou para ${id}: $($_.Exception.Message)"
        }
    }

    return $false
}

function Test-AppInstalled {
    param([Parameter(Mandatory)]$App)

    Refresh-EnvironmentPath

    foreach ($cmd in @($App.Commands)) {
        if (-not [string]::IsNullOrWhiteSpace($cmd) -and (Test-CommandAvailable $cmd)) {
            return [pscustomobject]@{ Installed = $true; Method = "command:$cmd" }
        }
    }

    $displayPatterns = @()
    if ($App.DisplayNames) { $displayPatterns += @($App.DisplayNames) }
    $displayPatterns += $App.Name

    if (Test-RegistryInstalled -Patterns $displayPatterns) {
        return [pscustomobject]@{ Installed = $true; Method = 'registry' }
    }

    if (Test-AppxInstalled -Patterns $displayPatterns) {
        return [pscustomobject]@{ Installed = $true; Method = 'appx/store' }
    }

    if (Test-WingetInstalled -Ids $App.WingetIds) {
        return [pscustomobject]@{ Installed = $true; Method = 'winget-list' }
    }

    if (Test-ChocoInstalled -Ids $App.ChocoIds) {
        return [pscustomobject]@{ Installed = $true; Method = 'choco-list' }
    }

    if (Test-ScoopInstalled -Ids $App.ScoopIds) {
        return [pscustomobject]@{ Installed = $true; Method = 'scoop-list' }
    }

    return [pscustomobject]@{ Installed = $false; Method = '' }
}

function Ensure-ScoopBuckets {
    param([string[]]$Buckets)

    if (-not $Buckets -or $Buckets.Count -eq 0 -or -not (Test-CommandAvailable 'scoop')) {
        return
    }

    foreach ($bucket in @($Buckets | Select-Object -Unique)) {
        if ([string]::IsNullOrWhiteSpace($bucket)) { continue }

        try {
            $existing = Invoke-NativeCommand -FilePath 'scoop' -Arguments @('bucket', 'list') -SuccessExitCodes @(0,1)
            if ($existing.Output -match ('(^|\s){0}($|\s)' -f [Regex]::Escape($bucket))) {
                continue
            }

            $addResult = Invoke-NativeCommand -FilePath 'scoop' -Arguments @('bucket', 'add', $bucket) -SuccessExitCodes @(0,1)
            if (-not $addResult.Success) {
                Write-Status WARN "Não consegui adicionar bucket Scoop '$bucket'. Saída: $($addResult.Output)"
            }
        }
        catch {
            Write-Status WARN "Falha ao preparar bucket Scoop '$bucket': $($_.Exception.Message)"
        }
    }
}

function Install-WithWinget {
    param([Parameter(Mandatory)]$App)

    if (-not (Test-CommandAvailable 'winget') -or -not $App.WingetIds -or $App.WingetIds.Count -eq 0) {
        return $false
    }

    foreach ($id in @($App.WingetIds)) {
        if ([string]::IsNullOrWhiteSpace($id)) { continue }

        $args = @(
            'install',
            '--id', $id,
            '--exact',
            '--silent',
            '--accept-package-agreements',
            '--accept-source-agreements',
            '--disable-interactivity'
        )

        if ($App.WingetSource) {
            $args += @('--source', [string]$App.WingetSource)
        }

        if ($PSCmdlet.ShouldProcess($App.Name, "Instalar via winget: $id")) {
            $result = Invoke-NativeCommand -FilePath 'winget' -Arguments $args -SuccessExitCodes @(0)

            if ($result.Success) {
                Refresh-EnvironmentPath
                return $true
            }

            Write-Status WARN "winget falhou para '$($App.Name)' com ID '$id'. Código: $($result.ExitCode)"
        }
        else {
            return $true
        }
    }

    return $false
}

function Install-WithChocolatey {
    param([Parameter(Mandatory)]$App)

    if (-not (Test-CommandAvailable 'choco') -or -not $App.ChocoIds -or $App.ChocoIds.Count -eq 0) {
        return $false
    }

    foreach ($id in @($App.ChocoIds)) {
        if ([string]::IsNullOrWhiteSpace($id)) { continue }

        $args = @('install', $id, '-y', '--no-progress')

        if ($PSCmdlet.ShouldProcess($App.Name, "Instalar via Chocolatey: $id")) {
            $result = Invoke-NativeCommand -FilePath 'choco' -Arguments $args -SuccessExitCodes @(0)

            if ($result.Success) {
                Refresh-EnvironmentPath
                return $true
            }

            Write-Status WARN "Chocolatey falhou para '$($App.Name)' com pacote '$id'. Código: $($result.ExitCode)"
        }
        else {
            return $true
        }
    }

    return $false
}

function Install-WithScoop {
    param([Parameter(Mandatory)]$App)

    if (-not (Test-CommandAvailable 'scoop') -or -not $App.ScoopIds -or $App.ScoopIds.Count -eq 0) {
        return $false
    }

    Ensure-ScoopBuckets -Buckets $App.ScoopBuckets

    foreach ($id in @($App.ScoopIds)) {
        if ([string]::IsNullOrWhiteSpace($id)) { continue }

        if ($PSCmdlet.ShouldProcess($App.Name, "Instalar via Scoop: $id")) {
            $result = Invoke-NativeCommand -FilePath 'scoop' -Arguments @('install', $id) -SuccessExitCodes @(0)

            if ($result.Success) {
                Refresh-EnvironmentPath
                return $true
            }

            Write-Status WARN "Scoop falhou para '$($App.Name)' com pacote '$id'. Código: $($result.ExitCode)"
        }
        else {
            return $true
        }
    }

    return $false
}

function Get-InstallOrderForApp {
    param([Parameter(Mandatory)]$App)

    if ($App.ManagerOrder -and $App.ManagerOrder.Count -gt 0) {
        return @($App.ManagerOrder)
    }

    return @($DefaultManagerOrder)
}

function Install-App {
    param([Parameter(Mandatory)]$App)

    if (-not (Test-AppMatchesFilter -App $App)) {
        Write-Status SKIP "$($App.Name): fora dos filtros -Only/-Skip."
        Add-Summary -Name $App.Name -Status 'SKIPPED' -Message 'Fora dos filtros -Only/-Skip.' -App $App
        return
    }

    Write-Status INFO "Verificando: $($App.Name)"
    $installed = Test-AppInstalled -App $App

    if ($installed.Installed) {
        Write-Status OK "$($App.Name) já instalado [$($installed.Method)]."
        Add-Summary -Name $App.Name -Status 'INSTALLED' -Method $installed.Method -Message 'Já estava instalado.' -App $App
        return
    }

    $order = Get-InstallOrderForApp -App $App

    foreach ($manager in $order) {
        $success = $false

        switch ($manager) {
            'winget' { $success = Install-WithWinget -App $App }
            'choco'  { $success = Install-WithChocolatey -App $App }
            'scoop'  { $success = Install-WithScoop -App $App }
        }

        if ($success) {
            $check = Test-AppInstalled -App $App
            if ($check.Installed -or $WhatIfPreference) {
                Write-Status OK "$($App.Name) instalado via $manager."
                Add-Summary -Name $App.Name -Status 'INSTALLED' -Method $manager -Message 'Instalação concluída.' -App $App
                return
            }

            Write-Status WARN "$($App.Name): o instalador terminou, mas a detecção ainda não confirmou. Marcando como instalado provável."
            Add-Summary -Name $App.Name -Status 'PROBABLY_INSTALLED' -Method $manager -Message 'Instalador concluiu, detecção não confirmou.' -App $App
            return
        }
    }

    if ($App.ManualUrl) {
        $message = "Sem pacote confiável ou instalação automática falhou. Instale manualmente: $($App.ManualUrl)"
        Write-Status WARN "$($App.Name): $message"

        if ($OpenManualPages) {
            try { Start-Process $App.ManualUrl } catch {}
        }

        Add-Summary -Name $App.Name -Status 'MANUAL' -Method 'manual' -Message $message -App $App
        return
    }

    $script:Failures++
    Write-Status ERROR "$($App.Name): não foi possível instalar por winget/choco/scoop."
    Add-Summary -Name $App.Name -Status 'FAILED' -Message 'Não foi possível instalar por nenhum gerenciador configurado.' -App $App
}

function New-App {
    param(
        [Parameter(Mandatory)][string]$Name,
        [string]$Category = 'General',
        [string[]]$WingetIds = @(),
        [string[]]$ChocoIds = @(),
        [string[]]$ScoopIds = @(),
        [string[]]$ScoopBuckets = @(),
        [string[]]$Commands = @(),
        [string[]]$DisplayNames = @(),
        [string[]]$ManagerOrder = @(),
        [string[]]$WingetSource = @(),
        [string[]]$ManualUrl = @(),
        [string[]]$Notes = @()
    )

    return [pscustomobject]@{
        Name         = $Name
        Category     = $Category
        WingetIds    = @($WingetIds)
        ChocoIds     = @($ChocoIds)
        ScoopIds     = @($ScoopIds)
        ScoopBuckets = @($ScoopBuckets)
        Commands     = @($Commands)
        DisplayNames = @($DisplayNames)
        ManagerOrder = @($ManagerOrder)
        WingetSource = (@($WingetSource) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1)
        ManualUrl    = (@($ManualUrl) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1)
        Notes        = ((@($Notes) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' ')
    }
}

function Test-CatalogHealth {
    param([Parameter(Mandatory)][object[]]$Apps)

    $duplicateNames = @($Apps | Group-Object Name | Where-Object { $_.Count -gt 1 })
    foreach ($group in $duplicateNames) {
        Add-CatalogFinding -AppName $group.Name -Status 'WARN' -Message "Nome duplicado no catálogo: $($group.Count) entradas. A primeira será usada."
    }

    foreach ($app in $Apps) {
        foreach ($manager in @('winget','choco','scoop')) {
            $prop = switch ($manager) {
                'winget' { 'WingetIds' }
                'choco'  { 'ChocoIds' }
                'scoop'  { 'ScoopIds' }
            }

            foreach ($id in @($app.$prop)) {
                if ([string]::IsNullOrWhiteSpace($id)) {
                    Add-CatalogFinding -AppName $app.Name -Category $app.Category -Manager $manager -Status 'ERROR' -Message "ID vazio em $prop."
                }
            }
        }

        foreach ($manager in @($app.ManagerOrder)) {
            if ($manager -notin @('winget','choco','scoop')) {
                Add-CatalogFinding -AppName $app.Name -Category $app.Category -Manager $manager -Status 'ERROR' -Message 'ManagerOrder contém gerenciador inválido.'
            }
        }

        $hasAutomaticMethod =
            ($app.WingetIds -and $app.WingetIds.Count -gt 0) -or
            ($app.ChocoIds -and $app.ChocoIds.Count -gt 0) -or
            ($app.ScoopIds -and $app.ScoopIds.Count -gt 0)

        if (-not $hasAutomaticMethod -and [string]::IsNullOrWhiteSpace($app.ManualUrl)) {
            Add-CatalogFinding -AppName $app.Name -Category $app.Category -Status 'ERROR' -Message 'App sem gerenciador automático e sem ManualUrl.'
        }
    }

    $commandEntries = foreach ($app in $Apps) {
        foreach ($cmd in @($app.Commands)) {
            if (-not [string]::IsNullOrWhiteSpace($cmd)) {
                [pscustomobject]@{ Command = $cmd; AppName = $app.Name; Category = $app.Category }
            }
        }
    }

    foreach ($group in @($commandEntries | Group-Object Command | Where-Object { $_.Count -gt 1 })) {
        $names = ($group.Group.AppName | Sort-Object -Unique) -join ', '
        Add-CatalogFinding -AppName $names -Manager 'command' -Package $group.Name -Status 'WARN' -Message 'Comando repetido em mais de um app.'
    }
}

function Test-WingetCatalogId {
    param(
        [Parameter(Mandatory)]$App,
        [Parameter(Mandatory)][string]$Id
    )

    if (-not (Test-CommandAvailable 'winget')) {
        Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'winget' -Package $Id -Status 'TOOL_MISSING' -Message 'winget não encontrado.'
        return
    }

    try {
        $args = @('search', '--id', $Id, '--exact', '--disable-interactivity', '--accept-source-agreements')
        if ($App.WingetSource) { $args += @('--source', [string]$App.WingetSource) }

        $result = Invoke-NativeCommand -FilePath 'winget' -Arguments $args -SuccessExitCodes @(0,1)
        if ($result.Output -match [Regex]::Escape($Id)) {
            Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'winget' -Package $Id -Status 'FOUND' -Message 'ID encontrado.'
        }
        else {
            Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'winget' -Package $Id -Status 'MISSING' -Message 'ID não encontrado por winget search.'
        }
    }
    catch {
        Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'winget' -Package $Id -Status 'ERROR' -Message $_.Exception.Message
    }
}

function Test-ChocoCatalogId {
    param(
        [Parameter(Mandatory)]$App,
        [Parameter(Mandatory)][string]$Id
    )

    if (-not (Test-CommandAvailable 'choco')) {
        Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'choco' -Package $Id -Status 'TOOL_MISSING' -Message 'Chocolatey não encontrado.'
        return
    }

    try {
        $result = Invoke-NativeCommand -FilePath 'choco' -Arguments @('search', $Id, '--exact', '--limit-output') -SuccessExitCodes @(0,1)
        if ($result.Output -match ('^{0}\|' -f [Regex]::Escape($Id))) {
            Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'choco' -Package $Id -Status 'FOUND' -Message 'Pacote encontrado.'
        }
        else {
            Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'choco' -Package $Id -Status 'MISSING' -Message 'Pacote não encontrado por choco search.'
        }
    }
    catch {
        Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'choco' -Package $Id -Status 'ERROR' -Message $_.Exception.Message
    }
}

function Test-ScoopCatalogId {
    param(
        [Parameter(Mandatory)]$App,
        [Parameter(Mandatory)][string]$Id
    )

    if (-not (Test-CommandAvailable 'scoop')) {
        Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'scoop' -Package $Id -Status 'TOOL_MISSING' -Message 'Scoop não encontrado.'
        return
    }

    $parts = $Id -split '/', 2
    $bucket = if ($parts.Count -eq 2) { $parts[0] } else { '' }
    $plainName = if ($parts.Count -eq 2) { $parts[1] } else { $Id }

    try {
        if ($bucket) {
            $bucketList = Invoke-NativeCommand -FilePath 'scoop' -Arguments @('bucket', 'list') -SuccessExitCodes @(0,1)
            if ($bucketList.Output -notmatch ('(^|\s){0}($|\s)' -f [Regex]::Escape($bucket))) {
                Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'scoop' -Package $Id -Status 'BUCKET_MISSING' -Message "Bucket '$bucket' não está adicionado localmente."
            }
        }

        $result = Invoke-NativeCommand -FilePath 'scoop' -Arguments @('search', $plainName) -SuccessExitCodes @(0,1)
        if ($result.Output -match [Regex]::Escape($plainName)) {
            Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'scoop' -Package $Id -Status 'FOUND' -Message 'Pacote encontrado.'
        }
        else {
            Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'scoop' -Package $Id -Status 'MISSING' -Message 'Pacote não encontrado por scoop search.'
        }
    }
    catch {
        Add-CatalogFinding -AppName $App.Name -Category $App.Category -Manager 'scoop' -Package $Id -Status 'ERROR' -Message $_.Exception.Message
    }
}

function Invoke-CatalogValidation {
    param([Parameter(Mandatory)][object[]]$Apps)

    $selectedApps = @(Get-FilteredApps -Apps $Apps)
    Write-Status INFO "Validando catálogo online: $($selectedApps.Count) app(s)."

    foreach ($app in $selectedApps) {
        foreach ($id in @($app.WingetIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
            Test-WingetCatalogId -App $app -Id $id
        }

        foreach ($id in @($app.ChocoIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
            Test-ChocoCatalogId -App $app -Id $id
        }

        foreach ($id in @($app.ScoopIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
            Test-ScoopCatalogId -App $app -Id $id
        }

        if (
            (-not $app.WingetIds -or $app.WingetIds.Count -eq 0) -and
            (-not $app.ChocoIds -or $app.ChocoIds.Count -eq 0) -and
            (-not $app.ScoopIds -or $app.ScoopIds.Count -eq 0) -and
            $app.ManualUrl
        ) {
            Add-CatalogFinding -AppName $app.Name -Category $app.Category -Manager 'manual' -Package $app.ManualUrl -Status 'MANUAL' -Message 'Sem pacote automático configurado.'
        }
    }
}

# ---------------------------------------------------------------------
# Catálogo de apps
# ---------------------------------------------------------------------

$RawApps = @(
    # Drivers / GPU
    New-App -Name 'NVIDIA App' -Category 'Drivers' -ChocoIds 'nvidia-app' -ManagerOrder @('choco') -DisplayNames @('NVIDIA app','NVIDIA App') -ManualUrl 'https://www.nvidia.com/software/nvidia-app/' -Notes 'Preferido via Chocolatey; winget teve indisponibilidade/hardware validation em histórico público.'
    New-App -Name 'Driver Easy' -Category 'Drivers' -WingetIds 'Easeware.DriverEasy' -ChocoIds 'drivereasyfree' -DisplayNames @('Driver Easy','DriverEasy')

    # Browsers
    New-App -Name 'Brave' -Category 'Browsers' -WingetIds 'Brave.Brave' -ChocoIds 'brave' -Commands 'brave' -DisplayNames @('Brave Browser','Brave')
    New-App -Name 'Tor Browser' -Category 'Browsers' -WingetIds 'TorProject.TorBrowser' -ChocoIds 'tor-browser' -DisplayNames @('Tor Browser')
    New-App -Name 'Opera' -Category 'Browsers' -WingetIds 'Opera.Opera' -ChocoIds 'opera' -DisplayNames @('Opera Stable','Opera Browser','Opera')
    New-App -Name 'Firefox' -Category 'Browsers' -WingetIds 'Mozilla.Firefox' -ChocoIds 'firefox' -Commands 'firefox' -DisplayNames @('Mozilla Firefox','Firefox')
    New-App -Name 'IceCat' -Category 'Browsers' -WingetIds 'Icecat.Icecat' -DisplayNames @('IceCat','GNU IceCat')
    New-App -Name 'SlimBrowser' -Category 'Browsers' -DisplayNames @('SlimBrowser') -ManualUrl 'https://www.slimbrowser.net/en/dlpage.php' -Notes 'Não encontrei pacote confiável em winget/choco/scoop; Slimjet é outro produto.'
    New-App -Name 'Zen Browser' -Category 'Browsers' -WingetIds 'Zen-Team.Zen-Browser' -DisplayNames @('Zen Browser','Zen')

    # Comunicação
    New-App -Name 'Signal' -Category 'Communication' -WingetIds 'OpenWhisperSystems.Signal' -ChocoIds 'signal' -DisplayNames @('Signal')
    New-App -Name 'HexChat' -Category 'Communication' -WingetIds 'HexChat.HexChat' -ChocoIds 'hexchat' -DisplayNames @('HexChat')
    New-App -Name 'Quassel Client' -Category 'Communication' -WingetIds 'Quassel.QuasselIRC' -ChocoIds 'quassel' -ScoopIds 'extras/quassel' -ScoopBuckets 'extras' -DisplayNames @('Quassel IRC','Quassel Client','Quassel')
    New-App -Name 'Telegram' -Category 'Communication' -WingetIds 'Telegram.TelegramDesktop' -ChocoIds 'telegram' -DisplayNames @('Telegram Desktop','Telegram')
    New-App -Name 'Discord' -Category 'Communication' -WingetIds 'Discord.Discord' -ChocoIds 'discord' -DisplayNames @('Discord')
    New-App -Name 'Thunderbird' -Category 'Communication' -WingetIds 'Mozilla.Thunderbird' -ChocoIds 'thunderbird' -Commands 'thunderbird' -DisplayNames @('Mozilla Thunderbird','Thunderbird')

    # Mídia
    New-App -Name 'VLC' -Category 'Media' -WingetIds 'VideoLAN.VLC' -ChocoIds 'vlc' -Commands 'vlc' -DisplayNames @('VLC media player','VLC')
    New-App -Name 'PotPlayer' -Category 'Media' -WingetIds 'Daum.PotPlayer' -ChocoIds 'potplayer' -DisplayNames @('PotPlayer')
    New-App -Name 'foobar2000' -Category 'Media' -WingetIds 'PeterPawlowski.foobar2000' -ChocoIds 'foobar2000' -DisplayNames @('foobar2000')
    New-App -Name 'Spotify' -Category 'Media' -WingetIds 'Spotify.Spotify' -ChocoIds 'spotify' -DisplayNames @('Spotify')
    New-App -Name 'HandBrake' -Category 'Media' -WingetIds 'HandBrake.HandBrake' -ChocoIds 'handbrake' -DisplayNames @('HandBrake')
    New-App -Name 'K-Lite Codec Pack Full' -Category 'Media' -WingetIds 'CodecGuide.K-LiteCodecPack.Full' -ChocoIds 'k-litecodecpackfull' -ManagerOrder @('winget','choco') -DisplayNames @('K-Lite Codec Pack Full','K-Lite Codec Pack')
    New-App -Name 'FFmpeg Full' -Category 'Media' -WingetIds @('Gyan.FFmpeg','BtbN.FFmpeg.GPL') -ChocoIds 'ffmpeg-full' -ScoopIds 'main/ffmpeg' -ScoopBuckets 'main' -Commands 'ffmpeg' -ManagerOrder @('choco','winget','scoop') -DisplayNames @('FFmpeg')
    New-App -Name 'OBS Studio' -Category 'Media' -WingetIds 'OBSProject.OBSStudio' -ChocoIds 'obs-studio' -DisplayNames @('OBS Studio')
    New-App -Name 'yt-dlp' -Category 'Media' -WingetIds 'yt-dlp.yt-dlp' -ChocoIds 'yt-dlp' -ScoopIds 'main/yt-dlp' -ScoopBuckets 'main' -Commands 'yt-dlp'
    New-App -Name 'Stremio' -Category 'Media' -WingetIds 'Stremio.Stremio' -ChocoIds 'stremio' -DisplayNames @('Stremio')
    New-App -Name 'FxSound' -Category 'Media' -WingetIds 'FxSound.FxSound' -ChocoIds 'fxsound' -DisplayNames @('FxSound')
    New-App -Name 'Jellyfin Client' -Category 'Media' -WingetIds 'Jellyfin.JellyfinMediaPlayer' -DisplayNames @('Jellyfin Media Player','Jellyfin Desktop','Jellyfin Client')

    # Criatividade
    New-App -Name 'Krita' -Category 'Creative' -WingetIds 'KDE.Krita' -ChocoIds 'krita' -DisplayNames @('Krita')
    New-App -Name 'GIMP' -Category 'Creative' -WingetIds 'GIMP.GIMP' -ChocoIds 'gimp' -DisplayNames @('GIMP')
    New-App -Name 'Adobe Creative Cloud' -Category 'Creative' -WingetIds 'Adobe.CreativeCloud' -DisplayNames @('Adobe Creative Cloud','Creative Cloud') -Notes 'Pode exigir login Adobe e instalação interativa de componentes.'

    # Arquivos / cloud / produtividade
    New-App -Name 'qBittorrent' -Category 'Files' -WingetIds 'qBittorrent.qBittorrent' -ChocoIds 'qbittorrent' -DisplayNames @('qBittorrent')
    New-App -Name 'Everything' -Category 'Files' -WingetIds 'voidtools.Everything' -ChocoIds 'everything' -Commands 'everything' -DisplayNames @('Everything')
    New-App -Name 'Google Drive' -Category 'Cloud' -WingetIds 'Google.GoogleDrive' -ChocoIds 'googledrive' -DisplayNames @('Google Drive')
    New-App -Name 'MEGA NZ' -Category 'Cloud' -WingetIds 'Mega.MEGASync' -ChocoIds 'megasync' -DisplayNames @('MEGAsync','MEGA')
    New-App -Name 'Proton Mail' -Category 'Cloud' -WingetIds 'Proton.ProtonMail' -DisplayNames @('Proton Mail','Proton Mail Bridge') -ManualUrl 'https://proton.me/mail/download'
    New-App -Name 'Proton VPN' -Category 'Cloud' -WingetIds 'Proton.ProtonVPN' -ChocoIds 'protonvpn' -DisplayNames @('Proton VPN')
    New-App -Name 'Proton Drive' -Category 'Cloud' -WingetIds 'Proton.ProtonDrive' -DisplayNames @('Proton Drive') -ManualUrl 'https://proton.me/drive/download'
    New-App -Name 'Xournal++' -Category 'Productivity' -WingetIds 'Xournal++.Xournal++' -ChocoIds 'xournalplusplus' -ScoopIds 'extras/xournalpp' -ScoopBuckets 'extras' -DisplayNames @('Xournal++','XournalPP')
    New-App -Name 'Calibre' -Category 'Productivity' -WingetIds 'calibre.calibre' -ChocoIds 'calibre' -Commands 'calibre' -DisplayNames @('calibre','Calibre')
    New-App -Name 'Zotero' -Category 'Productivity' -WingetIds 'DigitalScholar.Zotero' -ChocoIds 'zotero' -DisplayNames @('Zotero')
    New-App -Name 'Joplin' -Category 'Productivity' -WingetIds 'Joplin.Joplin' -ChocoIds 'joplin' -DisplayNames @('Joplin')
    New-App -Name 'DISMTools' -Category 'Admin' -WingetIds 'CodingWondersSoftware.DISMTools.Stable' -DisplayNames @('DISMTools')
    New-App -Name 'Windows Terminal' -Category 'Terminal' -WingetIds 'Microsoft.WindowsTerminal' -ChocoIds 'microsoft-windows-terminal' -Commands 'wt' -DisplayNames @('Windows Terminal','Microsoft.WindowsTerminal')
    New-App -Name 'Sysinternals Process Monitor' -Category 'Admin' -WingetIds 'Microsoft.Sysinternals.ProcessMonitor' -ChocoIds 'procmon' -ScoopIds 'sysinternals/procmon' -ScoopBuckets 'sysinternals' -Commands 'procmon' -DisplayNames @('Process Monitor','Procmon')
    New-App -Name 'Tailscale' -Category 'Network' -WingetIds 'Tailscale.Tailscale' -ChocoIds 'tailscale' -Commands 'tailscale' -DisplayNames @('Tailscale')
    New-App -Name 'Granola' -Category 'Productivity' -DisplayNames @('Granola') -ManualUrl 'https://www.granola.ai/download' -Notes 'App oficial existe para Windows, mas não encontrei ID confiável de winget/choco/scoop.'
    New-App -Name 'Resilio Sync' -Category 'Files' -WingetIds 'Resilio.Sync' -ChocoIds 'resiliosync' -DisplayNames @('Resilio Sync')
    New-App -Name 'Notepad++' -Category 'Editor' -WingetIds 'Notepad++.Notepad++' -ChocoIds 'notepadplusplus' -Commands 'notepad++' -DisplayNames @('Notepad++')

    # Dev / linguagens / IDEs
    New-App -Name 'Go' -Category 'Dev' -WingetIds 'GoLang.Go' -ChocoIds 'golang' -ScoopIds 'main/go' -ScoopBuckets 'main' -Commands 'go' -DisplayNames @('Go Programming Language','Go')
    New-App -Name 'uv' -Category 'Dev' -WingetIds 'astral-sh.uv' -ChocoIds 'uv' -ScoopIds 'main/uv' -ScoopBuckets 'main' -Commands 'uv'
    New-App -Name 'Java JDK' -Category 'Dev' -WingetIds @('EclipseAdoptium.Temurin.21.JDK','Microsoft.OpenJDK.21') -ChocoIds @('temurin21','microsoft-openjdk21') -Commands @('java','javac') -DisplayNames @('Eclipse Temurin JDK','Microsoft Build of OpenJDK','OpenJDK')
    New-App -Name 'Insomnia' -Category 'Dev' -WingetIds 'Insomnia.Insomnia' -ChocoIds 'insomnia-rest-api-client' -DisplayNames @('Insomnia')
    New-App -Name 'Postman' -Category 'Dev' -WingetIds 'Postman.Postman' -ChocoIds 'postman' -DisplayNames @('Postman')
    New-App -Name 'Lua' -Category 'Dev' -WingetIds 'DEVCOM.Lua' -ChocoIds 'lua' -ScoopIds 'main/lua' -ScoopBuckets 'main' -Commands 'lua' -DisplayNames @('Lua')
    New-App -Name 'ImHex' -Category 'Dev' -WingetIds 'WerWolv.ImHex' -ChocoIds 'imhex' -DisplayNames @('ImHex')
    New-App -Name 'Rust' -Category 'Dev' -WingetIds 'Rustlang.Rustup' -ChocoIds 'rustup.install' -ScoopIds 'main/rustup' -ScoopBuckets 'main' -Commands @('rustc','cargo','rustup') -DisplayNames @('Rustup','Rust')
    New-App -Name 'Python Latest' -Category 'Dev' -WingetIds 'Python.Python.3.14' -ChocoIds 'python' -ScoopIds 'main/python' -ScoopBuckets 'main' -Commands @('python','py') -DisplayNames @('Python 3.14','Python')
    New-App -Name 'Node.js Latest' -Category 'Dev' -WingetIds 'OpenJS.NodeJS' -ChocoIds 'nodejs' -ScoopIds 'main/nodejs' -ScoopBuckets 'main' -Commands @('node','npm') -DisplayNames @('Node.js')
    New-App -Name 'Git' -Category 'Dev' -WingetIds 'Git.Git' -ChocoIds 'git' -ScoopIds 'main/git' -ScoopBuckets 'main' -Commands 'git' -DisplayNames @('Git')
    New-App -Name 'GitHub Desktop' -Category 'Dev' -WingetIds 'GitHub.GitHubDesktop' -ChocoIds 'github-desktop' -DisplayNames @('GitHub Desktop')
    New-App -Name 'GitHub CLI' -Category 'Dev' -WingetIds 'GitHub.cli' -ChocoIds 'gh' -ScoopIds 'main/gh' -ScoopBuckets 'main' -Commands 'gh' -DisplayNames @('GitHub CLI')
    New-App -Name 'Cursor' -Category 'Dev' -WingetIds 'Anysphere.Cursor' -ChocoIds 'cursoride' -Commands 'cursor' -DisplayNames @('Cursor')
    New-App -Name 'Visual Studio Code' -Category 'Dev' -WingetIds 'Microsoft.VisualStudioCode' -ChocoIds 'vscode' -ScoopIds 'extras/vscode' -ScoopBuckets 'extras' -Commands 'code' -DisplayNames @('Microsoft Visual Studio Code','Visual Studio Code')

    # Remoto / gravação / compactação
    New-App -Name 'AnyDesk' -Category 'Remote' -WingetIds 'AnyDeskSoftwareGmbH.AnyDesk' -ChocoIds 'anydesk' -DisplayNames @('AnyDesk')
    New-App -Name 'ImgBurn' -Category 'Utilities' -WingetIds 'LIGHTNINGUK.ImgBurn' -ChocoIds 'imgburn' -DisplayNames @('ImgBurn')
    New-App -Name 'TeraCopy' -Category 'Utilities' -WingetIds 'CodeSector.TeraCopy' -ChocoIds 'teracopy' -DisplayNames @('TeraCopy')
    New-App -Name 'Revo Uninstaller Pro' -Category 'Utilities' -WingetIds 'RevoUninstaller.RevoUninstallerPro' -DisplayNames @('Revo Uninstaller Pro') -Notes 'Instala o produto Pro oficial; licença/ativação não é automatizada.'
    New-App -Name 'WinRAR' -Category 'Archive' -WingetIds 'RARLab.WinRAR' -ChocoIds 'winrar' -DisplayNames @('WinRAR')
    New-App -Name '7-Zip' -Category 'Archive' -WingetIds '7zip.7zip' -ChocoIds '7zip' -ScoopIds 'main/7zip' -ScoopBuckets 'main' -Commands '7z' -DisplayNames @('7-Zip')
    New-App -Name 'PeaZip' -Category 'Archive' -WingetIds 'Giorgiotani.Peazip' -ChocoIds 'peazip' -DisplayNames @('PeaZip')

    # Knowledge / notes
    New-App -Name 'Notion' -Category 'Notes' -WingetIds 'Notion.Notion' -ChocoIds 'notion' -DisplayNames @('Notion')
    New-App -Name 'Obsidian' -Category 'Notes' -WingetIds 'Obsidian.Obsidian' -ChocoIds 'obsidian' -DisplayNames @('Obsidian')

    # Rede / sysadmin
    New-App -Name 'Advanced IP Scanner' -Category 'Network' -WingetIds 'Famatech.AdvancedIPScanner' -ChocoIds 'advanced-ip-scanner' -DisplayNames @('Advanced IP Scanner')
    New-App -Name 'Angry IP Scanner' -Category 'Network' -WingetIds 'Angryziber.AngryIPScanner' -ChocoIds 'angryip' -DisplayNames @('Angry IP Scanner')
    New-App -Name 'PuTTY' -Category 'Network' -WingetIds 'PuTTY.PuTTY' -ChocoIds 'putty' -Commands 'putty' -DisplayNames @('PuTTY')
    New-App -Name 'EFI Boot Editor' -Category 'Admin' -WingetIds 'EFIBootEditor.EFIBootEditor' -DisplayNames @('EFI Boot Editor','EFIBootEditor')
    New-App -Name 'RustDesk' -Category 'Remote' -WingetIds 'RustDesk.RustDesk' -ChocoIds 'rustdesk' -DisplayNames @('RustDesk')
    New-App -Name 'mRemoteNG' -Category 'Remote' -WingetIds 'mRemoteNG.mRemoteNG' -ChocoIds 'mremoteng' -DisplayNames @('mRemoteNG')
    New-App -Name 'WinSCP' -Category 'Network' -WingetIds 'WinSCP.WinSCP' -ChocoIds 'winscp' -Commands 'winscp' -DisplayNames @('WinSCP')
    New-App -Name 'Nmap' -Category 'Network' -WingetIds 'Insecure.Nmap' -ChocoIds 'nmap' -Commands 'nmap' -DisplayNames @('Nmap')
    New-App -Name 'Wireshark' -Category 'Network' -WingetIds 'WiresharkFoundation.Wireshark' -ChocoIds 'wireshark' -DisplayNames @('Wireshark')

    # Diagnóstico / segurança / terminal / CLI
    New-App -Name 'CPU-Z' -Category 'Diagnostics' -WingetIds 'CPUID.CPU-Z' -ChocoIds 'cpu-z' -DisplayNames @('CPUID CPU-Z','CPU-Z')
    New-App -Name 'KeePassXC' -Category 'Security' -WingetIds 'KeePassXCTeam.KeePassXC' -ChocoIds 'keepassxc' -DisplayNames @('KeePassXC')
    New-App -Name 'Cryptomator' -Category 'Security' -WingetIds 'Cryptomator.Cryptomator' -ChocoIds 'cryptomator' -DisplayNames @('Cryptomator')
    New-App -Name 'HxD Hex Editor' -Category 'Editor' -WingetIds 'MHNexus.HxD' -ChocoIds 'hxd' -DisplayNames @('HxD Hex Editor','HxD')
    New-App -Name 'Alacritty Terminal' -Category 'Terminal' -WingetIds 'Alacritty.Alacritty' -ChocoIds 'alacritty' -ScoopIds 'extras/alacritty' -ScoopBuckets 'extras' -Commands 'alacritty' -DisplayNames @('Alacritty')
    New-App -Name 'CrystalDiskInfo' -Category 'Diagnostics' -WingetIds 'CrystalDewWorld.CrystalDiskInfo' -ChocoIds 'crystaldiskinfo' -DisplayNames @('CrystalDiskInfo')
    New-App -Name 'HWiNFO' -Category 'Diagnostics' -WingetIds 'REALiX.HWiNFO' -ChocoIds 'hwinfo' -DisplayNames @('HWiNFO')
    New-App -Name 'CrystalDiskMark' -Category 'Diagnostics' -WingetIds 'CrystalDewWorld.CrystalDiskMark' -ChocoIds 'crystaldiskmark' -DisplayNames @('CrystalDiskMark')
    New-App -Name 'Rufus' -Category 'Utilities' -WingetIds 'Rufus.Rufus' -ChocoIds 'rufus' -ScoopIds 'main/rufus' -ScoopBuckets 'main' -DisplayNames @('Rufus')
    New-App -Name 'Tabby' -Category 'Terminal' -WingetIds 'Eugeny.Tabby' -ChocoIds 'tabby' -DisplayNames @('Tabby')
    New-App -Name 'NanaZip' -Category 'Archive' -WingetIds 'M2Team.NanaZip' -ChocoIds 'nanazip' -DisplayNames @('NanaZip')
    New-App -Name 'TranslucentTB' -Category 'Utilities' -WingetIds 'TranslucentTB.TranslucentTB' -ChocoIds 'translucenttb' -DisplayNames @('TranslucentTB')
    New-App -Name 'JDownloader' -Category 'Download' -WingetIds 'AppWork.JDownloader' -ChocoIds 'jdownloader' -DisplayNames @('JDownloader')
    New-App -Name 'Neofetch' -Category 'CLI' -ChocoIds 'neofetch' -ScoopIds 'main/neofetch' -ScoopBuckets 'main' -Commands 'neofetch' -ManagerOrder @('scoop','choco')
    New-App -Name 'ExifCleaner' -Category 'Security' -WingetIds 'szTheory.exifcleaner' -ChocoIds 'exifcleaner' -DisplayNames @('ExifCleaner')
    New-App -Name 'Glary Utilities' -Category 'Utilities' -WingetIds 'Glarysoft.GlaryUtilities' -ChocoIds 'glaryutilities-free' -DisplayNames @('Glary Utilities')
    New-App -Name 'VeraCrypt' -Category 'Security' -WingetIds 'IDRIX.VeraCrypt' -ChocoIds 'veracrypt' -DisplayNames @('VeraCrypt')
    New-App -Name 'bat' -Category 'CLI' -WingetIds 'sharkdp.bat' -ChocoIds 'bat' -ScoopIds 'main/bat' -ScoopBuckets 'main' -Commands 'bat'
    New-App -Name 'fastfetch' -Category 'CLI' -WingetIds 'Fastfetch-cli.Fastfetch' -ChocoIds 'fastfetch' -ScoopIds 'main/fastfetch' -ScoopBuckets 'main' -Commands 'fastfetch'
)

Test-CatalogHealth -Apps $RawApps

# Deduplicação por nome exato.
$Apps = @($RawApps | Group-Object Name | ForEach-Object { $_.Group | Select-Object -First 1 })

# ---------------------------------------------------------------------
# Execução
# ---------------------------------------------------------------------

if (-not $WhatIfPreference) {
    New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
}
$logFile = Join-Path $LogDirectory ("essentials-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$reportCsv = Join-Path $LogDirectory ("essentials-report-{0}.csv" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$catalogReportCsv = Join-Path $LogDirectory ("essentials-catalog-validation-{0}.csv" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$transcriptStarted = $false

if (-not $WhatIfPreference) {
    Start-Transcript -Path $logFile -Append | Out-Null
    $transcriptStarted = $true
}

try {
    Write-Status INFO "essentials.ps1 iniciado."
    Write-Status INFO "Apps no catálogo: $($Apps.Count)"
    Write-Status INFO "Log: $logFile"
    Write-Status INFO "PowerShell: $($PSVersionTable.PSVersion)"

    Refresh-EnvironmentPath

    if (Test-Administrator) {
        Write-Status OK "Sessão administrativa detectada."
    }
    elseif ($ValidateCatalogOnly -or $WhatIfPreference) {
        Write-Status WARN "Sessão não administrativa. Permitido para validação/simulação; instalações reais exigem Administrador."
    }
    else {
        throw "Execute este script em uma sessão do PowerShell como Administrador, ou use -ValidateCatalogOnly/-WhatIf."
    }

    foreach ($tool in @('winget','choco','scoop')) {
        if (Test-CommandAvailable $tool) {
            Write-Status OK "$tool encontrado."
        }
        else {
            Write-Status WARN "$tool não encontrado. O script continuará, mas perderá este método de instalação."
        }
    }

    if ($ValidateCatalogOnly) {
        Invoke-CatalogValidation -Apps $Apps

        $script:CatalogFindings | Export-Csv -Path $catalogReportCsv -NoTypeInformation -Encoding UTF8

        Write-Host ''
        Write-Status INFO "Resumo da validação de catálogo:"
        $script:CatalogFindings | Sort-Object Status, Manager, App | Format-Table -AutoSize | Out-String | Write-Host
        Write-Status INFO "Relatório CSV: $catalogReportCsv"
        Write-Status INFO "Log completo: $logFile"

        $catalogFailureCount = @($script:CatalogFindings | Where-Object { $_.Status -in @('ERROR','MISSING') }).Count
        $catalogPendingCount = @($script:CatalogFindings | Where-Object { $_.Status -in @('WARN','TOOL_MISSING','BUCKET_MISSING','MANUAL') }).Count

        if ($catalogFailureCount -gt 0) {
            Write-Status ERROR "Validação finalizada com $catalogFailureCount erro(s)/pacote(s) ausente(s) e $catalogPendingCount aviso(s)/pendência(s)."
            exit 1
        }

        if ($catalogPendingCount -gt 0) {
            Write-Status WARN "Validação finalizada sem erros críticos, mas com $catalogPendingCount aviso(s)/pendência(s)."
            exit 2
        }

        Write-Status OK "Validação de catálogo finalizada sem falhas."
        exit 0
    }

    foreach ($app in $Apps) {
        try {
            Install-App -App $app
        }
        catch {
            $script:Failures++
            Write-Status ERROR "$($app.Name): erro inesperado: $($_.Exception.Message)"
            Add-Summary -Name $app.Name -Status 'FAILED' -Message $_.Exception.Message -App $app
        }

        Write-Host ''
    }

    $script:Summary | Export-Csv -Path $reportCsv -NoTypeInformation -Encoding UTF8

    Write-Host ''
    Write-Status INFO "Resumo final:"
    $script:Summary | Sort-Object Status, Name | Format-Table -AutoSize | Out-String | Write-Host

    Write-Status INFO "Relatório CSV: $reportCsv"
    Write-Status INFO "Log completo: $logFile"

    $failedCount = @($script:Summary | Where-Object { $_.Status -eq 'FAILED' }).Count
    $manualCount = @($script:Summary | Where-Object { $_.Status -eq 'MANUAL' }).Count

    if ($failedCount -gt 0) {
        Write-Status ERROR "Finalizado com $failedCount falha(s) e $manualCount item(ns) manuais."
        exit 1
    }

    if ($manualCount -gt 0) {
        Write-Status WARN "Finalizado sem falhas críticas, mas com $manualCount item(ns) manuais."
        exit 2
    }

    Write-Status OK "Finalizado sem falhas."
    exit 0
}
finally {
    if ($transcriptStarted) {
        Stop-Transcript | Out-Null
    }
}

