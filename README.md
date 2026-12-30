# sandbox — isolated environment for AI work on untrusted code

A general-purpose recipe for working with an untrusted codebase with an AI
coding agent ([Mistral Vibe](https://github.com/mistralai/mistral-vibe))
inside a disposable, network-isolated container on a single disposable VM.
Analyze it, explain it, transform it, test it — the agent reads the
untrusted repo from `/code` (read-only) and writes its output to `/work`.

## Threat model

The untrusted repo is mounted read-only at `/code`; the agent reads it and
writes its output to `/work`. Two risks drive the design:

1. **Prompt injection** — malicious instructions embedded in file contents
   trick the agent into taking actions (running commands, reading sensitive
   files, network connections). A malicious repo can also ship its own agent
   config/hooks (e.g. a `.vibe/` directory) that would load if the folder
   were trusted.
2. **Execution of untrusted-derived code** — the agent may run build/test
   commands, and **anything in `/work` is untrusted too**: prompt injection
   can launder malicious logic through the agent's output. Executing `/work`
   means executing untrusted code.

Design consequences:

- Containment rests on the **container boundary** (podman, gVisor runtime,
  cap-drop, no-new-privileges, resource limits, ephemeral filesystem) and
  the **network** (sole egress is a host Squid allowlist; DNS is
  log-and-refuse).
- The enforcement point (proxy + firewall) sits on the **host**, outside the
  untrusted container.
- Legitimate egress is exactly one destination: `api.mistral.ai:443`.

## Architecture

```
VM (Debian 13, trusted host, normal internet connection)
├── host:   Squid (allowlist proxy, :3128) + dnsmasq (log-and-refuse DNS, :53)
│           + nftables (only the sandbox subnet may reach those ports)
└── container (untrusted zone, ROOTFUL podman, internal network):
    AI agent + toolchains, running as unprivileged user 'analyst' (UID 1000)
      /code  (ro) — untrusted repo, never executed from, never trusted
      /work  (rw) — agent's output (/var/lib/sandbox/work); TREAT AS UNTRUSTED
      analysis dir (cwd) — clean dir with the hardened agent config (trusted)
    network: internal podman network (--internal --disable-dns);
             container can reach ONLY the host gateway (proxy/DNS)
    limits: --pids-limit / --memory / --cpus, cap-drop ALL,
            no-new-privileges, ephemeral fs
```

Traffic flow (verified on Debian 13 / podman 5.4):

```
container --(internal network)--> host gateway 10.89.0.1
   ├── :3128 Squid --> internet: allow api.mistral.ai:443 only; deny + log all else
   ├── :53   dnsmasq --> log query, REFUSE resolution (log-and-refuse)
   └── anything else (outbound internet, host LAN): blocked by the
       --internal network + nftables
```

**Why rootful podman:** verified empirically on Debian 13 / podman 5.4.2 —
rootless podman containers **cannot reach host services at all** (no
host-visible gateway; outbound only via pasta on non-internal networks),
while rootful internal networks give exactly the required topology:
container → host gateway only, outbound blocked. The workload still runs
unprivileged: the image's `analyst` user (UID 1000) maps to host UID 1000,
`cap-drop ALL` + `no-new-privileges` block in-container privilege
escalation, and gVisor (when installed) contains kernel attacks. The
podman CLI itself runs as root (via sudo).

- **No TLS interception.** Squid tunnels `CONNECT` — it sees `hostname:port`,
  never content. TLS stays end-to-end.
- **DNS is log-and-refuse**: the container needs no DNS (the proxy is reached
  by IP; Squid resolves allowlisted domains host-side), so dnsmasq logs every
  query and refuses all resolution — closing the DNS-exfiltration channel
  while keeping full visibility. The podman network is created with
  `--disable-dns` so host dnsmasq can own gateway:53.
- **gVisor (runsc)** intercepts syscalls in userspace — the kernel boundary
  for executed untrusted-derived code. Installed by `setup.sh` from Google's
  apt repo and auto-selected as the runtime; falls back to crun/runc (with a
  warning) if runsc is unavailable.

## Requirements

- A disposable Debian 13 (trixie) VM or bare-metal machine with a normal
  internet connection and root access (console or SSH with sudo).
- **gVisor installed by default**: `setup.sh` installs runsc from Google's
  apt repo (per the [official guide](https://gvisor.dev/docs/user_guide/install/);
  not in Debian's repos; requires Linux 5.9+, x86_64 or arm64). Opt out with
  `SANDBOX_INSTALL_GVISOR=0 sudo ./setup.sh`. Without it the kernel attack
  surface is contained only by cap-drop + no-new-privileges + the
  unprivileged workload user.
- VM lifecycle (create/destroy/snapshot) is intentionally **out of scope** —
  use your hypervisor's tooling. Snapshot the VM after `setup.sh`.

## Quick start

```bash
# on the VM, clone anywhere root can read (e.g. your own home):
git clone <this-repo> ~/sandbox
cd ~/sandbox
sudo ./setup.sh          # installs podman/squid/dnsmasq/nftables, applies configs,
                         # creates the internal network, builds the image (rootful)

# run the verification tests (fail-closed checks — do not skip):
sudo ./verify.sh

# work with a codebase (SEPARATE, capped API key):
sudo MISTRAL_API_KEY=<separate-capped-key> ./run.sh /path/to/untrusted-code
# optional second arg: work dir for the agent's output
#   (default: /var/lib/sandbox/work)
# alternative auth: one-time OIDC subscription sign-in instead of a key —
#   sudo ./auth-setup.sh   (see "Using your subscription (OIDC)" below)
# then just: sudo ./run.sh /path/to/untrusted-code

# in another pane, watch for denied egress attempts:
sudo tail -f /var/log/squid/access.log | grep --line-buffered DENIED
# and DNS queries (log-and-refuse):
sudo tail -f /var/log/dnsmasq-sandbox.log
```

The agent reads `/code`, writes output to `/work`, and can run allowlisted
build/test commands (python3, node, npm, make, go, cargo, …). Raw shells
(`bash -c`) and anything not allowlisted prompt you — you are present and
watching. Output files in `/var/lib/sandbox/work` are owned by UID 1000
(the container user maps to host UID 1000 — your own user on a typical
single-user VM).

## Files

| File | Purpose |
|---|---|
| `setup.sh` | Run once as root. Installs packages, creates state dirs, creates the internal network (explicit subnet/gateway, DNS disabled), installs configs, restarts services, builds the image (rootful), writes `/etc/sandbox/sandbox-env.sh`. |
| `squid.conf` | Allowlist proxy config (wildcard listen; subnet ACL + nftables restrict access). Template — `setup.sh` substitutes `__SANDBOX_SUBNET__` / `__SANDBOX_GW__`. |
| `nftables.conf` | Additive `inet sandbox` table: input rules (only sandbox subnet may reach :3128/:53) + forward defense-in-depth. Does NOT flush the ruleset (netavark's rules stay intact). |
| `dnsmasq-sandbox.conf` | Log-and-refuse DNS drop-in; `setup.sh` also enables `conf-dir` in `/etc/dnsmasq.conf` (Debian disables it by default). |
| `Containerfile` | Image: Debian slim + Vibe (uv via pip) + common toolchains + unprivileged user + hardened agent config. Edit the toolchain set per codebase. |
| `vibe-config.toml` | The agent's hardened configuration (readers + build/test executors allowlisted; raw shell prompts). |
| `run.sh` | Run as root. Starts the container: runtime, limits, `/code` ro + `/work` rw, proxy env, launches the agent. |
| `verify.sh` | Run as root. Fail-closed egress tests (see below). |
| `verify-inner.sh` | The in-container half of the tests (baked into the image). |
| `auth-setup.sh` | One-time interactive sign-in (OIDC device flow or API key); persists credentials in `/var/lib/sandbox/vibe-home`. |

State created by `setup.sh`: `/etc/sandbox/sandbox-env.sh` (network/image/
runtime values, sourced by the scripts), `/var/lib/sandbox/work` (agent
output), `/var/lib/sandbox/vibe-home` (credentials, if you sign in).

## Verification (run at build time — do not skip)

`sudo ./verify.sh` runs these from inside a throwaway container (same
runtime and network as `run.sh`) and prints PASS/FAIL:

1. **Proxied Mistral reachable** — `curl` via the proxy to `api.mistral.ai`
   succeeds (any HTTP response; not a connection failure or a proxy 403).
2. **Direct internet blocked** — `curl` *without* the proxy to
   `example.com` fails. If this succeeds, the container has a route around
   the proxy and the design is void — stop and fix before proceeding.
3. **Proxied other domains denied** — `curl` via the proxy to `example.com`
   cannot establish the tunnel (curl exit 56 / http_code 000, or a direct
   403) and Squid logs `TCP_DENIED/403` in its access log (verify.sh also
   confirms the log line host-side). If you allowlist `example.com`
   itself, use a different domain here.
4. **DNS queries logged** — the container's DNS lookups appear in the
   dnsmasq query log.
5. **DNS resolution refused** — a real domain does NOT resolve (dnsmasq has
   no upstream; log-and-refuse). If it resolves, a DNS exfiltration channel
   is open.

Also confirm the agent itself works through the proxy: start it via
`run.sh` and watch Squid's access log — its API calls must appear there as
allowed `CONNECT api.mistral.ai:443` entries. If the agent ignores
`HTTPS_PROXY`, its calls fail (there is no direct egress) — fail-closed,
but the agent won't work until the proxy env is honored.

## Operating it

- **Watching for injection attempts:** tail Squid's access log and the
  dnsmasq query log (above). Every `TCP_DENIED` is an attempted
  non-allowlisted connection; every DNS query is logged and refused.
- **Kill switch:** `sudo podman stop <container>` stops the agent; flipping
  Squid to `http_access deny all` + `sudo systemctl restart squid` cuts even
  the Mistral API; stopping the VM is the hard stop.
- **After a deny:** inspect Squid's log, the dnsmasq log, nftables counters
  (`sudo nft list table inet sandbox`), the container's shell history and
  the agent's session log — then destroy the VM.
- **Teardown:** destroy the VM via your hypervisor. Nothing to clean on the
  host beyond that.
- **Treat outputs as untrusted.** Everything in `/work` — code, reports,
  anything the agent produced — may contain injected instructions or
  preserved malicious logic aimed at whatever reads or runs it next.
  Review before copying out or running anywhere trusted.

## Accepted risks and limitations

- **Exfiltration via the allowlisted proxy.** Executed code (or an injected
  agent) can `CONNECT` an allowlisted domain through Squid and embed stolen
  data in requests to it. Today that destination is only `api.mistral.ai`,
  and DNS is refused — but every domain you add to the allowlist becomes a
  potential exfiltration destination. See "Adding domains to the proxy
  allowlist" below.
- **Kernel/gVisor escape.** The workload runs as UID 1000 (unprivileged on
  the host) and `no-new-privileges` blocks setuid escalation inside the
  container; a container-runtime escape would land as host UID 1000, and a
  kernel exploit could still reach root. runsc (installed by setup.sh)
  shrinks the kernel attack surface dramatically but is not a formal
  guarantee.
- **Denial of service** within the container is bounded by the resource
  limits (pids/memory/cpus) and the ephemeral filesystem.
- **Dependency installation at run time fails** — the network is
  proxy-only, so `apt`/`pip`/`npm install` cannot download packages unless
  you allowlist the registries (see below). Pre-bake toolchains in the
  Containerfile or vendor dependencies into `/work` where possible.
- **API key.** Use a **separate, spending-capped key** — if the agent is
  injected, the key in its environment is the credential it could abuse.
  Never bake keys into the image or commit them.
- **OIDC refresh token (if you use subscription sign-in).** Readable from
  inside the sandbox; blast radius is your subscription until
  expiry/revocation. See "Using your subscription (OIDC)" — prefer a
  capped key or a separate account for sandbox work.

## Adding domains to the proxy allowlist

The allowlist lives in `squid.conf`. To add a domain (example: allow pip to
reach PyPI):

1. **Edit the repo template** `squid.conf` (so the change survives
   re-running `setup.sh`, which overwrites `/etc/squid/squid.conf`):

   ```squid
   acl mistral dstdomain api.mistral.ai
   acl pypi dstdomain .pypi.org .files.pythonhosted.org
   acl SSL_ports port 443
   acl CONNECT method CONNECT

   http_access allow sandbox_src mistral SSL_ports CONNECT
   http_access allow sandbox_src pypi SSL_ports CONNECT
   http_access deny all
   ```

   Notes:
   - A leading dot (`.pypi.org`) matches the domain **and its subdomains**;
     without the dot it matches only the exact host. `files.pythonhosted.org`
     is a separate host — PyPI serves package files from there, so both are
     needed for pip.
   - Port 443 is already covered by `SSL_ports`; for other ports add a port
     ACL (e.g. `acl extra_ports port 8080`) and include it in the allow line
     (and in the nftables input chain if it is not 3128/53).
   - For pattern matching beyond subdomains, use `dstdom_regex` instead of
     `dstdomain`.

2. **Apply it**, either by re-running `sudo ./setup.sh` (re-installs all
   configs from the templates and restarts services), or directly on the VM:

   ```bash
   sudoedit /etc/squid/squid.conf     # same edits as above
   sudo squid -k parse -f /etc/squid/squid.conf   # validate
   sudo systemctl restart squid       # apply (restart, not just reload)
   ```

3. **Test from inside a container** (replace `$GW` with the value from
   `/etc/sandbox/sandbox-env.sh`):

   ```bash
   sudo podman run --rm --network sandbox-net --dns $GW \
     -e HTTPS_PROXY=http://$GW:3128 <image> \
     curl -sS -o /dev/null -w '%{http_code}\n' -x http://$GW:3128 https://pypi.org/simple/
   ```

   Expect a real HTTP response (not 403), and a `CONNECT` line in
   `/var/log/squid/access.log`.

### Concrete example: allowing `uv` (Python packages)

`squid.conf` ships with this example commented out — uncomment both lines
(the ACL up top, and the allow line directly above `http_access deny all`):

```squid
#acl uv dstdomain .pypi.org .files.pythonhosted.org
#http_access allow sandbox_src uv SSL_ports CONNECT
```

`uv` honors the `HTTPS_PROXY`/`HTTP_PROXY` env vars that `run.sh` already
sets, so no container changes are needed for the proxy side. Two related
places to touch if you want the *agent* to invoke uv itself:

1. **Agent tool allowlist:** add `"uv"` (and e.g. `"uv pip"`) to the
   `[tools.bash]` allowlist in `vibe-config.toml` — otherwise each `uv`
   command prompts you.
2. **Rebuild the image:** `vibe-config.toml` is baked into the image
   (`COPY` in the Containerfile), so re-run `sudo ./setup.sh` after editing
   it. Proxy-only changes (squid.conf) just need a Squid restart, no rebuild.

Then verify with the test command from step 3 above, e.g. proxy a request
to `https://pypi.org/simple/` and expect a non-403 response.

**Cautions:** every added domain is a channel for the agent *and for any
executed code* — both as a download source (installing packages means
executing untrusted code, including package install scripts) and as a
potential exfiltration destination. Allow the minimum you need, prefer
vendored dependencies or pre-baked toolchains where possible, and remember
that DNS stays refused regardless — allowlisted domains are resolved by
Squid on the host, not by the container.

## Using your subscription (OIDC) instead of an API key

Vibe supports signing in with your Mistral account (OIDC device-code flow)
so the agent uses your subscription rather than an API key. It works in
this sandbox, with one credential tradeoff to decide knowingly:

> **Security note:** OIDC sign-in stores a **refresh token** in the
> container's persistent Vibe home (`/var/lib/sandbox/vibe-home`). This
> sandbox executes untrusted-derived code, so an injected agent or executed
> malware can read that token — and its blast radius is your **subscription
> until the token expires or is revoked**, which is larger than a
> spending-capped API key. Local logout may not revoke it server-side.
> Recommendations: prefer a capped API key for this environment, or use a
> **separate Mistral account/subscription** for sandbox work; delete the
> Vibe home dir on teardown; keep an eye on account usage.

Setup:

1. **Allowlist the auth endpoints.** Uncomment the `acl oidc` example in
   `squid.conf` (and its allow line above `deny all`), then re-run
   `sudo ./setup.sh` or `sudo systemctl restart squid`. The CLI-side
   device-flow endpoints live on `console.mistral.ai` **and
   `auth.mistral.ai`** (the repo's example covers both — verified via the
   deny log during a real device flow); API calls use `api.mistral.ai`
   (already allowed). **Verify at build time:** run the sign-in while
   watching `sudo tail -f /var/log/squid/access.log` and allowlist any
   additional hosts that show up as `TCP_DENIED`.
2. **Sign in once:** `sudo ./auth-setup.sh` — in the wizard choose the
   device-code sign-in, open the printed URL in any browser (your phone
   works), and enter the code. (An API key can also be stored here instead
   — or put it in `/etc/sandbox/api-key`, root-only mode 600, and `run.sh`
   picks it up automatically.)
3. **Use it:** `sudo ./run.sh /path/to/code` — no `MISTRAL_API_KEY` needed;
   `run.sh` mounts the Vibe home dir automatically, so the sign-in survives
   container restarts.
4. **Teardown:** delete `/var/lib/sandbox/vibe-home` (it holds the refresh
   token or key). Optionally sign out from the account's security page to
   revoke sessions server-side.

Notes:

- `auth-setup.sh` sets `VIBE_TOKEN_STORE=file` (no OS keyring inside the
  container) and `VIBE_CLI_OIDC_FLOW=device` (headless-friendly flow).
- If both an OIDC sign-in and `MISTRAL_API_KEY` are present, interactive
  Vibe sessions prefer OIDC; unset the key env var to avoid ambiguity.

## Customizing

- **Fully offline execution:** if the proxy-exfil residual is unacceptable,
  run execution in a separate disposable container with `--network none`
  and a fresh copy of `/work`, driven by a human or a host-side helper —
  the agent container then keeps its read-only shell. This trades autonomy
  for a hard egress guarantee.
- **Different agent:** the architecture is agent-agnostic; replace the
  Containerfile and `vibe-config.toml` with your agent's equivalent
  hardening.
- **Resource limits:** override `SANDBOX_PIDS` / `SANDBOX_MEM` /
  `SANDBOX_CPUS` in `/etc/sandbox/sandbox-env.sh`.
- **Toolchains:** edit the package list in the `Containerfile` and re-run
  `sudo ./setup.sh` to rebuild the image.
- **Subnet:** override `SANDBOX_SUBNET` / `SANDBOX_GW` when running
  `setup.sh` if the defaults clash with existing networks.

## Troubleshooting

- **`setup.sh` fails creating the network: "subnet already used":** another
  network (possibly a rootless one from an earlier version of this repo)
  uses the same subnet. Remove it (`podman network rm <name>` as the owning
  user) or re-run with `SANDBOX_SUBNET=10.87.0.0/24 SANDBOX_GW=10.87.0.1 sudo ./setup.sh`.
- **Container can't reach the gateway (verify test 1 fails):** check the
  network exists rootful (`sudo podman network inspect sandbox-net`), that
  the bridge is up once a container has joined (`ip -br addr | grep podman`),
  and that squid/dnsmasq are active (`systemctl is-active squid dnsmasq`).
  Note the bridge is created lazily — on first container join, not at
  network creation.
- **Test 2 succeeds (direct internet works):** the network is not internal.
  Recreate it: `sudo podman network rm sandbox-net && sudo ./setup.sh`.
  Do not proceed until this test fails.
- **Test 4/5 fail (DNS not logged / resolves anyway):** check
  `grep conf-dir /etc/dnsmasq.conf` shows an active
  `conf-dir=/etc/dnsmasq.d` line (setup.sh adds it; Debian disables it by
  default), `systemctl is-active dnsmasq`, and that no other dnsmasq config
  adds `server=` lines.
- **Changes to squid.conf don't take effect:** use `systemctl restart
  squid`, not just `reload` — and note `setup.sh` overwrites
  `/etc/squid/squid.conf` from the repo template on every run.
- **runsc problems (container won't start):** set `SANDBOX_RUNTIME=crun`
  in `/etc/sandbox/sandbox-env.sh` to fall back (with the reduced kernel
  containment noted above), and check
  [gVisor's docs](https://gvisor.dev/docs/).
- **Agent works but nothing appears in Squid's log:** the agent is not using
  the proxy. Check `HTTPS_PROXY`/`HTTP_PROXY` are set in the container and
  honored by the agent's HTTP client.
- **Builds/tests fail on missing dependencies:** expected unless you
  allowlisted the registries — run-time package installation is blocked by
  default (see Accepted risks). Extend the Containerfile toolchains, vendor
  dependencies, or add the registry to the allowlist.
- **Permission denied reading the repo as root:** root bypasses normal
  permission checks, so this is rare; if a script fails on a path inside a
  `700` home directory, run it from a root-readable location.

## License

Add a license before publishing (e.g. MIT) — none is included yet.
