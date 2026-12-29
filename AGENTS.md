# Contributor & Agent Workflow (`t3-phone-bridge`)

## Autonomy: Fix Gaps End-to-End
The host-side MCP server (`blood/t3-phone-mcp`), CoreDevice relay (`blood/coredevice-relay`), shortcut importer (`blood/t3-shortcut-import`), gateway (`blood/gateway`), and iOS core (`blood/core`) are written in **Blood v0.0.24** (`blood` on `PATH`).

When you hit a bug, timeout, missing MCP op, or protocol gap, you are encouraged and authorized to fix it via **branch -> PR -> local tests -> self-merge -> atomic install**:

1. Check open PRs first (`gh pr list -R adityuhkapoor/t3-phone-bridge`) to avoid duplicate work.
2. Branch off `origin/main` in a clean branch or worktree.
3. Implement the fix with regression tests and verify locally (`blood check`, `blood test`, and component build scripts under `blood/*`).
4. Open a PR (`gh pr create`), confirm the diff is clean, and self-merge once local verification passes (`gh pr merge --squash --delete-branch`).
5. Atomic-install updated host binaries into `~/.local/bin/` (never overwrite an active binary in place):
   ```sh
   cp <built-bin> ~/.local/bin/<name>.tmp.$$ && mv -f ~/.local/bin/<name>.tmp.$$ ~/.local/bin/<name>
   ```

## Public-Repo OPSEC
This is a **public** repository. Never commit personal names/emails, local filesystem paths, device UDIDs, private tunnel URLs, passkey/auth tokens, or private repository/project names.
