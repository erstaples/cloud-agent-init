# cloud-agent-init

Setup script for Claude Code cloud environments (claude.ai/code). Every
environment runs the same `init.sh` from `main`, so there's nothing to paste
again when it changes.

## Use it in an environment

Environment settings → **Setup script**:

```bash
#!/bin/bash
# rev 1 (bump this to make Claude rebuild the cached environment)
set -euo pipefail
curl -fsSL https://raw.githubusercontent.com/erstaples/cloud-agent-init/main/init.sh -o /tmp/cloud-agent-init.sh
bash /tmp/cloud-agent-init.sh
```

**Network access**: Limited, with **Allow package managers** checked (that
list includes `raw.githubusercontent.com`), plus these **Allowed domains**:

```
tailscale.com
*.tailscale.com
api.linear.app
```

**Environment variables**: see the header of [`init.sh`](init.sh).

## When changes take effect

Claude snapshots the environment after the setup script runs and reuses that
snapshot for new sessions. It reruns the script only when the setup script
text or allowed hosts change, or after about 7 days. So a push to `main`
reaches an environment:

- on its own, within about 7 days, or
- right away, if you bump the `rev` comment in that environment's setup
  script.

## Secrets

This repo is public. Keep secrets in the environment's variables and read
them at session time (as `tailnet-up`, `obsidian` and `linear` do), never in
`init.sh`. Env vars aren't set while the setup script runs.
