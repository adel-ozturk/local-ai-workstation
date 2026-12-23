#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'

Write-Host "=== KI-Setup Windows-Firewall Haertung (v3.4 - Port 3000 Home-LAN-only, Ollama 11434, ComfyUI 8188 & LlamaServer 8085 WSL2-only reboot-fest, uv-Python gehaertet) ===" -ForegroundColor Cyan

# 1. Uebermaessig offene Query-User-Regeln (Private + Public, Any) fuer Ollama, Docker, uv-Python UND llama-server deaktivieren!
$wideOpenApps = @('ollama.exe', 'Docker Desktop Backend', 'python.exe', 'llama-server.exe')
$openRules = Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object {
    $_.DisplayName -in $wideOpenApps -and $_.Direction -eq 'Inbound' -and $_.Action -eq 'Allow' -and $_.Enabled -eq 'True'
}
foreach ($rule in $openRules) {
    Disable-NetFirewallRule -Name $rule.Name
    Write-Host "[OK] Deaktiviert (Offene Query-User Any-Regel '$($rule.DisplayName)'): $($rule.Name)" -ForegroundColor Yellow
}

# 2. Bestehende KI-Setup Regeln entfernen (fuer saubere Idempotenz)
Get-NetFirewallRule -DisplayName 'KI-Setup:*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule

# 3. Dynamische lokale WSL2/Hyper-V-Subnetze + Standard-WSL2-Ranges (Hyper-V wuerfelt vEthernet nach jedem Neustart in 172.16/12 & 192.168.112/20!)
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
Write-Host "[INFO] Erlaubte Loopback/WSL2-Subnetze: $($wslSubnets -join ', ')" -ForegroundColor DarkCyan

# 4. Docker Desktop Backend: Internen WSL2/Container-Traffic explizit erlauben
$dockerExe = 'C:\Program Files\Docker\Docker\resources\com.docker.backend.exe'
if (Test-Path $dockerExe) {
    New-NetFirewallRule `
        -DisplayName 'KI-Setup: Allow Docker Backend (WSL2 Internal)' `
        -Direction Inbound `
        -Action Allow `
        -Program $dockerExe `
        -Profile Any `
        -RemoteAddress $wslSubnets | Out-Null
    Write-Host "[OK] Erstellt: KI-Setup: Allow Docker Backend (WSL2 Internal)" -ForegroundColor Green
}

# 5. Host-KI-Backends: Ollama (11434), ComfyUI (8188) & LlamaServer (8085) - strikt nur Loopback + WSL2/Docker erlauben
#    Physische Adapter (LAN & WLAN -> blockiert auch 172.16/12 Gast-WLANs!) & VPNs (Tailscale 100.64/10, WireGuard 10/8, LAN 192.168.178/24) blockieren!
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

    Write-Host "[OK] Abgesichert: $($svc.Name) Port $($svc.Port) (WSL2/Docker reboot-fest, LAN, WLAN & Tailscale/VPN blockiert)" -ForegroundColor Green
}

# 6. Open WebUI via Caddy HTTPS & HTTP/3 QUIC (Port 3000 TCP + UDP):
#    Strikt nur physisches Heimnetz 192.168.1.0/24 im Private-Profil (blockiert Tailscale, Public & Domain)
foreach ($proto in @('TCP', 'UDP')) {
    New-NetFirewallRule `
        -DisplayName "KI-Setup: Allow Open WebUI 3000 (Home-LAN Private $proto)" `
        -Direction Inbound `
        -Action Allow `
        -Protocol $proto `
        -LocalPort 3000 `
        -Profile Private `
        -InterfaceType Wired, Wireless `
        -RemoteAddress '192.168.1.0/24' | Out-Null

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

Write-Host "[OK] Firewall-Haertung v3.4 erfolgreich angewendet (uv-Python & llama-server geschlossen, WSL2 reboot-fest, LAN/WLAN/Tailscale auf 11434, 8188 & 8085 blockiert)!" -ForegroundColor Green
