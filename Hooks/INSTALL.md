# Installing the "block git ops while UnrealEditor is open" hook

This guard intercepts file-mutating git commands (`checkout`, `switch`, `rebase`,
`merge`, `reset`, `pull`, `clean`, `restore`, `cherry-pick`, `revert`,
`stash pop/apply`) issued by Claude Code when the project's UnrealEditor is open
and the operation would touch engine-locked paths (`.uasset`/`.umap`/`Content/`/
`Binaries/`/`Saved/`/`Intermediate/`/`DerivedDataCache/`/`Plugins/*/{Content,Binaries,Intermediate}/`).

The script (`Check-UnrealNotRunning.ps1`) lives in this submodule (`CkAuto/`) and
is project-agnostic. To install in a new UE project, do these two steps once.

## 1. Add the PreToolUse hook to `.claude/settings.json`

Inside the project's `.claude/settings.json`, add a `PreToolUse` block alongside
any existing hook entries:

```json
"PreToolUse": [
  {
    "matcher": "Bash",
    "hooks": [
      {
        "type": "command",
        "command": "pwsh -NoProfile -ExecutionPolicy Bypass -File \"${CLAUDE_PROJECT_DIR}/CkAuto/Check-UnrealNotRunning.ps1\"",
        "timeout": 5
      }
    ]
  }
]
```

`${CLAUDE_PROJECT_DIR}` resolves to the project root, and `CkAuto/` is the
submodule path — so this works unchanged across projects.

## 2. Document the guard in the project's `CLAUDE.md`

Append this section so anyone reading the project guide knows what the guard
does and how to override it:

```markdown
## Hooks / safety guards

`.claude/settings.json` registers a `PreToolUse` hook (`CkAuto/Check-UnrealNotRunning.ps1`) that intercepts file-mutating git commands (`checkout`, `switch`, `rebase`, `merge`, `reset`, `pull`, `clean`, `restore`, `cherry-pick`, `revert`, `stash pop/apply`). Behaviour:

- **Editor closed for this project** → silent pass.
- **Editor open, op only touches source/config** → soft-warn prompt (`permissionDecision: "ask"`); user confirms or declines.
- **Editor open, op touches engine-locked paths** (`.uasset`/`.umap`/`Content/`/`Binaries/`/`Saved/`/`Intermediate/`/`DerivedDataCache/`/`Plugins/*/{Content,Binaries,Intermediate}/`) → hard block (`permissionDecision: "deny"`), enforced even in `--dangerously-skip-permissions` mode.

Detection is per-project: probes `Saved/Logs/*.log` for an exclusive write lock (UE holds the active log exclusively while running). Other UE instances open for unrelated projects do not trip the guard, and renamed editor binaries don't matter (no process-name scan).

Submodule-aware: the op's directory is resolved from the shell's cwd (the hook payload's `cwd`), then a leading `cd <path> &&`, then any `git -C <path>` options (repeatable, composed like `cd`s). Git Bash drive paths (`/d/Repos/...`) are accepted. The script resolves the effective repo root via `git rev-parse --show-toplevel`, enumerates against that repo, and prefixes the resulting paths with the submodule's offset under the project root before classification. A repo outside the project root passes silently (it can't touch this editor's files); a directory that can't be resolved to a repo is denied rather than guessed.

**Limitation — submodule-rooted sessions:** the hook is wired through `<project>/.claude/settings.json`, which Claude Code only loads when the session's project root *is* the project. If you launch Claude Code from inside a submodule, our hook is not active. Workarounds: (a) launch Claude Code from the project root for any session that may do git ops, or (b) add a personal `~/.claude/settings.json` invoking a copy of the script kept somewhere stable outside the repo — note this only protects you, not teammates. Sessions started in a folder *above* the project (one that holds several checkouts) can use the dispatcher in `CkAuto/Hooks/INSTALL.md`, "Sessions started in a parent folder".

Override for the deny tier: `SKIP_UNREAL_GUARD=1`. Use only when you know the affected assets aren't loaded in the editor — the natural recovery is to close the editor and retry.
```

## Sessions started in a parent folder

Claude Code reads `.claude/settings.json` only from the folder a session starts
in. If you start Claude Code in a folder that holds several checkouts (to work
across worktrees), none of the projects' hooks run. `CkAuto/Invoke-WorktreeHooks.ps1`
fixes that: wire it in the parent folder's `.claude/settings.local.json`
(personal, not committed anywhere), one handler per hook script and `if` filter.
Besides the editor guard above, the template wires the two advisory edit checks
a project may also ship: `Check-PromiseGatedLookup.ps1` (`.as` edits) and
`Check-ShippedScriptHygiene.ps1` (`.as`/`.py` under `Script/`).

For every tool call it works out which folders the call targets (Bash: the
shell's cwd, every `cd`/`pushd` argument, `git -C`, `--git-dir`/`--work-tree`,
every absolute path; Edit/Write: the file's folder), walks up from each to the
nearest checkout whose `.claude/settings.json` wires `CkAuto/<Script>`, and runs
*that checkout's own copy* of the script. A checkout runs only the scripts its
own `settings.json` wires, a call that targets no such checkout passes at once,
and any error in the dispatcher passes (fails open). A path held only in a shell
variable is not seen.

Template for `<parent>/.claude/settings.local.json`. Replace `<STABLE>` with the
path of **one stable checkout** whose `CkAuto` has this script — one you never
delete, and never switch to a branch whose CkAuto predates it. Every hook call
goes through that copy; if it goes missing, the hooks stop running for every
checkout under the parent. Use forward slashes.

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          { "type": "command", "timeout": 10, "command": "pwsh -NoProfile -ExecutionPolicy Bypass -File \"<STABLE>/CkAuto/Invoke-WorktreeHooks.ps1\" -Script Check-UnrealNotRunning.ps1" }
        ]
      }
    ],
    "PostToolUse": [
      {
        "matcher": "Edit|Write",
        "hooks": [
          { "type": "command", "timeout": 10, "if": "Edit(*.as)",  "command": "pwsh -NoProfile -ExecutionPolicy Bypass -File \"<STABLE>/CkAuto/Invoke-WorktreeHooks.ps1\" -Script Check-PromiseGatedLookup.ps1" },
          { "type": "command", "timeout": 10, "if": "Write(*.as)", "command": "pwsh -NoProfile -ExecutionPolicy Bypass -File \"<STABLE>/CkAuto/Invoke-WorktreeHooks.ps1\" -Script Check-PromiseGatedLookup.ps1" },
          { "type": "command", "timeout": 10, "if": "Edit(*.as)",  "command": "pwsh -NoProfile -ExecutionPolicy Bypass -File \"<STABLE>/CkAuto/Invoke-WorktreeHooks.ps1\" -Script Check-ShippedScriptHygiene.ps1" },
          { "type": "command", "timeout": 10, "if": "Write(*.as)", "command": "pwsh -NoProfile -ExecutionPolicy Bypass -File \"<STABLE>/CkAuto/Invoke-WorktreeHooks.ps1\" -Script Check-ShippedScriptHygiene.ps1" },
          { "type": "command", "timeout": 10, "if": "Edit(*.py)",  "command": "pwsh -NoProfile -ExecutionPolicy Bypass -File \"<STABLE>/CkAuto/Invoke-WorktreeHooks.ps1\" -Script Check-ShippedScriptHygiene.ps1" },
          { "type": "command", "timeout": 10, "if": "Write(*.py)", "command": "pwsh -NoProfile -ExecutionPolicy Bypass -File \"<STABLE>/CkAuto/Invoke-WorktreeHooks.ps1\" -Script Check-ShippedScriptHygiene.ps1" }
        ]
      }
    ]
  }
}
```

The Bash handler stays unfiltered: the guard has to see every command to find
the git ones. The `if` filters keep the advisory edit checks off files they
never look at. If the parent's `settings.local.json` already exists, merge the
`hooks` block into it. Needs PowerShell 7 (`pwsh`; see `Setup-PowerShell7.ps1`);
each call pays one `pwsh` start-up.

Claude Code v2.1.168 picks the new hooks up mid-session; on an older version,
or if nothing runs, start a new session in the parent folder. `/hooks` lists
the entries it loaded.

## Updating the script

The script lives at `CkAuto/Check-UnrealNotRunning.ps1` in this submodule. To
ship a fix or improvement to all projects:

1. Edit and commit inside the `CkAuto` submodule.
2. Push to `origin/dev` (the CkAuto repo).
3. In each consuming project, `git submodule update --remote CkAuto` (or
   equivalent) to pick up the new commit, then commit the bumped pointer.

## Override env var

Set `SKIP_UNREAL_GUARD=1` in the shell to short-circuit the guard for the
current session. Intended only for the rare case where you know the affected
assets aren't actually loaded in the editor — the natural recovery is to close
the editor.
