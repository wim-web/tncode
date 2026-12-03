# Delegate to a linked T3 environment

Use a T3 Code server with **Settings → Labs → Linked environments** enabled.
Use an HTTPS address whose certificate your Mac trusts. Check the server's
`/.well-known/t3/environment` descriptor for its `environmentId`. On that
environment, use `t3_project_list` to find the ID and workspace root of an
existing project you want to grant.

Save `linked-environments.json` in the tncode data folder. The release folder
is `~/.tncode`. Use the corresponding folder for a Dev build or a
`--workspace` override.

```json
[
  {
    "environmentId": "build-box-environment-id",
    "label": "Build box",
    "origin": "https://build-box.example.com",
    "maximumRuntimeMode": "approval-required",
    "projects": [
      {
        "projectId": "project-id-on-build-box",
        "workspaceRoot": "/srv/checkouts/app",
        "repository": "owner/app",
        "allowSharedCheckout": true,
        "worktree": {
          "baseRef": "origin/main",
          "startFromOrigin": true
        }
      }
    ]
  }
]
```

Grant a shared checkout with `allowSharedCheckout`. Grant independent
checkouts with `worktree`. In the example, an independent checkout starts from
the remote project's `origin/main`. Remove `worktree` to allow shared
checkouts only. Set `allowSharedCheckout` to `false` to require a worktree.

The optional `repository` field matches the parent project's `owner/repo` when
the task leaves `projectId` unset. Use an explicit remote `projectId` when more
than one configured checkout matches. tncode checks the project ID and
workspace root on the remote server before launching.

On the remote environment, create a pairing code in **Settings → Sharing &
access**. In a local zsh terminal, pipe the code to the tncode executable.
Substitute the executable path and the configured environment ID. If you use
a custom data folder, pass the same `--workspace` argument you use for tncode.

```zsh
read -rs 'tncode_pairing_code?Pairing code: '
printf '%s\n' "$tncode_pairing_code" |
  /path/to/tncode.app/Contents/MacOS/tncode --pair-environment-from-stdin build-box-environment-id
unset tncode_pairing_code
```

The pairing command saves the grant in your macOS Keychain. The T3 server
enforces its own access ceiling on every call. In tncode, use
`orchestrator_capabilities` with the environment ID to find the provider
instance ID, model, and available runtime modes. Use those values with
`delegate_task`. Handle remote questions and approvals in the linked T3
environment.

Use **Sharing & access** on the remote environment to revoke the grant.
Finish or cancel active tasks before replacing a pairing. Existing tasks
remain bound to the grant that launched them.
