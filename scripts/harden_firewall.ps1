#Requires -RunAsAdministrator
param(
    [string]$LanSubnet = '192.168.1.0/24',
    [int]$WebUiPort = 3000,
    [switch]$LocalhostOnly,
    [switch]$AllowAllPrivateInterfaces,
    [string]$SetInterfacePrivate = '',
    [string]$TrustRootCaPath = '',
    [string]$RootDir = ''
)

$ErrorActionPreference = 'Stop'

$commonMod = if (Test-Path -LiteralPath (Join-Path $PSScriptRoot "Common.psm1")) {
    Join-Path $PSScriptRoot "Common.psm1"
} else {
    Join-Path $PSScriptRoot "scripts\Common.psm1"
}
Import-Module $commonMod -Force

function ConvertTo-UInt32([string]$Ip) {
    $bytes = ([System.Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    if ($bytes.Length -ne 4) { throw "Expected IPv4 address: $Ip" }
    [Array]::Reverse($bytes)
    return [BitConverter]::ToUInt32($bytes, 0)
}

function ConvertFrom-UInt32([uint32]$Value) {
    $bytes = [BitConverter]::GetBytes($Value)
    [Array]::Reverse($bytes)
    return ([System.Net.IPAddress]::new($bytes)).ToString()
}

function Get-InverseIpv4Ranges([string[]]$Cidrs) {
    $maxIp = [uint64]4294967295
    # Always keep loopback (127.0.0.0/8) excluded from block ranges.
    $excluded = New-Object System.Collections.Generic.List[hashtable]
    $excluded.Add(@{ Start = [uint64](ConvertTo-UInt32 '127.0.0.0'); End = [uint64](ConvertTo-UInt32 '127.255.255.255') })

    foreach ($cidr in $Cidrs) {
        if ($cidr -notmatch '^(\d{1,3}(?:\.\d{1,3}){3})/(\d{1,2})$') {
            throw "Invalid IPv4 CIDR: $cidr"
        }
        $prefix = [int]$Matches[2]
        if ($prefix -lt 1 -or $prefix -gt 32) {
            throw "CIDR prefix must be between 1 and 32: $cidr"
        }
        $ipVal = [uint64](ConvertTo-UInt32 $Matches[1])
        $mask = if ($prefix -eq 32) { $maxIp } else { ($maxIp -shl (32 - $prefix)) -band $maxIp }
        $netStart = $ipVal -band $mask
        $netEnd = $netStart -bor ($maxIp -bxor $mask)
        $excluded.Add(@{ Start = $netStart; End = $netEnd })
    }

    $sorted = $excluded | Sort-Object { $_.Start }
    $merged = New-Object System.Collections.Generic.List[hashtable]
    foreach ($seg in $sorted) {
        if ($merged.Count -eq 0 -or $seg.Start -gt ($merged[$merged.Count - 1].End + 1)) {
            $merged.Add(@{ Start = $seg.Start; End = $seg.End })
        } elseif ($seg.End -gt $merged[$merged.Count - 1].End) {
            $merged[$merged.Count - 1].End = $seg.End
        }
    }

    $ranges = New-Object System.Collections.Generic.List[string]
    $cursor = [uint64]0
    foreach ($seg in $merged) {
        if ($cursor -lt $seg.Start) {
            $ranges.Add("$(ConvertFrom-UInt32 ([uint32]$cursor))-$(ConvertFrom-UInt32 ([uint32]($seg.Start - 1)))")
        }
        $cursor = $seg.End + 1
    }
    if ($cursor -le $maxIp) {
        $ranges.Add("$(ConvertFrom-UInt32 ([uint32]$cursor))-$(ConvertFrom-UInt32 ([uint32]$maxIp))")
    }
    return $ranges.ToArray()
}

$portScopeLabel = if ($LocalhostOnly) { "port $WebUiPort -> localhost only" } else { "port $WebUiPort -> $LanSubnet" }
Write-Host "=== Applying Windows Firewall rules ($portScopeLabel, backends -> WSL2 only) ===" -ForegroundColor Cyan

if (-not [string]::IsNullOrWhiteSpace($SetInterfacePrivate)) {
    Set-NetConnectionProfile -InterfaceAlias $SetInterfacePrivate -NetworkCategory Private
    Write-Host "[OK] Switched network interface '$SetInterfacePrivate' to Private profile" -ForegroundColor Green
}

# 1. Disable overly broad default "Query User" inbound Allow rules matched by executable path
#    (avoids disabling unrelated local Python dev servers).
$targetExePatterns = @(
    '*ollama*.exe',
    '*com.docker.backend.exe',
    '*llama-server.exe',
    '*\ComfyUI\.venv\*python*.exe',
    '*\ComfyUI-app\.venv\*python*.exe',
    '*\comfyui\.venv\*python*.exe',
    '*\uv\python\*python*.exe'
)
$openRules = Get-NetFirewallRule -Direction Inbound -Action Allow -Enabled True -ErrorAction SilentlyContinue | Where-Object {
    $_.DisplayName -notlike 'AI-Stack:*' -and $_.DisplayName -notlike 'KI-Setup:*'
}
$resolvedRoot = Resolve-AiStackRoot -ScriptDir $PSScriptRoot -ExplicitRoot $RootDir
$disabledRecordPath = Join-Path $resolvedRoot "state\disabled-firewall-rules.json"
$recordedDisabled = New-Object System.Collections.Generic.List[object]
$seenRuleNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
if (Test-Path -LiteralPath $disabledRecordPath) {
    try {
        $prevRecs = Get-Content -LiteralPath $disabledRecordPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($r in @($prevRecs.rules)) {
            if ($r -and $r.name -and $seenRuleNames.Add([string]$r.name)) {
                $recordedDisabled.Add($r)
            }
        }
    } catch {}
}

foreach ($rule in $openRules) {
    $appFilter = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $rule -ErrorAction SilentlyContinue
    $prog = if ($appFilter) { [string]$appFilter.Program } else { "" }
    if ($prog -and ($targetExePatterns | Where-Object { $prog -like $_ })) {
        Disable-NetFirewallRule -Name $rule.Name
        if ($seenRuleNames.Add([string]$rule.Name)) {
            $recordedDisabled.Add([ordered]@{
                name         = [string]$rule.Name
                display_name = [string]$rule.DisplayName
                program      = $prog
                disabled_at  = (Get-Date -Format "o")
            })
        }
        Write-Host "[OK] Disabled broad inbound rule '$($rule.DisplayName)' ($prog): $($rule.Name)" -ForegroundColor Yellow
    }
}
if ($recordedDisabled.Count -gt 0) {
    $recObj = [ordered]@{
        schema_version = 1
        updated_at     = (Get-Date -Format "o")
        rules          = $recordedDisabled.ToArray()
    }
    Write-Utf8NoBomLf -Path $disabledRecordPath -Content (($recObj | ConvertTo-Json -Depth 5) + "`n")
}

# 2. Remove previous rules created by this script (including legacy KI-Setup:* prefix) for idempotency.
Get-NetFirewallRule -DisplayName 'KI-Setup:*', 'AI-Stack:*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule

# 3. Allow loopback + full WSL2 NAT pool (survives wsl --shutdown / reboot /20 rotation)
#    while pinning Allow rules strictly to active vEthernet* adapters when present.
$vEthIps = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
    $_.InterfaceAlias -like 'vEthernet*'
})
$vEthAliases = @($vEthIps | Select-Object -ExpandProperty InterfaceAlias -Unique)
$wslSubnets = @('127.0.0.1/32', '172.16.0.0/12', '192.168.65.0/24', '192.168.112.0/20')
foreach ($ip in $vEthIps) {
    $cidr = Get-Ipv4Cidr -IpAddress $ip.IPAddress -PrefixLength ([int]$ip.PrefixLength)
    if ($wslSubnets -notcontains $cidr) {
        $wslSubnets += $cidr
    }
}
if ($vEthAliases.Count -eq 0) {
    Write-Host "[WARN] No active vEthernet (WSL2) adapter found yet; Allow rules are not interface-pinned (re-run harden_firewall.ps1 once Docker/WSL2 is running to pin them to vEthernet*)." -ForegroundColor Yellow
}
Write-Host "[INFO] Allowed loopback/WSL2 subnets: $($wslSubnets -join ', ') (vEthernet interfaces: $(if ($vEthAliases.Count -gt 0) { $vEthAliases -join ', ' } else { 'none-detected-yet' }))" -ForegroundColor DarkCyan

# 4. Allow Docker Desktop backend traffic from loopback/WSL2 only.
$dockerExe = Join-Path $env:ProgramFiles 'Docker\Docker\resources\com.docker.backend.exe'
if (Test-Path $dockerExe) {
    $dockerRuleParams = @{
        DisplayName   = 'AI-Stack: Allow Docker Backend (WSL2 Internal)'
        Direction     = 'Inbound'
        Action        = 'Allow'
        Program       = $dockerExe
        Profile       = 'Any'
        RemoteAddress = $wslSubnets
    }
    if ($vEthAliases.Count -gt 0) { $dockerRuleParams["InterfaceAlias"] = $vEthAliases }
    New-NetFirewallRule @dockerRuleParams | Out-Null
    Write-Host "[OK] Created: AI-Stack: Allow Docker Backend (WSL2 Internal)" -ForegroundColor Green
}

# 5. Host backends (Ollama 11434, ComfyUI 8188, llama-server 8085): loopback and active WSL2 vEthernet only.
#    Compute the inverse block ranges dynamically from $wslSubnets so active vEthernet subnets are never blocked.
$blockedNonDockerRanges = Get-InverseIpv4Ranges $wslSubnets
$blockedNonLoopbackIpv6 = '::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff'

foreach ($svc in @(
    @{ Name = 'Ollama';      Port = 11434 },
    @{ Name = 'ComfyUI';     Port = 8188  },
    @{ Name = 'LlamaServer'; Port = 8085  }
)) {
    foreach ($proto in @('TCP', 'UDP')) {
        New-NetFirewallRule `
            -DisplayName "AI-Stack: Block $($svc.Name) $($svc.Port) (Physical/VPN $proto)" `
            -Direction Inbound `
            -Action Block `
            -Protocol $proto `
            -LocalPort $svc.Port `
            -Profile Any `
            -InterfaceType Wired, Wireless, RemoteAccess | Out-Null

        New-NetFirewallRule `
            -DisplayName "AI-Stack: Block $($svc.Name) $($svc.Port) (Non-Docker/VPN $proto)" `
            -Direction Inbound `
            -Action Block `
            -Protocol $proto `
            -LocalPort $svc.Port `
            -Profile Any `
            -RemoteAddress $blockedNonDockerRanges | Out-Null

        New-NetFirewallRule `
            -DisplayName "AI-Stack: Block $($svc.Name) $($svc.Port) (Non-Loopback IPv6 $proto)" `
            -Direction Inbound `
            -Action Block `
            -Protocol $proto `
            -LocalPort $svc.Port `
            -Profile Any `
            -RemoteAddress $blockedNonLoopbackIpv6 | Out-Null
    }

    New-NetFirewallRule `
        -DisplayName "AI-Stack: Allow $($svc.Name) $($svc.Port) (Loopback)" `
        -Direction Inbound `
        -Action Allow `
        -Protocol TCP `
        -LocalPort $svc.Port `
        -Profile Any `
        -RemoteAddress '127.0.0.1/32' | Out-Null

    $allowParams = @{
        DisplayName   = "AI-Stack: Allow $($svc.Name) $($svc.Port) (WSL2/Docker)"
        Direction     = 'Inbound'
        Action        = 'Allow'
        Protocol      = 'TCP'
        LocalPort     = $svc.Port
        Profile       = 'Any'
        RemoteAddress = $wslSubnets
    }
    if ($vEthAliases.Count -gt 0) { $allowParams["InterfaceAlias"] = $vEthAliases }
    New-NetFirewallRule @allowParams | Out-Null

    Write-Host "[OK] Restricted $($svc.Name) port $($svc.Port) to loopback and active WSL2 vEthernet (physical/VPN/IPv6 blocked)" -ForegroundColor Green
}

# 6. Open WebUI / Caddy entry point (port $WebUiPort TCP + UDP).
if ($LocalhostOnly) {
    $blockedNonLoopbackIpv4 = Get-InverseIpv4Ranges @()
    foreach ($proto in @('TCP', 'UDP')) {
        New-NetFirewallRule `
            -DisplayName "AI-Stack: Block Open WebUI $WebUiPort (Non-Loopback IPv4 $proto)" `
            -Direction Inbound `
            -Action Block `
            -Protocol $proto `
            -LocalPort $WebUiPort `
            -Profile Any `
            -RemoteAddress $blockedNonLoopbackIpv4 | Out-Null

        New-NetFirewallRule `
            -DisplayName "AI-Stack: Block Open WebUI $WebUiPort (Non-Loopback IPv6 $proto)" `
            -Direction Inbound `
            -Action Block `
            -Protocol $proto `
            -LocalPort $WebUiPort `
            -Profile Any `
            -RemoteAddress $blockedNonLoopbackIpv6 | Out-Null
    }
    Write-Host "[OK] Firewall rules applied (port $WebUiPort -> localhost only, ports 11434/8188/8085 -> WSL2 only, non-loopback IPv6 blocked)." -ForegroundColor Green
} else {
    $blockedNonLanRanges = Get-InverseIpv4Ranges @($LanSubnet)
    $lanInterfaces = if ($AllowAllPrivateInterfaces) { 'Any' } else { @('Wired', 'Wireless') }
    foreach ($proto in @('TCP', 'UDP')) {
        New-NetFirewallRule `
            -DisplayName "AI-Stack: Allow Open WebUI $WebUiPort (LAN Private $proto)" `
            -Direction Inbound `
            -Action Allow `
            -Protocol $proto `
            -LocalPort $WebUiPort `
            -Profile Private `
            -InterfaceType $lanInterfaces `
            -RemoteAddress $LanSubnet | Out-Null

        New-NetFirewallRule `
            -DisplayName "AI-Stack: Block Open WebUI $WebUiPort (Public & Domain $proto)" `
            -Direction Inbound `
            -Action Block `
            -Protocol $proto `
            -LocalPort $WebUiPort `
            -Profile @('Public', 'Domain') `
            -RemoteAddress Any | Out-Null

        New-NetFirewallRule `
            -DisplayName "AI-Stack: Block Open WebUI $WebUiPort (Non-LAN/VPN $proto)" `
            -Direction Inbound `
            -Action Block `
            -Protocol $proto `
            -LocalPort $WebUiPort `
            -Profile Private `
            -RemoteAddress $blockedNonLanRanges | Out-Null

        New-NetFirewallRule `
            -DisplayName "AI-Stack: Block Open WebUI $WebUiPort (Non-Loopback IPv6 $proto)" `
            -Direction Inbound `
            -Action Block `
            -Protocol $proto `
            -LocalPort $WebUiPort `
            -Profile Any `
            -RemoteAddress $blockedNonLoopbackIpv6 | Out-Null
    }
    Write-Host "[OK] Firewall rules applied (port $WebUiPort -> $LanSubnet, ports 11434/8188/8085 -> WSL2 only, non-loopback IPv6 blocked)." -ForegroundColor Green
}

# 7. Optional local Caddy Root CA trust inside the same elevated run.
if (-not [string]::IsNullOrWhiteSpace($TrustRootCaPath)) {
    if (Test-Path -LiteralPath $TrustRootCaPath) {
        Import-Certificate -FilePath $TrustRootCaPath -CertStoreLocation 'Cert:\LocalMachine\Root' | Out-Null
        Write-Host "[OK] Imported local Root CA into Cert:\LocalMachine\Root: $TrustRootCaPath" -ForegroundColor Green
    } else {
        Write-Host "[WARN] TrustRootCaPath not found: $TrustRootCaPath" -ForegroundColor Yellow
    }
}
