# sandbox — isolated environment for AI work on untrusted code

A general-purpose recipe for working with an untrusted codebase using an AI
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

- Containment rests on the **container boundary** (rootless podman, gVisor
  runtime, cap-drop, resource limits, ephemeral filesystem) and the
  **network** (sole egress is a host Squid allowlist; DNS is log-and-refuse).
- The enforcement point (proxy + firewall) sits on the **host**, outside the
  untrusted container.
- Legitimate egress is exactly one destination: `api.mistral.ai:443`.

## Architecture

```
VM (Debian 13, trusted host, normal internet connection)
├── host:   Squid (allowlist forward proxy) + nftables + dnsmasq (log-and-refuse DNS)
└── container (untrusted zone, rootless podman, gVisor/runsc runtime):
    AI agent + toolchains
      /code  (ro) — untrusted repo, never executed from, never trusted
      /work  (rw) — agent's output (host dir); TREAT AS UNTRUSTED
      analysis dir (cwd) — clean dir with the hardened agent config (trusted)
    network: internal podman network only; sole egress = host Squid :3128
    limits: --pids-limit / --memory / --cpus, cap-drop ALL, ephemeral fs
```

Traffic flow:

```
container --(internal network)--> host nftables
   ├── allow: container -> host:3128 (Squid) and host:53 (dnsmasq, log-and-refuse)
   ├── deny + log: everything else from the container subnet
   └── Squid --> internet: allow api.mistral.ai:443 only; deny + log all else
```

- **No TLS interception.** Squid tunnels `CONNECT` — it sees `hostname:port`,
  never content. TLS stays end-to-end.
- **DNS is log-and-refuse**: the container needs no DNS (the proxy is reached
  by IP; Squid resolves allowlisted domains host-side), so dnsmasq logs every
  query and refuses all resolution — closing the DNS-exfiltration channel
  while keeping full visibility.
- **gVisor (runsc)** intercepts syscalls in userspace — the kernel boundary
  for executed untrusted-derived code. Falls back to `runc` (with a warning)
  if runsc is not installed.
- **Rootless podman** runs as a dedicated unprivileged user: no root daemon,
  and container-root maps to that user (an escape lands as a minimal user).

## Requirements

- A disposable Debian 13 (trixie) VM or bare-metal machine with a normal
  internet connection and root access (console or SSH).
- **gVisor recommended**: install runsc per the
  [official guide](https://gvisor.dev/docs/user_guide/install/) (not in
  Debian's repos), then re-run `setup.sh`. Without it the kernel attack
  surface is contained only by rootless + cap-drop.
- VM lifecycle (create/destroy/snapshot) is intentionally **out of scope** —
  use your hypervisor's tooling. Snapshot the VM after `setup.sh`.

## Quick start

```bash
# on the VM, as root:
git clone <this-repo> ~/sandbox
cd ~/sandbox
sudo ./setup.sh          # installs podman/squid/dnsmasq/nftables, applies configs,
                         # detects runsc, creates the rootless network, builds the image

# run the verification tests (fail-closed checks — do not skip):
sudo -u sandbox ./verify.sh

# work with a codebase (as the dedicated user; SEPARATE, capped API key):
sudo -u sandbox MISTRAL_API_KEY=<separate-capped-key> ./run.sh /path/to/untrusted-code
# optional second arg: work dir for the agent's output (default: ~/work)
# alternative auth: one-time OIDC subscription sign-in instead of a key —
#   sudo -u sandbox ./auth-setup.sh   (see "Using your subscription (OIDC)" below)
# then just: sudo -u sandbox ./run.sh /path/to/untrusted-code

# in another pane, watch for denied egress attempts:
sudo tail -f /var/log/squid/access.log | grep --line-buffered DENIED
# and DNS queries (log-and-refuse):
sudo tail -f /var/log/dnsmasq-sandbox.log
```

The agent reads `/code`, writes output to `/work`, and can run allowlisted
build/test commands (python3, node, npm, make, go, cargo, …). Raw shells
(`bash -c`) and anything not allowlisted prompt you — you are present and
watching.

## Files

| File | Purpose |
|---|---|
| `setup.sh` | Run once as root on the VM. Installs packages, creates the `sandbox` user, installs configs (substituting the detected podman network subnet/gateway), detects runsc, builds the image. |
| `squid.conf` | Allowlist proxy config. Template — `setup.sh` substitutes `__SANDBOX_SUBNET__` / `__SANDBOX_GW__`. |
| `nftables.conf` | Defense-in-depth firewall rules for the container subnet. Same substitution. |
| `dnsmasq-sandbox.conf` | Log-and-refuse DNS for the container. Same substitution. |
| `Containerfile` | Image: Debian slim + Vibe + common toolchains + unprivileged user + hardened agent config. Edit the toolchain set per codebase. |
| `vibe-config.toml` | The agent's hardened configuration (readers + build/test executors allowlisted; raw shell prompts). |
| `run.sh` | Run as the `sandbox` user. Starts the container: gVisor runtime, resource limits, `/code` ro + `/work` rw, proxy env, launches the agent. Mounts `~/vibe-home` automatically when present. |
| `auth-setup.sh` | One-time interactive sign-in (`vibe --setup`): OIDC device-code flow or API key. Persists credentials in `~/vibe-home`. |
| `verify.sh` | Run as the `sandbox` user. Fail-closed egress tests (see below). |
| `verify-inner.sh` | The in-container half of the tests (baked into the image). |

## Verification (run at build time — do not skip)

`verify.sh` runs these from inside a throwaway container (same runtime as
`run.sh`) and prints PASS/FAIL:

1. **Proxied Mistral reachable** — `curl` via the proxy to `api.mistral.ai`
   succeeds (any HTTP response; not a connection failure or a proxy 403).
2. **Direct internet blocked** — `curl` *without* the proxy to
   `example.com` fails. If this succeeds, the container has a route around
   the proxy and the design is void — stop and fix before proceeding.
3. **Proxied other domains denied** — `curl` via the proxy to `example.com`
   returns `403` and produces a `TCP_DENIED` line in Squid's access log.
   (If you allowlist `example.com` itself, use a different domain here.)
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
- **Kill switch:** `sudo -u sandbox podman stop <container>` stops the
  agent; flipping Squid to `http_access deny all` cuts even the Mistral
  API; stopping the VM is the hard stop.
- **After a deny:** inspect Squid's log, the dnsmasq log, nftables
  counters, the container's shell history and the agent's session log —
  then destroy the VM.
- **Teardown:** destroy the VM via your hypervisor. Nothing to clean on the
  host beyond that.
- **Treat outputs as untrusted.** Everything in `/work` — code, reports,
  anything the agent produced — may contain injected instructions or
  preserved malicious logic aimed at whatever reads or runs it next.
  Review before copying out (`podman cp`) or running anywhere trusted.

## Accepted risks and limitations

- **Exfiltration via the allowlisted proxy.** Executed code (or an injected
  agent) can `CONNECT` an allowlisted domain through Squid and embed stolen
  data in requests to it. Today that destination is only `api.mistral.ai`,
  and DNS is refused — but every domain you add to the allowlist becomes a
  potential exfiltration destination. See "Adding domains to the proxy
  allowlist" below.
- **Kernel/gVisor escape.** runsc shrinks the kernel attack surface
  dramatically but is not a formal guarantee; a runsc escape or a kernel
  exploit could reach the host user (rootless) and then need a further
  privilege escalation to root (Squid/nftables are root-owned). Without
  runsc installed, the kernel surface is contained only by rootless +
  cap-drop — install gVisor.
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
     ACL (e.g. `acl extra_ports port 8080`) and include it in the allow line.
   - For pattern matching beyond subdomains, use `dstdom_regex` instead of
     `dstdomain`.

2. **Apply it**, either by re-running `sudo ./setup.sh` (re-installs all
   configs from the templates), or directly on the VM:

   ```bash
   sudoedit /etc/squid/squid.conf     # same edits as above
   sudo squid -k parse -f /etc/squid/squid.conf   # validate
   sudo systemctl reload squid        # apply
   ```

3. **Test from inside a container** (replace `$GW` with the value from
   `~/sandbox-env.sh`):

   ```bash
   sudo -u sandbox podman run --rm --network sandbox-net \
     -e HTTPS_PROXY=http://$GW:3128 <image> \
     curl -sS -o /dev/null -w '%{http_code}\n' -x http://$GW:3128 https://pypi.org/simple/
   ```

   Expect a real HTTP response (not 403), and a `TCP_ALLOWED`/`CONNECT` line
   in `/var/log/squid/access.log`.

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
   it. Proxy-only changes (squid.conf) just need a Squid reload, no rebuild.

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
> container's persistent Vibe home (`~/vibe-home` on the host). This
> sandbox executes untrusted-derived code, so an injected agent or executed
> malware can read that token — and its blast radius is your **subscription
> until the token expires or is revoked**, which is larger than a
> spending-capped API key. Local logout may not revoke it server-side.
> Recommendations: prefer a capped API key for this environment, or use a
> **separate Mistral account/subscription** for sandbox work; delete
> `~/vibe-home` on teardown; keep an eye on account usage.

Setup:

1. **Allowlist the auth endpoints.** Uncomment the `acl oidc` example in
   `squid.conf` (and its allow line above `deny all`), then re-run
   `sudo ./setup.sh` or reload Squid. The CLI-side device-flow endpoints
   live on `console.mistral.ai`; API calls use `api.mistral.ai` (already
   allowed). **Verify at build time:** run the sign-in while watching
   `sudo tail -f /var/log/squid/access.log` and allowlist any additional
   hosts that show up as `TCP_DENIED`.
2. **Sign in once:** `sudo -u sandbox ./auth-setup.sh` — in the wizard
   choose the device-code sign-in, open the printed URL in any browser
   (your phone works), and enter the code. (An API key can also be stored
   here instead — the wizard's API-key option writes it to the persistent
   Vibe home.)
3. **Use it:** `sudo -u sandbox ./run.sh /path/to/code` — no
   `MISTRAL_API_KEY` needed; `run.sh` mounts `~/vibe-home` automatically
   when it exists, so the sign-in survives container restarts.
4. **Teardown:** delete `~/vibe-home` (it holds the refresh token or key).
   Optionally sign out from the account's security page to revoke sessions
   server-side.

Notes:

- `auth-setup.sh` sets `VIBE_TOKEN_STORE=file` (no OS keyring inside the
  container) and `VIBE_CLI_OIDC_FLOW=device` (headless-friendly flow).
- Files in `~/vibe-home` and `/work` may appear owned by subuids on the
  host (rootless user-namespace mapping) — manage them via the container
  or with `sudo`.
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
  `SANDBOX_CPUS` in `~/sandbox-env.sh`.
- **Toolchains:** edit the package list in the `Containerfile` and re-run
  `setup.sh` to rebuild the image.

- **Resource limits not enforced / cgroup warnings from podman** ("no
  systemd user session available"): `setup.sh` runs `loginctl enable-linger`
  for the sandbox user — without a user session, rootless podman falls back
  to cgroupfs and `--pids-limit`/`--memory`/`--cpus` may not be enforced.
  If you skipped setup, run `sudo loginctl enable-linger sandbox`.
- **Image build fails with `Unable to locate package uv`:** fixed — uv is
  not packaged in Debian trixie; the Containerfile now installs it via pip.
  Pull the latest repo and re-run `setup.sh`.

- **Rootless podman fails with `XDG_RUNTIME_DIR` errors** (e.g. when running
  `sudo -u sandbox ./run.sh`): `sudo -u` does not set `XDG_RUNTIME_DIR`.
  `setup.sh` creates `/run/user/<uid>` with correct ownership and the
  scripts export it when present — re-run `sudo ./setup.sh`, or log in as
  the sandbox user once (`su - sandbox`) so logind sets it up.
- **`setup.sh` cannot detect the network subnet/gateway:** the network may
  be left over from a previous failed run. Remove it and re-run:
  `uid=$(id -u sandbox); sudo -u sandbox XDG_RUNTIME_DIR=/run/user/$uid podman network rm sandbox-net && sudo ./setup.sh`.
  Fresh setups create the network with an explicit subnet/gateway
  (default `10.89.0.0/24` / `10.89.0.1`, override via `SANDBOX_SUBNET` /
  `SANDBOX_GW` env vars), so detection is only needed for pre-existing
  networks.

- **Test 1 fails (container can't reach host Squid):** the container→host
  address under rootless networking differs from the detected gateway.
  Check `sandbox-env.sh` (written by `setup.sh`) and the Squid/dnsmasq
  listen addresses; find the address the container actually uses to reach
  the host.
- **Test 2 succeeds (direct internet works):** the internal network didn't
  apply. Check `podman network inspect sandbox-net` shows `internal: true`
  and that `run.sh`/`verify.sh` attach to that network. Do not proceed
  until this test fails.
- **Test 5 fails (DNS resolves):** dnsmasq has an upstream — check
  `/etc/dnsmasq.d/sandbox.conf` has `no-resolv` and no `server=` lines,
  and that no other dnsmasq config adds servers.
- **runsc problems (container won't start):** set `SANDBOX_RUNTIME=runc`
  in `~/sandbox-env.sh` to fall back (with the reduced kernel containment
  noted above), and check [gVisor's docs](https://gvisor.dev/docs/) —
  rootless + runsc + custom networks is the most version-sensitive part of
  this setup.
- **Agent works but nothing appears in Squid's log:** the agent is not using
  the proxy. Check `HTTPS_PROXY`/`HTTP_PROXY` are set in the container and
  honored by the agent's HTTP client.
- **Builds/tests fail on missing dependencies:** expected unless you
  allowlisted the registries — run-time package installation is blocked by
  default (see Accepted risks). Extend the Containerfile toolchains, vendor
  dependencies, or add the registry to the allowlist.

## License

Add a license before publishing (e.g. MIT) — none is included yet.
