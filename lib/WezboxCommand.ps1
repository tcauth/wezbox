# Keep exec argv out of PowerShell's named-parameter binder.
# A pre-existing alias named exec remains reachable with: wezbox -Name exec.
$execProfile = Join-Path (Split-Path $PSScriptRoot -Parent) 'profiles/exec/profile.json'
if ($args.Count -gt 0 -and $args[0] -eq 'exec' -and -not ($args.Count -eq 1 -and (Test-Path -LiteralPath $execProfile))) {
    $execArguments = @($args | Select-Object -Skip 1)
    & "$PSScriptRoot/Exec.ps1" @execArguments
    exit $LASTEXITCODE
}
# Array splatting treats '-Name' as positional data. Rebind recognized legacy
# parameters explicitly, leaving GNU flags for the existing launcher's parser.
$target = Get-Command "$PSScriptRoot/Invoke-Wezbox.ps1"
$bound = @{}
$remaining = [Collections.Generic.List[string]]::new()
for ($i = 0; $i -lt $args.Count; $i++) {
    $argument = [string]$args[$i]
    $parameter = if ($argument -match '^-(\w+)$' -and $target.Parameters.ContainsKey($Matches[1])) { $Matches[1] } else { $null }
    if (-not $parameter) { $remaining.Add($argument); continue }
    if ($bound.ContainsKey($parameter)) { throw "Duplicate Wezbox parameter: $argument" }
    if ($target.Parameters[$parameter].ParameterType -eq [Management.Automation.SwitchParameter]) { $bound[$parameter] = $true }
    else {
        if (++$i -ge $args.Count) { throw "Missing value for $argument" }
        $bound[$parameter] = $args[$i]
    }
}
& "$PSScriptRoot/Invoke-Wezbox.ps1" @bound @remaining
