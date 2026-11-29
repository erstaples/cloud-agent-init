#!/bin/bash
# Claude Code cloud environment setup script.
# Fetched from main by the bootstrap setup script in README.md. This repo is
# public: no secrets here, only in the environment variables below.
#
# Installs Tailscale (userspace networking, no TUN device needed) plus helpers
# for the services cloud agents may use:
#   obsidian  - Obsidian Local REST API on howl (tailnet, via tailscale serve)
#   git       - git.home over SSH (10.0.0.241:2222, via kube-1 subnet route)
#   linear    - Linear's GraphQL API (api.linear.app, over the public internet)
#
# Nothing is started here: the setup script's output is cached as a
# filesystem snapshot and running processes are not kept, and the environment
# variables aren't set yet when this runs. The helpers join the tailnet lazily
# on first use inside a session.
#
# Network access: "Limited", "Allow package managers" checked (covers
# raw.githubusercontent.com for the bootstrap), and these Allowed domains:
#   tailscale.com
#   *.tailscale.com
#   api.linear.app
#
# Environment variables:
#   TS_AUTHKEY        ephemeral, pre-approved, tagged tag:claude-cloud
#   OBSIDIAN_API_KEY  from the Local REST API plugin settings
#   LINEAR_API_KEY    Linear -> Settings -> Security & access -> Personal API keys
#   GIT_HOME_SSH_KEY  private key of a git.home deploy key, in double quotes

set -uo pipefail

HOMELAB_IP=10.0.0.241

install_tailscale() {
  local arch tarball
  case "$(uname -m)" in
    x86_64)  arch=amd64 ;;
    aarch64) arch=arm64 ;;
    *) echo "unsupported arch $(uname -m)"; return 1 ;;
  esac
  tarball=$(curl -fsSL 'https://pkgs.tailscale.com/stable/?mode=json' |
    python3 -c "import json,sys; print(json.load(sys.stdin)['Tarballs']['$arch'])") || return 1
  curl -fsSL "https://pkgs.tailscale.com/stable/$tarball" | tar -xz -C /tmp || return 1
  install -m 0755 /tmp/"${tarball%.tgz}"/tailscale /tmp/"${tarball%.tgz}"/tailscaled /usr/local/bin/
  rm -rf /tmp/"${tarball%.tgz}"
}

install_tailscale || echo "WARNING: Tailscale install failed; homelab access will be unavailable"

# --- Caddy local CA (signs the homelab's *.home sites) ----------------------
cat > /usr/local/share/ca-certificates/caddy-home-root.crt <<'EOF'
-----BEGIN CERTIFICATE-----
MIIBpDCCAUmgAwIBAgIQXoPai9x4+/ldCpKGn8zzMzAKBggqhkjOPQQDAjAwMS4w
LAYDVQQDEyVDYWRkeSBMb2NhbCBBdXRob3JpdHkgLSAyMDI2IEVDQyBSb290MB4X
DTI2MDYwMTIyNTgzOVoXDTM2MDQwOTIyNTgzOVowMDEuMCwGA1UEAxMlQ2FkZHkg
TG9jYWwgQXV0aG9yaXR5IC0gMjAyNiBFQ0MgUm9vdDBZMBMGByqGSM49AgEGCCqG
SM49AwEHA0IABH//MFTee1hj9udenKu79bAdtTrFvENLGUhaWHa4XDGUbmf02dH8
Y6rCFMGrcij9e0kgWJRn/c6bkVZjbMwWMZSjRTBDMA4GA1UdDwEB/wQEAwIBBjAS
BgNVHRMBAf8ECDAGAQH/AgEBMB0GA1UdDgQWBBSG/I96X6BMKU3RBEJ4LaBS3MIr
wTAKBggqhkjOPQQDAgNJADBGAiEAn7hTJVi8XCJTSyEqrXmNU4VaaDoaMxG9Jcmz
cYFAPHECIQD1ZOf8OP66XuMy/JCw9bXlaUu9AzYYvke0GZSIILqWUQ==
-----END CERTIFICATE-----
EOF
update-ca-certificates >/dev/null 2>&1 || true

# --- SSH to git.home through the tailnet ------------------------------------
mkdir -p /root/.ssh && chmod 700 /root/.ssh
cat >> /root/.ssh/known_hosts <<EOF
[$HOMELAB_IP]:2222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFf4NNiwgRAmiLaYTx2ZIyxLeE5fN7yPmPDgjTIUnTcl
[$HOMELAB_IP]:2222 ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBIPUBqRJzOFJlnwROc89vJG0OkJZdB+3cAPL+UawKs54ScVaBtDVyITTftAN0ye3qq4SHKvfDvyvzOXPzt9LhUM=
EOF
cat >> /root/.ssh/config <<EOF

Host git.home $HOMELAB_IP
  HostName $HOMELAB_IP
  Port 2222
  User git
  IdentityFile ~/.ssh/git_home
  IdentitiesOnly yes
  ProxyCommand sh -c 'tailnet-up 1>&2 && exec tailscale nc %h %p'
EOF
chmod 600 /root/.ssh/config /root/.ssh/known_hosts

# --- tailnet-up: start tailscaled and join the tailnet (idempotent) ---------
cat > /usr/local/bin/tailnet-up <<'EOF'
#!/bin/bash
set -euo pipefail
command -v tailscaled >/dev/null || { echo "tailscale is not installed" >&2; exit 1; }

# Write the git.home deploy key, if one is configured.
if [ -n "${GIT_HOME_SSH_KEY:-}" ] && [ ! -s ~/.ssh/git_home ]; then
  (umask 077; printf '%s\n' "$GIT_HOME_SSH_KEY" > ~/.ssh/git_home)
fi

if tailscale status --json 2>/dev/null | grep -q '"BackendState": "Running"'; then
  exit 0
fi
: "${TS_AUTHKEY:?TS_AUTHKEY is not set in the cloud environment variables}"

if ! pgrep -x tailscaled >/dev/null; then
  mkdir -p /var/run/tailscale
  # Inherits HTTPS_PROXY from the session, so control-plane and DERP traffic
  # go through the cloud sandbox's egress proxy.
  nohup tailscaled \
    --tun=userspace-networking \
    --state=mem: \
    --no-logs-no-support \
    --socks5-server=127.0.0.1:1055 \
    --outbound-http-proxy-listen=127.0.0.1:1056 \
    >/var/log/tailscaled.log 2>&1 &
  for _ in $(seq 1 50); do
    [ -S /var/run/tailscale/tailscaled.sock ] && break
    sleep 0.2
  done
fi

sid=${CLAUDE_CODE_REMOTE_SESSION_ID:-$(hostname)}
sid=$(printf '%s' "${sid: -8}" | tr 'A-Z_' 'a-z-')
# --accept-routes: use kube-1's 10.0.0.0/24 subnet route (off by default on Linux)
tailscale up --auth-key="$TS_AUTHKEY" --hostname="claude-cloud-$sid" \
  --accept-routes --timeout=90s || {
  echo "tailscale up failed; last tailscaled log lines:" >&2
  tail -n 30 /var/log/tailscaled.log >&2
  exit 1
}
EOF
chmod 0755 /usr/local/bin/tailnet-up

# --- obsidian: call the Obsidian Local REST API over the tailnet ------------
cat > /usr/local/bin/obsidian <<'EOF'
#!/bin/bash
# usage: obsidian METHOD /path [extra curl args]
#   obsidian GET /vault/
#   obsidian GET "/vault/Some Folder/Note.md"
#   obsidian POST /search/simple/?query=tailscale
#   obsidian PUT /vault/Inbox/new.md -H 'Content-Type: text/markdown' --data-binary @note.md
set -euo pipefail
method=${1:?usage: obsidian METHOD /path [curl args]}
path=${2:?usage: obsidian METHOD /path [curl args]}
shift 2
tailnet-up >/dev/null
# URL-encode spaces so paths with spaces work without manual escaping.
path=${path// /%20}
exec curl -sS --fail-with-body \
  --proxy socks5h://127.0.0.1:1055 \
  -X "$method" \
  -H "Authorization: Bearer ${OBSIDIAN_API_KEY:?OBSIDIAN_API_KEY is not set in the cloud environment variables}" \
  "${OBSIDIAN_URL:-https://howl.dunker-banfish.ts.net}$path" "$@"
EOF
chmod 0755 /usr/local/bin/obsidian

# --- linear: post a GraphQL query to Linear (no tailnet needed) -------------
rm -f /usr/local/bin/plane
cat > /usr/local/bin/linear <<'EOF'
#!/bin/bash
# usage: linear 'GRAPHQL QUERY' ['VARIABLES JSON']
#   linear '{ viewer { name } }'
#   linear 'query($id:String!){ issue(id:$id){ title } }' '{"id":"COU-12"}'
set -euo pipefail
query=${1:?usage: linear 'GRAPHQL QUERY' ['VARIABLES JSON']}
vars=${2:-}
[ -n "$vars" ] || vars='{}'
body=$(python3 -I -c 'import json,sys; print(json.dumps({"query": sys.argv[1], "variables": json.loads(sys.argv[2])}))' "$query" "$vars")
exec curl -sS --fail-with-body https://api.linear.app/graphql \
  -H "Authorization: ${LINEAR_API_KEY:?LINEAR_API_KEY is not set in the cloud environment variables}" \
  -H 'Content-Type: application/json' --data-binary "$body"
EOF
chmod 0755 /usr/local/bin/linear

# --- Tell Claude about it in every cloud session ----------------------------
mkdir -p /root/.claude
if ! grep -q 'homelab-access' /root/.claude/CLAUDE.md 2>/dev/null; then
  cat >> /root/.claude/CLAUDE.md <<'EOF'

<!-- homelab-access -->
# Homelab access (over Tailscale)

These commands join Eric's tailnet on first use. If one fails, run
`tailnet-up` to see the Tailscale error.

## Obsidian vault: `obsidian METHOD /path`

- `obsidian GET /vault/` lists the vault root; `obsidian GET /vault/<dir>/` lists a folder
- `obsidian GET "/vault/<path>.md"` reads a note
- `obsidian POST "/search/simple/?query=<terms>"` full-text search
- `obsidian PUT "/vault/<path>.md" -H 'Content-Type: text/markdown' --data-binary @file.md` creates or replaces a note
- `obsidian POST "/vault/<path>.md" -H 'Content-Type: text/markdown' --data-binary @file.md` appends

Ask before deleting or overwriting existing notes.

## git.home (self-hosted git)

Run `tailnet-up` once, then use plain git with SSH remotes such as
`ssh://git@10.0.0.241:2222/erstaples/<repo>.git`. SSH is preconfigured to
tunnel through Tailscale with a deploy key. git.home has no PRs through the
claude.ai UI; push a branch and tell Eric.

# Linear (project management): `linear 'QUERY' ['VARIABLES']`

Eric tracks project work in Linear only, not Plane or GitHub issues. Couchy's
work items are in the Couchy team (key `COU`, items like `COU-12`). `linear`
posts a GraphQL query to api.linear.app with `$LINEAR_API_KEY`; it needs no
tailnet.

- `linear '{ teams { nodes { id key name } } }'` lists teams
- `linear 'query($id:String!){ issue(id:$id){ identifier title description state { name } } }' '{"id":"COU-12"}'` reads one
- `linear 'query($t:String!){ searchIssues(term:$t, first:10){ nodes { identifier title state { name } } } }' '{"t":"<terms>"}'` searches
- `linear 'mutation($i:IssueCreateInput!){ issueCreate(input:$i){ issue { identifier url } } }' '{"i":{"teamId":"...","title":"...","description":"<markdown>"}}'` creates one
- `issueUpdate(id:, input:)` updates one; a team's `states`, `labels` and `members` hang off `team(id:)`

Ask before deleting or archiving work items.
EOF
fi

exit 0
