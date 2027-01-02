function Test-BackendFirewallRules {
    param(
        [scriptblock]$CheckRulesScriptBlock = $null
    )
    if ($null -ne $CheckRulesScriptBlock) {
        return [bool](& $CheckRulesScriptBlock)
    }
    $rules = @(Get-NetFirewallRule -DisplayName 'AI-Stack:*' -ErrorAction SilentlyContinue | Where-Object {
        $_.Direction -eq 'Inbound' -and $_.Action -eq 'Block' -and $_.Enabled -eq 'True'
    })
    if ($rules.Count -eq 0) {
        return $false
    }
    foreach ($port in @('11434', '8188', '8085')) {
        $matched = $false
        foreach ($r in $rules) {
            if ($r.DisplayName -like "*$port*") {
                $matched = $true
                break
            }
            $pf = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $r -ErrorAction SilentlyContinue
            if ($pf -and ($pf.LocalPort -contains $port)) {
                $matched = $true
                break
            }
        }
        if (-not $matched) {
            return $false
        }
    }
    return $true
}

function Get-FirewallExePatterns {
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallRoot
    )
    $cleanRoot = $InstallRoot.TrimEnd('\', '/')
    return @(
        '*ollama*.exe',
        "$cleanRoot\*"
    )
}

function Invoke-FirewallRuleSync {
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallRoot,

        [Parameter(Mandatory = $true)]
        [array]$RuleSpecs,

        [Parameter(Mandatory = $true)]
        [scriptblock]$GetRulesFn,

        [Parameter(Mandatory = $true)]
        [scriptblock]$GetAppFilterFn,

        [Parameter(Mandatory = $true)]
        [scriptblock]$DisableRuleFn,

        [Parameter(Mandatory = $true)]
        [scriptblock]$NewRuleFn,

        [Parameter(Mandatory = $true)]
        [scriptblock]$RemoveRuleFn,

        [string]$DisabledRecordPath = ""
    )
    $patterns = @(Get-FirewallExePatterns -InstallRoot $InstallRoot)
    if ([string]::IsNullOrWhiteSpace($DisabledRecordPath)) {
        $DisabledRecordPath = Join-Path $InstallRoot "state\disabled-firewall-rules.json"
    }

    # 1. Create ALL new rules first; roll back only newly created rules if any fails.
    # Legacy KI-Setup:* cleanup for early installs.
    $oldRules = @(& $GetRulesFn | Where-Object {
        $_.DisplayName -like 'AI-Stack:*' -or $_.DisplayName -like 'KI-Setup:*'
    })
    $createdNames = New-Object System.Collections.Generic.List[string]
    try {
        foreach ($spec in $RuleSpecs) {
            $created = & $NewRuleFn $spec
            if ($created -and $created.Name) {
                $createdNames.Add([string]$created.Name)
            }
        }
    } catch {
        foreach ($cn in $createdNames) {
            try { & $RemoveRuleFn $cn } catch {}
        }
        throw "Failed to create firewall rule ($($_.Exception.Message)); rolled back $($createdNames.Count) new rule(s) and preserved existing rules."
    }

    # 2. Only AFTER all new rules succeed, remove old AI-Stack:* / legacy KI-Setup:* rules.
    foreach ($old in $oldRules) {
        if ($old -and $old.Name -and ($createdNames -notcontains [string]$old.Name)) {
            & $RemoveRuleFn ([string]$old.Name)
        }
    }

    # 3. Disable overly broad existing Allow rules ONLY for Ollama and executables inside this install root.
    $recordedDisabled = New-Object System.Collections.Generic.List[object]
    $seenRuleNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    if (Test-Path -LiteralPath $DisabledRecordPath) {
        try {
            $prevRecs = Get-Content -LiteralPath $DisabledRecordPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($r in @($prevRecs.rules)) {
                if ($r -and $r.name -and $seenRuleNames.Add([string]$r.name)) {
                    $recordedDisabled.Add($r)
                }
            }
        } catch {}
    }

    $openAllowRules = @(& $GetRulesFn | Where-Object {
        $_.Direction -eq 'Inbound' -and $_.Action -eq 'Allow' -and [string]$_.Enabled -eq 'True' -and
        $_.DisplayName -notlike 'AI-Stack:*' -and $_.DisplayName -notlike 'KI-Setup:*'
    })
    foreach ($rule in $openAllowRules) {
        $prog = [string](& $GetAppFilterFn $rule)
        if ($prog -and ($patterns | Where-Object { $prog -like $_ })) {
            & $DisableRuleFn ([string]$rule.Name)
            if ($seenRuleNames.Add([string]$rule.Name)) {
                $recordedDisabled.Add([ordered]@{
                    name         = [string]$rule.Name
                    display_name = [string]$rule.DisplayName
                    program      = $prog
                    disabled_at  = (Get-Date -Format "o")
                })
            }
        }
    }
    if ($recordedDisabled.Count -gt 0) {
        $recObj = [ordered]@{
            schema_version = 1
            updated_at     = (Get-Date -Format "o")
            rules          = $recordedDisabled.ToArray()
        }
        Write-Utf8NoBomLf -Path $DisabledRecordPath -Content (($recObj | ConvertTo-Json -Depth 5) + "`n")
    }
    return @{
        CreatedCount = $createdNames.Count
        RemovedOld   = $oldRules.Count
        DisabledAll  = $recordedDisabled.Count
    }
}
