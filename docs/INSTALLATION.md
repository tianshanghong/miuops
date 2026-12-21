# Installation Guide

End-to-end walkthrough: from bare server to running services. For a condensed version, see the [README Quick Start](../README.md#quick-start).

## Prerequisites

| Requirement | Purpose |
|---|---|
| Cloudflare account with your domain(s) | DNS, CDN, WAF |
| Cloudflare API token | DNS records — zone lookup + CNAME management (DNS-only: the **Edit zone DNS** template, scoped to your zone(s); see [Secret Model](SECRETS.md)) |
| Server with SSH access (Debian/Ubuntu), Python 3.9+ | Target machine; Ubuntu 20.04 needs a newer Python interpreter |
| Local tools: pinned `ansible-core`, `cloudflared`, `jq`, `curl`, `ssh` | The CLI checks these and guides you |
| aws CLI (configured with admin credentials) | Backup bucket setup (Step 2) |

### Create a Cloudflare API token

1. Go to [Cloudflare Dashboard](https://dash.cloudflare.com) > My Profile > [API Tokens](https://dash.cloudflare.com/profile/api-tokens)
2. Click **Create Token**
3. Use the **Edit zone DNS** template
4. Scope it to the zone(s) you'll use
5. Save the token — you'll pass it as `CF_API_TOKEN` when running `miuops up`

### Install local tools

```bash
# macOS
brew install python@3.14 cloudflare/cloudflare/cloudflared jq
python3.14 -m venv .venv

# Ubuntu/Debian
sudo apt update && sudo apt install python3-venv jq
# cloudflared: see https://pkg.cloudflare.com/
python3 -m venv .venv  # python3 must be 3.13, 3.14 or 3.15

# From the miuops checkout, after the platform-specific steps above:
source .venv/bin/activate
pip install -r requirements-control.txt
ansible-galaxy collection install --upgrade -r requirements.yml
```

The tested control environment is ansible-core 2.22.0 with the collections pinned
in `requirements.yml`. It requires control-node Python 3.13–3.15 and target-node
Python 3.9–3.15. Activate the virtualenv before running `miuops` or Ansible.

A full `miuops apply` already upgrades system packages. Tagged Docker/backup
applies also update their managed packages to the candidate versions from the
configured apt repositories. Schedule applies for a maintenance window: package
upgrades may restart services. Traefik, Alloy, the socket proxy and the YubiKey plugin use the
repository's fixed versions and checksums; update those pins together.

cloudflared is updated from Cloudflare's apt repository. Its systemd service uses
`/usr/bin/cloudflared`, and the role rejects versions older than 2026.11.1 (which
includes the 2026.10.2 eMudhra CA distrust, the 2026.11.0 `VULN-170057` Access
matrix-parameter bypass fix, and the 2026.11.1 `VULN-187395` / `CVE-2026-128085`
OpenTelemetry fix). The latest stable release checked on 2026-11-17 is
2026.11.1. After applying, verify the running service has restarted on the new
binary (`systemctl status cloudflared` and `/usr/bin/cloudflared --version`).

### Install aws CLI (for backups, Step 2)

```bash
# macOS
brew install awscli

# Linux
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "awscliv2.zip"
unzip awscliv2.zip && sudo ./aws/install

# Configure credentials
aws configure
```

## Step 1: Create your fleet repo

Go to **[miuops-fleet-template](https://github.com/tianshanghong/miuops-fleet-template)**,
click **Use this template** > **Create a new repository** (private), then clone it. This is
your fleet repo — it describes every server you run (`fleet/inventory.ini`,
`fleet/host_vars/<server>.yml`, encrypted `fleet/secrets/`, and per-server stacks under
`fleet/stacks/<server>/<stack>/`) and consumes miuOps as a dependency.

Install the `miuops` CLI locally (clone [miuops](https://github.com/tianshanghong/miuops) and
put it on your `PATH`, or symlink the `miuops` script). The CLI reads the fleet config from the
fleet repo's working directory.

## Step 2: Bootstrap the server

From your fleet repo root, run the CLI with your Cloudflare token and the domains this server
serves:

```bash
# Single domain
CF_API_TOKEN=your_token miuops up root@203.0.113.10 example.com

# Multiple domains
CF_API_TOKEN=your_token miuops up root@203.0.113.10 example.com example.org
```

The CLI handles everything:
1. Checks prerequisites (and tells you how to install any that are missing)
2. Looks up the Cloudflare Zone ID for each domain
3. Creates a Cloudflare Tunnel (or reuses an existing one)
4. Creates DNS CNAME records for all domains (Cloudflare API)
5. Writes `fleet/inventory.ini` and `fleet/host_vars/<server>.yml` (plaintext config), and
   stores the tunnel credential SOPS-encrypted at `fleet/secrets/<tunnel_id>.json`
6. Installs Ansible Galaxy dependencies
7. Runs the playbook

The playbook provisions the server with:
- **ufw firewall** — default-deny inbound, only rate-limited SSH open
- **Docker CE + Compose** — hardened daemon (loopback-published ports, `userns-remap`, ICC off, API never on TCP)
- **Traefik** — non-root host binary reading Docker via a read-only socket-proxy
- **cloudflared** — systemd service with tunnel config for all domains
- **SSH hardening** — key-only login (`PasswordAuthentication no`)
- **Metadata block** — containers blocked from the cloud metadata endpoint
- **Unattended security upgrades** — automatic, no auto-reboot

### Dry run

Preview what would happen without making changes:

```bash
CF_API_TOKEN=your_token miuops up --dry-run root@203.0.113.10 example.com example.org
```

### Manual setup (alternative)

If you prefer to configure things manually instead of using the CLI, edit the fleet repo's
`fleet/` config directly:

<details>
<summary>Click to expand manual steps</summary>

```bash
# Install Ansible requirements
ansible-galaxy collection install --upgrade -r requirements.yml

# Configure (in your fleet repo)
# Add the server's line to fleet/inventory.ini (the host alias)
# Create fleet/host_vars/<server>.yml with that host's domains and tunnel ID

# Create Cloudflare Tunnel (handled automatically by miuops up)
cloudflared tunnel create miuops-203-0-113-10
# Create DNS CNAME records in Cloudflare dashboard for each domain:
#   example.com     -> <tunnel-id>.cfargotunnel.com (Proxied)
#   *.example.com   -> <tunnel-id>.cfargotunnel.com (Proxied)
# SOPS-encrypt the tunnel credential JSON to fleet/secrets/<tunnel_id>.json

# Bootstrap server
ansible-playbook playbook.yml
```

</details>

## Step 3: Set up backups

Name the shared bucket once in `fleet/group_vars/all.yml` (config — the whole fleet shares
one bucket), then mint each server's own backup identity with a single command from your
fleet repo:

```bash
# one-time, fleet-wide (config, not a secret):
#   fleet/group_vars/all.yml:  backup_s3_bucket: <your-fleet>-backup

miuops backup-setup --server <server>      # needs your AWS admin creds in the environment
```

`miuops backup-setup` resolves the bucket from versioned config (never re-typed), creates it
on the first server (Object Lock Governance 97 days; Glacier Instant Retrieval at 7 days,
expire at 97 days, noncurrent cleanup after 1 day, expired delete markers removed),
and mints an IAM user scoped to **only** this server's `<server>/` prefix (PutObject/GetObject/
ListBucket — no Delete, no cross-prefix). To update an existing bucket's Object Lock and
lifecycle rules idempotently later, run `miuops backup-retention [--server <server>]`. It then writes the new access key straight into
`fleet/secrets/<server>.vars.json`, **SOPS-encrypted** — the secret never hits disk in
plaintext, and an existing file is merged, not clobbered. There is nothing to copy or paste.

One bucket serves the whole fleet; each server backs up under its own `<server>/` prefix
(`<server>/vol/…` for volume tarballs), so a compromised server
can touch only its own backups.

Then set the **config** (not secret) in `fleet/host_vars/<server>.yml` — `backup_enabled: true`,
`backup_volumes`, and `backup_aws_region` if it isn't `us-west-2` (the bucket comes from
group_vars) — commit the fleet repo, and `miuops apply <server>`.

To replace a key later, `miuops backup-rotate --server <server>` mints a new key, applies it,
and deletes the old one only after the new one is live — so a rotation never leaves the server
without a working key.

## Step 3b: Deployed secrets + observability

Server-side secrets are **SOPS-encrypted in the fleet** and decrypted at converge with your
age key — never typed as per-apply env. Beyond the per-server backup creds above, the
**Grafana Cloud token** goes in `fleet/secrets/all.vars.json` (fleet-wide), with the push
endpoints set once in `fleet/group_vars/all.yml` (config):

```bash
printf '{ "grafana_cloud_token": "glc_..." }\n' > fleet/secrets/all.vars.json
sops --encrypt --in-place fleet/secrets/all.vars.json
```

Observability is **on by default** — once the endpoints + token are set, every server ships
metrics + logs with no per-server obs config (see [Observability](OBSERVABILITY.md)). At
`miuops apply <server>` the CLI decrypts `all.vars.json` + `<server>.vars.json` and hands
them to Ansible, so you unlock **only the age key** — no `GRAFANA_CLOUD_TOKEN` / `AWS_*` export.

> Two cautions (see [Secret Model](SECRETS.md)): the `printf … > *.vars.json` writes the
> secret in **plaintext** to disk + shell history until `sops` rewrites it — confirm it
> encrypted before committing (`git grep -L sops -- 'fleet/secrets/*'` prints nothing), or
> edit in place with `sops fleet/secrets/<file>`. And a host's `<server>.vars.json` loads
> **only** on a targeted `miuops apply <server>`; a whole-fleet `apply` (or a missing file)
> falls back to `AWS_*` from your shell — `unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY`
> once they're SOPS'd so a stale value can't silently win.

## Step 4: Wire the deploy environment and app secrets

Each server deploys through its own [GitHub Environment](https://docs.github.com/actions/deployment/targeting-different-environments/using-environments-for-deployment),
so a compromised or buggy deploy holds only that one server's key — no lateral movement.

1. **Generate a deploy keypair and install only the public half.** You generate the keypair
   (`ssh-keygen`); the tool installs the **public** key into the deploy user's
   `authorized_keys`. The tool never handles a private key.

2. **Create a per-server GitHub Environment** named after the server handle (e.g. `server-01`,
   matching `fleet/inventory.ini`), and set these environment secrets (Settings > Environments):

   | Secret | Required | Value |
   |--------|----------|-------|
   | `SSH_HOST` | Yes | Server IP or hostname |
   | `SSH_USER` | Yes | SSH username (the deploy user) |
   | `SSH_PRIVATE_KEY` | Yes | The deploy **private** key (full PEM) |
   | `SSH_PORT` | No | SSH port (default: 22) |
   | `SSH_KNOWN_HOSTS` | Yes | Host keys independently verified against the server console or a trusted SSH host CA |

   The deploy workflow targets `environment: <server>`, so each server reads only its own
   environment's secrets.

3. **Fill in app secrets, encrypted.** This `.env` is the per-stack app environment
   (domains, service-specific variables, the managed-database `DATABASE_URL`) — distinct
   from the deployed vars in Step 3b; the **host** backup role's AWS creds live in
   `fleet/secrets/<server>.vars.json`, not here. Copy the template, fill in real values,
   encrypt it in place with SOPS, and commit the ciphertext:

   ```bash
   cp .env.example fleet/secrets/server-01.env
   #   …edit fleet/secrets/server-01.env…
   sops -e -i fleet/secrets/server-01.env
   git add fleet/secrets/server-01.env
   ```

   The encrypted file is committed; it is unreadable without your age key. The age key never
   enters CI — SOPS decryption happens locally at setup, and the per-server `.env` is installed
   to `/opt/stacks/.env` on the server (the deploy excludes it from the sync).

## Step 5: Deploy

Push to `main` to trigger the GitHub Actions deploy pipeline:

```bash
git add -A && git commit -m "Initial deploy" && git push
```

The caller workflow invokes the miuOps reusable `deploy.yml`, which discovers the servers whose
stacks changed and syncs each changed server's `fleet/stacks/<server>/` over SSH. Verify your
services are running:

```bash
curl -I https://yourdomain.com
```

You should see a response from Traefik routing to your services through Cloudflare Tunnel.

## Step 6: Add your first app

The fleet template README documents how to add compose stacks for new services. The general
pattern:

1. Create a compose file at `fleet/stacks/<server>/<stack>/docker-compose.yml`
2. Add Traefik labels for routing
3. Push to `main` — GitHub Actions deploys automatically

See the [fleet template documentation](https://github.com/tianshanghong/miuops-fleet-template) for compose patterns and examples.

## Troubleshooting

### Tunnel not connecting

```bash
# Check cloudflared service on the server
sudo systemctl status cloudflared
sudo journalctl -u cloudflared -f
```

### Services not reachable

```bash
# Check Traefik and your stacks on the server
docker ps
docker compose -f /path/to/stack/compose.yml logs -f
```

### Playbook fails on a specific role

Re-run with the role tag to isolate the issue:

```bash
ansible-playbook playbook.yml --tags firewall
ansible-playbook playbook.yml --tags docker
ansible-playbook playbook.yml --tags traefik
ansible-playbook playbook.yml --tags cloudflared
```

### Verify SSH host identity before provisioning

Bootstrap and apply require strict SSH host-key checking. Collect the host key,
compare its fingerprint with the server console or another trusted channel, and
install it in your local `~/.ssh/known_hosts`. `ssh-keyscan` alone does not authenticate
a host. Supply the verified known_hosts entry as `SSH_KNOWN_HOSTS` in each deploy
Environment and in the infrastructure CI secrets. Re-verify keys after rebuilding
a server; do not disable checking to bypass a changed-key error.

Deployment requires Python 3 on the server. The pinned deploy machinery sends its
policy checker over authenticated SSH, validates every selected stack's resolved
Compose JSON, then starts services using those same checked files. Unsafe configurations
abort deployment before any selected stack is started. Temporary resolved files may
contain secrets; they are created with mode 0600 and removed on exit.
