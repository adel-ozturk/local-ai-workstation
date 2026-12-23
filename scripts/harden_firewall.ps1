#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'

Write-Host "=== Local AI Workstation Windows Firewall Hardening (Port 3000 LAN-only, Ollama 11434, ComfyUI 8188 & LlamaServer 8085 WSL2-only) ===" -ForegroundColor Cyan

# 1. Disable overly permissive Windows Query-User Inbound rules (Private + Public, Any)
$wideOpenApps = @('ollama.exe', 'Docker Desktop Backend', 'python.exe', 'llama-server.exe')
$openRules = Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object {
    $_.DisplayName -in $wideOpenApps -and $_.Direction -eq 'Inbound' -and $_.Action -eq 'Allow' -and $_.Enabled -eq 'True'
}
foreach ($rule in $openRules) {
    Disable-NetFirewallRule -Name $rule.Name
    Write-Host "[OK] Disabled permissive Query-User rule '$($rule.DisplayName)': $($rule.Name)" -ForegroundColor Yellow
}

# 2. Remove existing KI-Setup rules for clean idempotency
Get-NetFirewallRule -DisplayName 'KI-Setup:*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule

# 3. Dynamic local WSL2/Hyper-V subnets + standard WSL2 ranges (Hyper-V reassigns vEthernet on reboot)
$wslSubnets = @('127.0.0.1/32', '172.16.0.0/12', '192.168.65.0/24', '192.168.112.0/20')
$vEthIps = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
    $_.InterfaceAlias -like 'vEthernet*'
}
foreach ($ip in $vEthIps) {
    $ipBytes = ([System.Net.IPAddress]::Parse($ip.IPAddress)).GetAddressBytes()
    $maskInt = [uint32]([math]::Pow(2, 32) - [math]::Pow(2, 32 - $ip.PrefixLength))
    $maskBytes = [System.BitConverter]::GetBytes($maskInt)
    [Array]::Reverse($maskBytes)
    $netBytes = for ($i = 0; $i -lt 4; $i++) { $ipBytes[$i] -band $maskBytes[$i] }
    $cidr = "$(($netBytes -join '.'))/$($ip.PrefixLength)"
    if ($wslSubnets -notcontains $cidr) {
        $wslSubnets += $cidr
    }
}
Write-Host "[INFO] Allowed loopback/WSL2 subnets: $($wslSubnets -join ', ')" -ForegroundColor DarkCyan

# 4. Docker Desktop Backend: allow internal WSL2/container traffic explicitly
$dockerExe = 'C:\Program Files\Docker\Docker\resources\com.docker.backend.exe'
if (Test-Path $dockerExe) {
    New-NetFirewallRule `
        -DisplayName 'KI-Setup: Allow Docker Backend (WSL2 Internal)' `
        -Direction Inbound `
        -Action Allow `
        -Program $dockerExe `
        -Profile Any `
        -RemoteAddress $wslSubnets | Out-Null
    Write-Host "[OK] Created: KI-Setup: Allow Docker Backend (WSL2 Internal)" -ForegroundColor Green
}

# 5. Host AI backends: Ollama (11434), ComfyUI (8188) & LlamaServer (8085) - loopback + WSL2/Docker only
#    Block physical adapters (LAN & Wi-Fi -> also blocks 172.16/12 guest Wi-Fi) & VPNs (Tailscale 100.64/10, WireGuard 10/8, LAN subnet)
$LanSubnet = "192.168.1.0/24" # Adjust to match your private home LAN subnet
$blockedNonDockerRanges = @(
    '0.0.0.0-126.255.255.255',
    '128.0.0.0-172.15.255.255',
    '172.32.0.0-192.168.64.255',
    '192.168.66.0-192.168.111.255',
    '192.168.128.0-255.255.255.255'
)

foreach ($svc in @(
    @{ Name = 'Ollama';      Port = 11434 },
    @{ Name = 'ComfyUI';     Port = 8188  },
    @{ Name = 'LlamaServer'; Port = 8085  }
)) {
    foreach ($proto in @('TCP', 'UDP')) {
        New-NetFirewallRule `
            -DisplayName "KI-Setup: Block $($svc.Name) $($svc.Port) (Physical $proto)" `
            -Direction Inbound `
            -Action Block `
            -Protocol $proto `
            -LocalPort $svc.Port `
            -Profile Any `
            -InterfaceType Wired, Wireless | Out-Null

        New-NetFirewallRule `
            -DisplayName "KI-Setup: Block $($svc.Name) $($svc.Port) (Non-Docker/VPN $proto)" `
            -Direction Inbound `
            -Action Block `
            -Protocol $proto `
            -LocalPort $svc.Port `
            -Profile Any `
            -RemoteAddress $blockedNonDockerRanges | Out-Null
    }

    New-NetFirewallRule `
        -DisplayName "KI-Setup: Allow $($svc.Name) $($svc.Port) (WSL2/Docker)" `
        -Direction Inbound `
        -Action Allow `
        -Protocol TCP `
        -LocalPort $svc.Port `
        -Profile Any `
        -RemoteAddress $wslSubnets | Out-Null

    Write-Host "[OK] Locked down: $($svc.Name) port $($svc.Port) (WSL2/Docker reboot-safe, LAN/Wi-Fi/VPN blocked)" -ForegroundColor Green
}

# 6. Open WebUI via Caddy HTTPS & HTTP/3 QUIC (Port 3000 TCP + UDP):
#    Strictly allow only the private LAN subnet ($LanSubnet) on the Private profile (blocks Tailscale, Public & Domain)
foreach ($proto in @('TCP', 'UDP')) {
    New-NetFirewallRule `
        -DisplayName "KI-Setup: Allow Open WebUI 3000 (Home-LAN Private $proto)" `
        -Direction Inbound `
        -Action Allow `
        -Protocol $proto `
        -LocalPort 3000 `
        -Profile Private `
        -InterfaceType Wired, Wireless `
        -RemoteAddress $LanSubnet | Out-Null

    New-NetFirewallRule `
        -DisplayName "KI-Setup: Block Open WebUI 3000 (Public & Domain $proto)" `
        -Direction Inbound `
        -Action Block `
        -Protocol $proto `
        -LocalPort 3000 `
        -Profile @('Public', 'Domain') `
        -RemoteAddress Any | Out-Null

    New-NetFirewallRule `
        -DisplayName "KI-Setup: Block Open WebUI 3000 (Non-Home-LAN/VPN $proto)" `
        -Direction Inbound `
        -Action Block `
        -Protocol $proto `
        -LocalPort 3000 `
        -Profile Private `
        -RemoteAddress @('0.0.0.0-126.255.255.255', '128.0.0.0-192.168.0.255', '192.168.2.0-255.255.255.255') | Out-Null
}

Write-Host "[OK] Firewall rules applied (uv-Python & llama-server closed, WSL2 reboot-safe, LAN/Wi-Fi/VPN blocked on 11434, 8188 & 8085)." -ForegroundColor Green
