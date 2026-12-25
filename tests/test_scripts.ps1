# Cross-platform PowerShell unit & syntax tests (runs on Windows PowerShell 5.1 and pwsh 7+).
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$failures = New-Object System.Collections.Generic.List[string]

function Assert-True([bool]$Cond, [string]$Message) {
    if (-not $Cond) {
        $failures.Add($Message)
        Write-Host "[FAIL] $Message" -ForegroundColor Red
    }
    else {
        Write-Host "[OK]   $Message" -ForegroundColor Green
    }
}

# 1. Syntax-check every .ps1 and .psm1 under scripts/ and llama-server/
$psFiles = @()
foreach ($sub in @("scripts", "llama-server")) {
    $dir = Join-Path $repoRoot $sub
    if (Test-Path -LiteralPath $dir) {
        $psFiles += Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Extension -in @(".ps1", ".psm1") }
    }
}
Assert-True ($psFiles.Count -ge 4) "Found at least 4 PowerShell scripts to parse ($($psFiles.Count) found)"
foreach ($f in $psFiles) {
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$parseErrors)
    Assert-True ($parseErrors.Count -eq 0) "AST parse clean: $($f.Name)"
}

# 2. Unit-test scripts/Common.psm1
$commonPath = Join-Path $repoRoot "scripts\Common.psm1"
Import-Module $commonPath -Force

$resolvedFromScripts = Resolve-AiStackRoot -ScriptDir (Join-Path $repoRoot "scripts")
Assert-True ($resolvedFromScripts -eq $repoRoot) "Resolve-AiStackRoot from scripts/ resolves repo root"

$tmpEnv = Join-Path ([System.IO.Path]::GetTempPath()) ("ai_stack_test_" + [guid]::NewGuid().ToString("N") + ".env")
try {
    @(
        "# comment line",
        "WEBUI_SECRET_KEY=abc123 # trailing inline comment",
        'JUPYTER_TOKEN="quoted#value" # comment after quote',
        "LLAMA_SERVER_API_KEY='single_quoted'"
    ) | Set-Content -LiteralPath $tmpEnv -Encoding UTF8

    $parsed = Read-DotEnvFile -EnvPath $tmpEnv
    Assert-True ($parsed["WEBUI_SECRET_KEY"] -eq "abc123") "Read-DotEnvFile strips unquoted inline comments"
    Assert-True ($parsed["JUPYTER_TOKEN"] -eq "quoted#value") "Read-DotEnvFile preserves # inside double quotes"
    Assert-True ($parsed["LLAMA_SERVER_API_KEY"] -eq "single_quoted") "Read-DotEnvFile strips matching single quotes"

    $okMap = Assert-RequiredSecrets -EnvMap $parsed -Keys @("WEBUI_SECRET_KEY", "JUPYTER_TOKEN", "LLAMA_SERVER_API_KEY") -EnvPath $tmpEnv
    Assert-True ($okMap.Count -eq 3) "Assert-RequiredSecrets accepts valid secrets"

    $rejected = $false
    try {
        [void](Assert-RequiredSecrets -EnvMap @{ "JUPYTER_TOKEN" = "REPLACE_WITH_RANDOM_HEX" } -Keys @("JUPYTER_TOKEN") -EnvPath $tmpEnv)
    }
    catch {
        $rejected = $true
    }
    Assert-True $rejected "Assert-RequiredSecrets rejects REPLACE_WITH_ placeholder"

    [System.Environment]::SetEnvironmentVariable("AI_TEST_SECRET_A", "orig-a", "Process")
    [System.Environment]::SetEnvironmentVariable("AI_TEST_SECRET_B", "orig-b", "Process")
    $insideA = $null
    $insideB = $null
    Invoke-WithScopedEnv -SetEnv @{ "AI_TEST_SECRET_A" = "scoped-a" } -RemoveEnv @("AI_TEST_SECRET_B") -ScriptBlock {
        $script:insideA = [System.Environment]::GetEnvironmentVariable("AI_TEST_SECRET_A", "Process")
        $script:insideB = [System.Environment]::GetEnvironmentVariable("AI_TEST_SECRET_B", "Process")
    }
    Assert-True ($insideA -eq "scoped-a") "Invoke-WithScopedEnv sets scoped variable inside block"
    Assert-True ([string]::IsNullOrEmpty($insideB)) "Invoke-WithScopedEnv clears excluded variable inside block"
    Assert-True ([System.Environment]::GetEnvironmentVariable("AI_TEST_SECRET_A", "Process") -eq "orig-a") "Invoke-WithScopedEnv restores set variable after block"
    Assert-True ([System.Environment]::GetEnvironmentVariable("AI_TEST_SECRET_B", "Process") -eq "orig-b") "Invoke-WithScopedEnv restores cleared variable after block"
    [System.Environment]::SetEnvironmentVariable("AI_TEST_SECRET_A", $null, "Process")
    [System.Environment]::SetEnvironmentVariable("AI_TEST_SECRET_B", $null, "Process")
}
finally {
    Remove-Item -LiteralPath $tmpEnv -Force -ErrorAction SilentlyContinue
}

# 3. Unit-test CIDR inverter from scripts/harden_firewall.ps1 via AST extraction
$fwPath = Join-Path $repoRoot "scripts\harden_firewall.ps1"
if (Test-Path -LiteralPath $fwPath) {
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($fwPath, [ref]$tokens, [ref]$parseErrors)
    $fnAsts = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
    foreach ($fn in $fnAsts) {
        if ($fn.Name -in @("ConvertTo-UInt32", "ConvertFrom-UInt32", "Get-InverseIpv4Ranges")) {
            Invoke-Expression $fn.Extent.Text
        }
    }
    $inv = @(Get-InverseIpv4Ranges @("192.168.1.0/24"))
    Assert-True ($inv.Count -eq 3) "Get-InverseIpv4Ranges excludes 127.0.0.0/8 and 192.168.1.0/24 (3 ranges)"
    Assert-True ($inv[0] -eq "0.0.0.0-126.255.255.255") "Get-InverseIpv4Ranges lower bound accurate"
    Assert-True ($inv[1] -eq "128.0.0.0-192.168.0.255") "Get-InverseIpv4Ranges middle range accurate"
    Assert-True ($inv[2] -eq "192.168.2.0-255.255.255.255") "Get-InverseIpv4Ranges upper bound accurate"
}

if ($failures.Count -gt 0) {
    Write-Host "`nPowerShell tests FAILED ($($failures.Count) failure(s))." -ForegroundColor Red
    exit 1
}
Write-Host "`nAll PowerShell tests passed." -ForegroundColor Cyan
exit 0
