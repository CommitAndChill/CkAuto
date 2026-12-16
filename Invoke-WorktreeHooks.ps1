# Claude Code hook dispatcher for sessions started in a PARENT folder of several
# project checkouts. Setup: Hooks/INSTALL.md, "Sessions started in a parent folder".
#
# Claude Code reads .claude/settings.json only from the folder a session starts in,
# so a session started in the parent never runs the hooks a project wires there
# (Check-UnrealNotRunning / Check-PromiseGatedLookup / Check-ShippedScriptHygiene).
# The parent's .claude/settings.local.json calls this dispatcher instead, once per
# hook script:
#
#   pwsh -NoProfile -File Invoke-WorktreeHooks.ps1 -Script Check-UnrealNotRunning.ps1
#
# For each tool call it works out which folders the call targets
#   Bash       : payload cwd, every `cd`/`pushd` argument, every `git -C` (composed),
#                `--git-dir`/`--work-tree`, and every absolute path token
#   Edit/Write : the edited file's folder
# and walks up from each to the nearest folder whose .claude/settings.json wires
# CkAuto/<Script> and that ships CkAuto/<Script>. It runs that copy with the
# original payload on stdin and CLAUDE_PROJECT_DIR set to that folder. A call
# that targets no such folder exits 0 at once, so repos that wire nothing are
# untouched. Any error fails open (exit 0, no output).
# Over-collecting is free: the dispatched script still makes the decision, and a
# root it does not concern passes. A path held only in a variable is not seen.

param(
    [Parameter(Mandatory)][string]$Script
)

$ErrorActionPreference = 'Stop'

try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { exit 0 }
    if ([int][char]$raw[0] -eq 0xFEFF) { $raw = $raw.Substring(1) }
    $payload = $raw | ConvertFrom-Json

    function ConvertTo-NativePath([string]$Path) {
        $Path = $Path.Trim('"', "'")
        if ($Path -match '^/([a-zA-Z])(/.*)?$') {
            $rest = if ($matches[2]) { $matches[2] } else { '/' }
            return "$($matches[1].ToUpper()):$rest"
        }
        return $Path
    }

    function Resolve-Dir([string]$Path, [string]$Base) {
        if (-not $Path) { return $null }
        $p = ConvertTo-NativePath $Path
        if (-not [System.IO.Path]::IsPathRooted($p)) {
            if (-not $Base) { return $null }
            $p = Join-Path $Base $p
        }
        try { return [System.IO.Path]::GetFullPath($p) } catch { return $null }
    }

    $cwd = if ($payload.cwd) { ConvertTo-NativePath ([string]$payload.cwd) } else { $null }
    $candidates = New-Object System.Collections.Generic.List[string]

    $cmd = [string]$payload.tool_input.command
    $file = [string]$payload.tool_input.file_path
    if (-not $file) { $file = [string]$payload.tool_input.notebook_path }

    if ($cmd) {
        if ($cwd) { $candidates.Add($cwd) }
        $tok = '("[^"]+"|''[^'']+''|[^\s;&|()<>]+)'
        foreach ($m in [regex]::Matches($cmd, '(?:^|[\s;&|(])(?:cd|pushd|Set-Location)\s+' + $tok)) {
            $d = Resolve-Dir $m.Groups[1].Value $cwd
            if ($d) { $candidates.Add($d) }
        }
        foreach ($seg in ($cmd -split '\s*(?:;|&&|\|\||\||\n)\s*')) {
            if ($seg -notmatch '(?:^|[\s(])git\s+(.*)$') { continue }
            $tokens = @($matches[1].Trim() -split '\s+')
            $dir = $cwd
            for ($i = 0; $i -lt $tokens.Count; $i++) {
                $t = $tokens[$i]
                if ($t -eq '-C' -and ($i + 1) -lt $tokens.Count) {
                    $dir = Resolve-Dir $tokens[$i + 1] $dir
                    if ($dir) { $candidates.Add($dir) }
                    $i++; continue
                }
                if ($t -match '^--(?:git-dir|work-tree)=(.+)$') {
                    $d = Resolve-Dir $matches[1] $dir
                    if ($d) { $candidates.Add($d) }
                    continue
                }
                if ($t -in @('--git-dir', '--work-tree') -and ($i + 1) -lt $tokens.Count) {
                    $d = Resolve-Dir $tokens[$i + 1] $dir
                    if ($d) { $candidates.Add($d) }
                    $i++; continue
                }
                if ($t -in @('-c', '--namespace', '--exec-path')) { $i++; continue }
                if ($t -notmatch '^-') { break }
            }
        }
        foreach ($m in [regex]::Matches($cmd, '(?:^|[\s"''=(])((?:[a-zA-Z]:|/[a-zA-Z])[\\/][^\s"'';&|<>()]*)')) {
            $d = Resolve-Dir $m.Groups[1].Value $null
            if ($d) { $candidates.Add($d) }
        }
    } elseif ($file) {
        $f = Resolve-Dir $file $cwd
        if ($f) { $candidates.Add((Split-Path -Parent $f)) }
    }

    if ($candidates.Count -eq 0) { exit 0 }

    $results = New-Object System.Collections.Generic.List[string]
    $needle = "CkAuto/$Script"
    $roots = [ordered]@{}
    $seen = @{}
    foreach ($c in $candidates) {
        $ck = ($c -replace '\\', '/').TrimEnd('/').ToLowerInvariant()
        if ($seen.ContainsKey($ck)) { continue }
        $seen[$ck] = $true
        $dir = $c
        while ($dir) {
            $settings = Join-Path $dir '.claude/settings.json'
            if ((Test-Path -LiteralPath $settings -PathType Leaf) -and
                (Test-Path -LiteralPath (Join-Path $dir $needle) -PathType Leaf) -and
                ([System.IO.File]::ReadAllText($settings).IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)) {
                $roots[($dir -replace '\\', '/').TrimEnd('/').ToLowerInvariant()] = $dir
                break
            }
            $parent = Split-Path -Parent $dir
            if (-not $parent -or $parent -eq $dir) { break }
            $dir = $parent
        }
    }
    foreach ($root in $roots.Values) {
        $env:CLAUDE_PROJECT_DIR = $root
        [Console]::SetIn([System.IO.StringReader]::new($raw))
        try {
            $out = & (Join-Path $root $needle) *>&1 | Out-String
            if (-not [string]::IsNullOrWhiteSpace($out)) { $results.Add($out.Trim()) }
        } catch {
            # one root's failure must not discard another root's decision
        }
    }
    if ($results.Count -eq 0) { exit 0 }

    # Several roots (rare: a command that spans two worktrees): the strictest
    # PreToolUse decision wins; otherwise print every output.
    if ($results.Count -gt 1) {
        $pick = $results | Where-Object { $_ -match '"permissionDecision"\s*:\s*"deny"' } | Select-Object -First 1
        if (-not $pick) { $pick = $results | Where-Object { $_ -match '"permissionDecision"\s*:\s*"ask"' } | Select-Object -First 1 }
        if ($pick) { Write-Output $pick; exit 0 }
    }
    Write-Output ($results -join "`n")
    exit 0
} catch {
    exit 0
}
