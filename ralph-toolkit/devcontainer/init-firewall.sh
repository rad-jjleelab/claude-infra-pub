#!/bin/bash
set -euo pipefail  # Exit on error, undefined vars, and pipeline failures
IFS=$'\n\t'       # Stricter word splitting

# 1. Extract Docker DNS info BEFORE any flushing
DOCKER_DNS_RULES=$(iptables-save -t nat | grep "127\.0\.0\.11" || true)

# Flush existing rules and delete existing ipsets
iptables -F
iptables -X
iptables -t nat -F
iptables -t nat -X
iptables -t mangle -F
iptables -t mangle -X
ipset destroy allowed-domains 2>/dev/null || true

# Reset default policies to ACCEPT. `iptables -F` flushes rules but leaves
# policies intact; a previous run of this script set `-P OUTPUT DROP` at
# the bottom, so a re-invocation would start with OUTPUT dropping every
# packet — including the curl to api.github.com below — before the new
# ACCEPT rules can match. Idempotency: fresh-container runs see policies
# already at ACCEPT (no-op); re-runs restore the permissive baseline
# before this script rebuilds its DROP policies at the end.
iptables -P INPUT ACCEPT
iptables -P OUTPUT ACCEPT
iptables -P FORWARD ACCEPT

# 2. Selectively restore ONLY internal Docker DNS resolution
if [ -n "$DOCKER_DNS_RULES" ]; then
    echo "Restoring Docker DNS rules..."
    iptables -t nat -N DOCKER_OUTPUT 2>/dev/null || true
    iptables -t nat -N DOCKER_POSTROUTING 2>/dev/null || true
    echo "$DOCKER_DNS_RULES" | xargs -L 1 iptables -t nat
else
    echo "No Docker DNS rules to restore"
fi

# First allow DNS and localhost before any restrictions
# Allow outbound DNS
iptables -A OUTPUT -p udp --dport 53 -j ACCEPT
# Allow inbound DNS responses
iptables -A INPUT -p udp --sport 53 -j ACCEPT
# Allow localhost
iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT

# Create ipset with CIDR support
ipset create allowed-domains hash:net

# Fetch GitHub meta information and aggregate + add their IP ranges.
# --connect-timeout / --max-time: fail fast if outbound is broken rather
# than hanging indefinitely. Pre-2026-04 the bare `curl -s` could hang
# forever if a policy-reset bug left OUTPUT in DROP — the defensive
# timeout means we surface the failure immediately.
echo "Fetching GitHub IP ranges..."
gh_ranges=$(curl -s --connect-timeout 10 --max-time 30 https://api.github.com/meta)
if [ -z "$gh_ranges" ]; then
    echo "ERROR: Failed to fetch GitHub IP ranges"
    exit 1
fi

if ! echo "$gh_ranges" | jq -e '.web and .api and .git' >/dev/null; then
    echo "ERROR: GitHub API response missing required fields"
    exit 1
fi

echo "Processing GitHub IPs..."
while read -r cidr; do
    if [[ ! "$cidr" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/[0-9]{1,2}$ ]]; then
        echo "ERROR: Invalid CIDR range from GitHub meta: $cidr"
        exit 1
    fi
    echo "Adding GitHub range $cidr"
    ipset -! add allowed-domains "$cidr"
done < <(echo "$gh_ranges" | jq -r '(.web + .api + .git)[]' | aggregate -q)

# Resolve and add other allowed domains.
#
# Domains are grouped by function:
#   - Anthropic services (API, auth, telemetry)
#   - Claude Code native installer & auto-update (GCS, downloads CDN)
#   - Package registries (npm, PyPI, Conda)
#   - VS Code marketplace & extensions
#
for domain in \
    "api.anthropic.com" \
    "claude.ai" \
    "platform.claude.com" \
    "code.claude.com" \
    "statsig.anthropic.com" \
    "statsig.com" \
    "sentry.io" \
    "storage.googleapis.com" \
    "downloads.claude.ai" \
    "registry.npmjs.org" \
    "pypi.org" \
    "files.pythonhosted.org" \
    "conda.anaconda.org" \
    "repo.anaconda.com" \
    "marketplace.visualstudio.com" \
    "vscode.blob.core.windows.net" \
    "update.code.visualstudio.com"; do
    echo "Resolving $domain..."
    ips=$(dig +noall +answer A "$domain" | awk '$4 == "A" {print $5}')
    if [ -z "$ips" ]; then
        echo "WARNING: Failed to resolve $domain (may be CNAME-only or temporarily unavailable)"
        # Downgrade from hard failure: some domains (e.g. downloads.claude.ai)
        # may not have A records at build time if behind a CDN.
        continue
    fi

    while read -r ip; do
        if [[ ! "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
            echo "ERROR: Invalid IP from DNS for $domain: $ip"
            exit 1
        fi
        echo "Adding $ip for $domain"
        ipset -! add allowed-domains "$ip"
    done < <(echo "$ips")
done

# Google Cloud Storage uses many IPs behind their CDN.  Resolve the
# full _cloud-netblocks TXT chain to cover storage.googleapis.com
# comprehensively.  This is critical for the native installer and
# auto-update, which download binaries from GCS.
echo "Fetching Google Cloud netblocks for storage.googleapis.com..."
for goog_block in $(dig +short TXT _cloud-netblocks.googleusercontent.com | tr '"' '\n' | grep -oE 'include:[^ ]+' | cut -d: -f2); do
    for cidr in $(dig +short TXT "$goog_block" | tr '"' '\n' | grep -oE 'ip4:[^ ]+' | cut -d: -f2); do
        if [[ "$cidr" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/[0-9]{1,2}$ ]]; then
            ipset -! add allowed-domains "$cidr"
        fi
    done
done
echo "Google Cloud netblocks added."

# Get host IP from default route
HOST_IP=$(ip route | grep default | cut -d" " -f3)
if [ -z "$HOST_IP" ]; then
    echo "ERROR: Failed to detect host IP"
    exit 1
fi

HOST_NETWORK=$(echo "$HOST_IP" | sed "s/\.[0-9]*$/.0\/24/")
echo "Host network detected as: $HOST_NETWORK"

# Set up remaining iptables rules
iptables -A INPUT -s "$HOST_NETWORK" -j ACCEPT
iptables -A OUTPUT -d "$HOST_NETWORK" -j ACCEPT

# Set default policies to DROP first
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP

# First allow established connections for already approved traffic
iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT

# Then allow only specific outbound traffic to allowed domains
iptables -A OUTPUT -m set --match-set allowed-domains dst -j ACCEPT

# Explicitly REJECT all other outbound traffic for immediate feedback
iptables -A OUTPUT -j REJECT --reject-with icmp-admin-prohibited

# --- Neutralize VS Code SSH agent forwarding ---
# VS Code injects SSH_AUTH_SOCK after containerEnv, so we must kill it here.
echo "Neutralizing SSH agent forwarding..."

# Remove the forwarded socket file
if [ -n "${SSH_AUTH_SOCK:-}" ]; then
    rm -f "$SSH_AUTH_SOCK"
    echo "Removed forwarded socket: $SSH_AUTH_SOCK"
fi
# Also find any VS Code-injected sockets
find /tmp -maxdepth 2 -name 'agent.*' -o -name 'ssh-*' 2>/dev/null | while read -r sock; do
    rm -f "$sock"
    echo "Removed socket: $sock"
done

# Kill any ssh-agent processes owned by node
pkill -u node ssh-agent 2>/dev/null && echo "Killed ssh-agent processes" || echo "No ssh-agent processes found"

# Write /etc/profile.d script (bash login shells)
cat > /etc/profile.d/no-ssh-agent.sh <<'PROFILE_EOF'
unset SSH_AUTH_SOCK
export GIT_SSH_COMMAND=/bin/false
PROFILE_EOF
chmod 644 /etc/profile.d/no-ssh-agent.sh
echo "Installed /etc/profile.d/no-ssh-agent.sh"

# Append to /etc/zsh/zshenv (zsh reads this for all shell types)
mkdir -p /etc/zsh
cat >> /etc/zsh/zshenv <<'ZSH_EOF'
# Block SSH agent forwarding in devcontainer sandbox
unset SSH_AUTH_SOCK
export GIT_SSH_COMMAND=/bin/false
ZSH_EOF
echo "Appended SSH neutralization to /etc/zsh/zshenv"

echo "Firewall configuration complete"
echo "Verifying firewall rules..."
if curl --connect-timeout 5 https://example.com >/dev/null 2>&1; then
    echo "ERROR: Firewall verification failed - was able to reach https://example.com"
    exit 1
else
    echo "Firewall verification passed - unable to reach https://example.com as expected"
fi

# Verify GitHub API access
if ! curl --connect-timeout 5 https://api.github.com/zen >/dev/null 2>&1; then
    echo "ERROR: Firewall verification failed - unable to reach https://api.github.com"
    exit 1
else
    echo "Firewall verification passed - able to reach https://api.github.com as expected"
fi

# Verify Anthropic API access (needed for Claude Code runtime)
if ! curl --connect-timeout 5 -o /dev/null -s -w "%{http_code}" https://api.anthropic.com | grep -qE "^[2-4]"; then
    echo "WARNING: Could not verify https://api.anthropic.com (may still work at runtime)"
else
    echo "Firewall verification passed - able to reach https://api.anthropic.com as expected"
fi

# Verify SSH to non-GitHub hosts is blocked
# Any reachable ssh host outside the allowlist; override with BLOCKED_SSH_TEST_HOST.
BLOCKED_HOST="${BLOCKED_SSH_TEST_HOST:-gitlab.com}"
if ssh -o ConnectTimeout=3 -o BatchMode=yes "git@${BLOCKED_HOST}" true 2>/dev/null; then
    echo "ERROR: Firewall verification failed - SSH to ${BLOCKED_HOST} should be blocked"
    exit 1
else
    echo "Firewall verification passed - SSH to ${BLOCKED_HOST} blocked as expected"
fi

# Verify SSH agent is not available (hard fail — keys must not be accessible)
if ssh-add -l 2>/dev/null; then
    echo "ERROR: SSH agent still has keys loaded — sandbox is not secure"
    exit 1
else
    echo "SSH agent verification passed - no keys available"
fi

# ── L5b: Verify no git credentials are accessible ────────────────────────────
# Defense-in-depth behind the layer-3 firewall. The firewall allows egress
# to github.com IPs (required for `git clone`, api.github.com, and the GCS
# auto-update path for Claude Code). Without git credentials, an HTTPS
# `git push` to github.com still fails at auth. L5a (hooks/pre-push)
# blocks the push at the git layer; L5b assures that even if L5a is
# bypassed with --no-verify, the push cannot authenticate.
#
# This script runs under sudo (see devcontainer.json postStartCommand),
# which resets $HOME to /root and scrubs env vars. The checks below must
# target the INVOKING user's home (node) and config files, not root's.
# Resolve via SUDO_USER; fall back to $USER for non-sudo calls.
_invoking_user="${SUDO_USER:-${USER:-}}"
if [ -z "$_invoking_user" ]; then
    echo "ERROR: cannot resolve invoking user (SUDO_USER and USER both unset)." >&2
    exit 1
fi
_invoking_home="$(getent passwd "$_invoking_user" 2>/dev/null | cut -d: -f6)"
if [ -z "$_invoking_home" ] || [ ! -d "$_invoking_home" ]; then
    echo "ERROR: could not resolve home for user '$_invoking_user'." >&2
    exit 1
fi
echo "Credential check: user='$_invoking_user' home='$_invoking_home'"

# Credential files — the classic attack vectors. Catches stray bind mounts
# or files left behind by a misconfigured rebuild.
for cred in ".git-credentials" ".netrc"; do
    if [ -e "$_invoking_home/$cred" ]; then
        echo "ERROR: credential file present in sandbox: $_invoking_home/$cred" >&2
        echo "  This would allow HTTPS git push to external remotes." >&2
        echo "  Remove the file or rebuild without the offending bind mount." >&2
        exit 1
    fi
done

# gh CLI auth state — inspect the config file directly. `gh auth status`
# under sudo queries root's ~/.config/gh (empty), not node's, so it would
# falsely pass. Grepping for oauth_token in hosts.yml catches the real state.
if [ -f "$_invoking_home/.config/gh/hosts.yml" ] && \
        grep -qE '^\s*oauth_token:' "$_invoking_home/.config/gh/hosts.yml" 2>/dev/null; then
    echo "ERROR: gh CLI auth token present at $_invoking_home/.config/gh/hosts.yml" >&2
    echo "  This would allow git push to github remotes." >&2
    echo "  Run: gh auth logout --hostname github.com" >&2
    exit 1
fi

# Persistent GIT_ASKPASS / GIT_CREDENTIAL_HELPER exports in shell init.
# Checking the current env would miss these: sudo scrubs env vars, so a
# runtime `$GIT_ASKPASS` check here always looks empty regardless of what
# node's shell sets. Grep the init files where a persistent export would
# live. Transient vars set interactively in node's shell aren't observable
# from this script, but L5a (pre-push container block) blocks pushes from
# the container regardless of credential state.
for f in "$_invoking_home/.bashrc" "$_invoking_home/.zshrc" \
         "$_invoking_home/.profile" "$_invoking_home/.bash_profile" \
         "$_invoking_home/.zshenv" \
         /etc/profile.d/*.sh /etc/zsh/zshenv; do
    [ -f "$f" ] || continue
    if grep -qE '^[^#]*\bexport[[:space:]]+(GIT_ASKPASS|GIT_CREDENTIAL_HELPER)=' "$f" 2>/dev/null; then
        echo "ERROR: GIT_ASKPASS or GIT_CREDENTIAL_HELPER exported in $f" >&2
        echo "  This would enable credential-based auth for git push." >&2
        exit 1
    fi
done

echo "Credential verification passed - no git credentials available"
