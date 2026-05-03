<#
.SYNOPSIS
    01 - First Installs

.DESCRIPTION
    Verifica e instala/repara, se necessário:
      - WinGet
      - Chocolatey
      - Scoop

    Opcionalmente, com -ConfigureNetwork, tenta configurar adaptadores Ethernet
    físicos para o maior valor "Full Duplex" exposto pelo driver em
    "Speed & Duplex".

.NOTES
    Execute em Windows PowerShell 5.1+ como Administrador.

    Atenção: alterar "Speed & Duplex" pode derrubar a conexão temporariamente
    e, em alguns ambientes, forçar uma velocidade acima do switch/cabo pode
    deixar a interface sem link. Por padrão, este script NÃO altera rede.
    Quando -ConfigureNetwork é usado, o script ainda NÃO altera Wi-Fi, VPNs,
    adaptadores virtuais, Bluetooth nem Hyper-V/TAP.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\01 - First Installs.ps1"

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\01 - First Installs.ps1" -ConfigureNetwork -AdapterName "Ethernet"

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\01 - First Installs.ps1" -WhatIf
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]$SkipWinget,
    [switch]$SkipChocolatey,
    [switch]$SkipScoop,

    # Mantido por compatibilidade; a rede só roda quando -ConfigureNetwork for usado.
    [switch]$SkipNetwork,

    # Opt-in explícito para alterar Speed & Duplex de adaptadores Ethernet.
    [switch]$ConfigureNetwork,

    # Wi-Fi normalmente não expõe Speed & Duplex e não deve ser forçado.
    [switch]$IncludeWireless,

    # Por padrão, reinicia o adaptador alterado para aplicar a mudança.
    [switch]$NoNetworkRestart,

    # Se informado, limita a configuração de rede a estes nomes de adaptador.
    [string[]]$AdapterName,

    [string]$LogDirectory = "$env:ProgramData\FirstInstalls\Logs"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:Failures = 0
$script:Results = New-Object System.Collections.Generic.List[object]

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Status {
    param(
        [ValidateSet('INFO','OK','WARN','ERROR')]
        [string]$Level,
        [string]$Message
    )

    $color = switch ($Level) {
        'INFO'  { 'Cyan' }
        'OK'    { 'Green' }
        'WARN'  { 'Yellow' }
        'ERROR' { 'Red' }
    }

    Write-Host ("[{0}] {1}" -f $Level, $Message) -ForegroundColor $color
}

function Add-Result {
    param(
        [string]$Step,
        [string]$Status,
        [string]$Message = ''
    )

    $script:Results.Add([pscustomobject]@{
        Step    = $Step
        Status  = $Status
        Message = $Message
    }) | Out-Null
}

function Invoke-Step {
    param(
        [string]$Name,
        [scriptblock]$Action
    )

    Write-Status INFO "Iniciando: $Name"

    try {
        & $Action
        Add-Result -Step $Name -Status 'OK'
        Write-Status OK "Concluído: $Name"
    }
    catch {
        $script:Failures++
        $msg = $_.Exception.Message
        Add-Result -Step $Name -Status 'FALHOU' -Message $msg
        Write-Status ERROR "$Name falhou: $msg"
    }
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

function Enable-Tls12 {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
    catch {
        Write-Status WARN "Não foi possível forçar TLS 1.2: $($_.Exception.Message)"
    }
}

function Save-Url {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$OutFile
    )

    Enable-Tls12
    Write-Status INFO "Baixando: $Uri"
    Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing -MaximumRedirection 10
    if (-not (Test-Path -LiteralPath $OutFile)) {
        throw "Download não criou o arquivo esperado: $OutFile"
    }
}

function Install-WinGetIfMissing {
    Refresh-EnvironmentPath

    if (Test-CommandAvailable 'winget') {
        try {
            $version = (& winget --version 2>$null)
            Write-Status OK "WinGet já instalado: $version"
        }
        catch {
            Write-Status WARN "WinGet encontrado no PATH, mas a versão não pôde ser lida: $($_.Exception.Message)"
        }
        return
    }

    Write-Status WARN "WinGet não encontrado. Instalando/reparando via Microsoft.WinGet.Client..."

    if (-not $PSCmdlet.ShouldProcess('WinGet', 'Instalar/reparar o gerenciador de pacotes')) {
        Write-Status WARN "Simulação: WinGet seria instalado/reparado."
        return
    }

    Enable-Tls12

    if (-not (Get-PackageProvider -Name NuGet -ErrorAction SilentlyContinue)) {
        Install-PackageProvider -Name NuGet -Force | Out-Null
    }

    Install-Module -Name Microsoft.WinGet.Client -Force -Repository PSGallery -Scope AllUsers -AllowClobber | Out-Null
    Import-Module Microsoft.WinGet.Client -Force

    $repairCommand = Get-Command Repair-WinGetPackageManager -ErrorAction Stop
    $repairParams = @{}

    foreach ($paramName in @('AllUsers','Force','Latest')) {
        if ($repairCommand.Parameters.ContainsKey($paramName)) {
            $repairParams[$paramName] = $true
        }
    }

    Repair-WinGetPackageManager @repairParams | Out-Null

    Refresh-EnvironmentPath
    Start-Sleep -Seconds 2

    if (-not (Test-CommandAvailable 'winget')) {
        throw "WinGet foi instalado/reparado, mas winget.exe ainda não apareceu no PATH desta sessão. Feche e abra o PowerShell, ou verifique App execution aliases."
    }

    $version = (& winget --version 2>$null)
    Write-Status OK "WinGet instalado/reparado: $version"

    try {
        & winget source update --disable-interactivity | Out-Null
    }
    catch {
        Write-Status WARN "WinGet instalado, mas 'winget source update' retornou aviso/erro: $($_.Exception.Message)"
    }
}

function Install-ChocolateyIfMissing {
    Refresh-EnvironmentPath

    if (Test-CommandAvailable 'choco') {
        try {
            $version = (& choco --version 2>$null)
            Write-Status OK "Chocolatey já instalado: $version"
        }
        catch {
            Write-Status WARN "Chocolatey encontrado no PATH, mas a versão não pôde ser lida: $($_.Exception.Message)"
        }
        return
    }

    Write-Status WARN "Chocolatey não encontrado. Instalando via script oficial..."

    if (-not $PSCmdlet.ShouldProcess('Chocolatey', 'Baixar e executar o instalador oficial')) {
        Write-Status WARN "Simulação: Chocolatey seria instalado via script oficial."
        return
    }

    $installer = Join-Path ([IO.Path]::GetTempPath()) ("install-chocolatey-{0}.ps1" -f ([guid]::NewGuid().ToString('N')))

    try {
        Save-Url -Uri 'https://community.chocolatey.org/install.ps1' -OutFile $installer

        Set-ExecutionPolicy Bypass -Scope Process -Force
        $env:chocolateyUseWindowsCompression = 'true'

        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installer
        if ($LASTEXITCODE -ne 0) {
            throw "Instalador do Chocolatey retornou código $LASTEXITCODE"
        }
    }
    finally {
        if (Test-Path -LiteralPath $installer) {
            Remove-Item -LiteralPath $installer -Force -ErrorAction SilentlyContinue
        }
    }

    Refresh-EnvironmentPath

    if (-not (Test-CommandAvailable 'choco')) {
        throw "Chocolatey aparentemente instalou, mas choco.exe não apareceu no PATH."
    }

    $version = (& choco --version 2>$null)
    Write-Status OK "Chocolatey instalado: $version"
}

function Install-ScoopIfMissing {
    Refresh-EnvironmentPath

    if (Test-CommandAvailable 'scoop') {
        try {
            $version = (& scoop --version 2>$null | Select-Object -First 1)
            Write-Status OK "Scoop já instalado: $version"
        }
        catch {
            Write-Status WARN "Scoop encontrado no PATH, mas a versão não pôde ser lida: $($_.Exception.Message)"
        }
        return
    }

    Write-Status WARN "Scoop não encontrado. Instalando via get.scoop.sh..."

    if (-not $PSCmdlet.ShouldProcess('Scoop', 'Baixar e executar o instalador oficial')) {
        Write-Status WARN "Simulação: Scoop seria instalado via get.scoop.sh."
        return
    }

    $currentUserPolicy = Get-ExecutionPolicy -Scope CurrentUser
    if ($currentUserPolicy -in @('Restricted','Undefined')) {
        Write-Status INFO "Ajustando ExecutionPolicy do CurrentUser para RemoteSigned, necessário para o Scoop."
        Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force
    }

    $installer = Join-Path ([IO.Path]::GetTempPath()) ("install-scoop-{0}.ps1" -f ([guid]::NewGuid().ToString('N')))

    try {
        Save-Url -Uri 'https://get.scoop.sh' -OutFile $installer

        $args = @('-NoProfile', '-ExecutionPolicy', 'RemoteSigned', '-File', $installer)

        if (Test-Administrator) {
            # O instalador do Scoop bloqueia instalação elevada por padrão.
            # Em script de provisionamento administrativo, usamos o parâmetro explícito.
            $args += '-RunAsAdmin'
        }

        & powershell.exe @args
        if ($LASTEXITCODE -ne 0) {
            throw "Instalador do Scoop retornou código $LASTEXITCODE"
        }
    }
    finally {
        if (Test-Path -LiteralPath $installer) {
            Remove-Item -LiteralPath $installer -Force -ErrorAction SilentlyContinue
        }
    }

    $scoopShims = Join-Path $HOME 'scoop\shims'
    if ((Test-Path -LiteralPath $scoopShims) -and (($env:Path -split ';') -notcontains $scoopShims)) {
        $env:Path = "$scoopShims;$env:Path"
    }

    Refresh-EnvironmentPath

    if (-not (Test-CommandAvailable 'scoop')) {
        throw "Scoop aparentemente instalou, mas scoop.ps1/shims não apareceram no PATH."
    }

    $version = (& scoop --version 2>$null | Select-Object -First 1)
    Write-Status OK "Scoop instalado: $version"
}

function Convert-SpeedTextToMbps {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }

    $normalized = ($Text -replace ',', '.').Trim()

    if ($normalized -notmatch '(?i)\d') {
        return $null
    }

    if ($normalized -match '(?i)(?<num>\d+(?:\.\d+)?)\s*(?<unit>t|g|m|k)?\s*(?:b(?:it)?/?s|bps|bits?)?') {
        $number = [double]::Parse($matches['num'], [Globalization.CultureInfo]::InvariantCulture)
        $unit = $matches['unit']

        if ([string]::IsNullOrWhiteSpace($unit)) {
            # Valores sem unidade são raros em DisplayValue. Para candidatos conhecidos,
            # tratamos como Mbps.
            return $number
        }

        switch ($unit.ToLowerInvariant()) {
            't' { return $number * 1000000 }
            'g' { return $number * 1000 }
            'm' { return $number }
            'k' { return $number / 1000 }
            default { return $number }
        }
    }

    return $null
}

function Get-FullDuplexCandidates {
    param([Parameter(Mandatory)]$AdvancedProperty)

    $values = @()

    if ($AdvancedProperty.PSObject.Properties.Name -contains 'ValidDisplayValues') {
        $valid = @($AdvancedProperty.ValidDisplayValues) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        if ($valid.Count -gt 0) {
            $values = $valid
        }
    }

    if ($values.Count -eq 0) {
        # Fallback para drivers que não expõem ValidDisplayValues.
        # A ordem real será recalculada por Mbps.
        $values = @(
            '100 Gbps Full Duplex',
            '50 Gbps Full Duplex',
            '40 Gbps Full Duplex',
            '25 Gbps Full Duplex',
            '10 Gbps Full Duplex',
            '5 Gbps Full Duplex',
            '2.5 Gbps Full Duplex',
            '1.0 Gbps Full Duplex',
            '1 Gbps Full Duplex',
            '1000 Mbps Full Duplex',
            '100 Mbps Full Duplex',
            '10 Mbps Full Duplex'
        )
    }

    $candidates = foreach ($value in $values) {
        $text = [string]$value

        if ($text -match '(?i)full' -and $text -notmatch '(?i)half|auto') {
            $mbps = Convert-SpeedTextToMbps -Text $text
            if ($null -ne $mbps -and $mbps -gt 0) {
                [pscustomobject]@{
                    DisplayValue = $text
                    Mbps         = [double]$mbps
                }
            }
        }
    }

    $candidates |
        Sort-Object Mbps -Descending |
        Group-Object DisplayValue |
        ForEach-Object { $_.Group | Select-Object -First 1 }
}

function Get-TargetNetworkAdapters {
    if ($AdapterName -and $AdapterName.Count -gt 0) {
        return @(Get-NetAdapter -Name $AdapterName -ErrorAction Stop)
    }

    $adapters = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object {
        $_.HardwareInterface -eq $true -and
        $_.Status -ne 'Disabled'
    })

    if (-not $IncludeWireless) {
        $adapters = @($adapters | Where-Object {
            $text = "$($_.Name) $($_.InterfaceDescription)"
            $text -notmatch '(?i)wi-?fi|wireless|802\.11|bluetooth|hyper-v|virtual|vpn|tap|loopback|tunnel'
        })
    }

    return $adapters
}

function Find-SpeedDuplexProperty {
    param([Parameter(Mandatory)][string]$AdapterNameValue)

    $properties = @(Get-NetAdapterAdvancedProperty -Name $AdapterNameValue -AllProperties -ErrorAction Stop)

    $preferred = @($properties | Where-Object {
        (
            $_.DisplayName -match '(?i)^speed\s*&\s*duplex$' -or
            $_.DisplayName -match '(?i)speed.*duplex' -or
            $_.DisplayName -match '(?i)duplex.*speed' -or
            $_.RegistryKeyword -match '(?i)^\*?speedduplex$' -or
            $_.RegistryKeyword -match '(?i)speed.*duplex'
        )
    })

    return ($preferred | Select-Object -First 1)
}

function Set-AdapterMaxFullDuplex {
    param([Parameter(Mandatory)]$Adapter)

    Write-Status INFO "Analisando adaptador: $($Adapter.Name) [$($Adapter.InterfaceDescription)]"

    $property = Find-SpeedDuplexProperty -AdapterNameValue $Adapter.Name

    if (-not $property) {
        Write-Status WARN "Adaptador '$($Adapter.Name)' não expõe propriedade Speed & Duplex via driver. Ignorando."
        return
    }

    $candidates = @(Get-FullDuplexCandidates -AdvancedProperty $property)

    if ($candidates.Count -eq 0) {
        Write-Status WARN "Adaptador '$($Adapter.Name)' não expõe valores Full Duplex válidos. Atual: '$($property.DisplayValue)'. Ignorando."
        return
    }

    $setCommand = Get-Command Set-NetAdapterAdvancedProperty -ErrorAction Stop
    $applied = $false
    $lastError = $null

    foreach ($candidate in $candidates) {
        $targetValue = $candidate.DisplayValue

        if ($property.DisplayValue -eq $targetValue) {
            Write-Status OK "Adaptador '$($Adapter.Name)' já está em '$targetValue'."
            $applied = $true
            break
        }

        $action = "Definir '$($property.DisplayName)' para '$targetValue'"
        if (-not $PSCmdlet.ShouldProcess($Adapter.Name, $action)) {
            $applied = $true
            break
        }

        try {
            $setParams = @{
                Name         = $Adapter.Name
                DisplayName  = $property.DisplayName
                DisplayValue = $targetValue
                ErrorAction  = 'Stop'
            }

            if ($setCommand.Parameters.ContainsKey('NoRestart')) {
                $setParams['NoRestart'] = $true
            }

            Set-NetAdapterAdvancedProperty @setParams
            Write-Status OK "Adaptador '$($Adapter.Name)' configurado para '$targetValue'."
            $applied = $true

            if (-not $NoNetworkRestart) {
                Write-Status WARN "Reiniciando adaptador '$($Adapter.Name)' para aplicar a alteração. A rede pode cair por alguns segundos."
                Restart-NetAdapter -Name $Adapter.Name -Confirm:$false -ErrorAction Stop
            }

            break
        }
        catch {
            $lastError = $_.Exception.Message
            Write-Status WARN "Valor '$targetValue' foi rejeitado pelo driver de '$($Adapter.Name)'. Tentando próximo..."
        }
    }

    if (-not $applied) {
        throw "Não foi possível aplicar nenhum valor Full Duplex em '$($Adapter.Name)'. Último erro: $lastError"
    }
}

function Configure-NetworkMaxFullDuplex {
    if (-not (Get-Command Get-NetAdapter -ErrorAction SilentlyContinue)) {
        throw "Cmdlets NetAdapter não disponíveis neste Windows/PowerShell."
    }

    if (-not (Test-Administrator) -and $WhatIfPreference) {
        Write-Status WARN "Simulação sem Administrador: a enumeração/configuração de adaptadores foi pulada."
        return
    }

    $targets = @(Get-TargetNetworkAdapters)

    if ($targets.Count -eq 0) {
        Write-Status WARN "Nenhum adaptador Ethernet físico elegível encontrado."
        return
    }

    foreach ($adapter in $targets) {
        try {
            Set-AdapterMaxFullDuplex -Adapter $adapter
        }
        catch {
            Write-Status ERROR "Falha no adaptador '$($adapter.Name)': $($_.Exception.Message)"
            $script:Failures++
            Add-Result -Step "Rede: $($adapter.Name)" -Status 'FALHOU' -Message $_.Exception.Message
        }
    }
}

# ---------------- MAIN ----------------

if (-not (Test-Administrator) -and -not $WhatIfPreference) {
    throw "Execute este script em uma sessão do PowerShell como Administrador, ou use -WhatIf para simulação."
}

if (-not $WhatIfPreference) {
    New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
}
$logFile = Join-Path $LogDirectory ("01-First-Installs-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$transcriptStarted = $false

if (-not $WhatIfPreference) {
    Start-Transcript -Path $logFile -Append | Out-Null
    $transcriptStarted = $true
}

try {
    Write-Status INFO "01 - First Installs iniciado."
    Write-Status INFO "Log: $logFile"
    Write-Status INFO "PowerShell: $($PSVersionTable.PSVersion)"
    if (Test-Administrator) {
        Write-Status OK "Sessão administrativa detectada."
    }
    else {
        Write-Status WARN "Sessão não administrativa. Permitido apenas porque -WhatIf está ativo."
    }

    Enable-Tls12
    Refresh-EnvironmentPath

    if (-not $SkipWinget) {
        Invoke-Step -Name 'Instalar/verificar WinGet' -Action { Install-WinGetIfMissing }
    }
    else {
        Write-Status WARN "Etapa WinGet ignorada por parâmetro."
    }

    if (-not $SkipChocolatey) {
        Invoke-Step -Name 'Instalar/verificar Chocolatey' -Action { Install-ChocolateyIfMissing }
    }
    else {
        Write-Status WARN "Etapa Chocolatey ignorada por parâmetro."
    }

    if (-not $SkipScoop) {
        Invoke-Step -Name 'Instalar/verificar Scoop' -Action { Install-ScoopIfMissing }
    }
    else {
        Write-Status WARN "Etapa Scoop ignorada por parâmetro."
    }

    if ($SkipNetwork) {
        Write-Status WARN "Etapa de rede ignorada por parâmetro -SkipNetwork."
    }
    elseif ($ConfigureNetwork) {
        Write-Status WARN "Configuração de rede habilitada por -ConfigureNetwork. A rede pode cair temporariamente."
        Invoke-Step -Name 'Configurar rede para maior Full Duplex disponível' -Action { Configure-NetworkMaxFullDuplex }
    }
    else {
        Write-Status WARN "Etapa de rede ignorada por padrão. Use -ConfigureNetwork para habilitar."
    }

    Write-Host ''
    Write-Status INFO "Resumo:"
    $script:Results | Format-Table -AutoSize | Out-String | Write-Host

    if ($script:Failures -gt 0) {
        Write-Status ERROR "Finalizado com $script:Failures falha(s). Veja o log: $logFile"
        exit 1
    }

    Write-Status OK "Finalizado sem falhas. Veja o log: $logFile"
    exit 0
}
finally {
    if ($transcriptStarted) {
        Stop-Transcript | Out-Null
    }
}
