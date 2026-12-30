# Managed host MCP bridge

Use `agentctl create --mcp` to expose an explicitly authorized host stdio MCP
server or fixed HTTP/HTTPS MCP upstream to a container. Agentctl uses a private
Unix socket and a guest proxy bound only to `127.0.0.1`; it does not open a host
TCP port. Container requests cannot alter the authorized host command or
upstream definition.

Codex endpoint registration is the only runtime configuration currently
managed automatically.

## Start with an MCP server

Definitions can use the built-in Xcode preset, inline JSON, or a private JSON
file containing one definition or an array:

```bash
# Built-in Xcode preset (host command: xcrun mcpbridge)
agentctl create --mcp xcode

# Generic inline definition
agentctl create --mcp '{"name":"example","command":"/absolute/path/to/server","args":[]}'

# Host-loopback HTTP upstream with a named macOS Keychain token
agentctl mcp credential set macos-ui-helper-token
agentctl create --mcp '{"name":"macos-ui-helper","type":"http","url":"http://127.0.0.1:9876/mcp","bearer_token_keychain":"macos-ui-helper-token"}'

# Private file containing one definition or an array
agentctl create --mcp @"$HOME/.config/agentctl/private-mcp.json"
```

For Codex, agentctl automatically registers every enabled server as a
Streamable HTTP endpoint before launching the runtime. This also works in
temporary containers. Persisted containers retain both the safe host
definitions and Codex endpoint registration, so later `run --online` sessions
do not need to repeat `--mcp`.

After a container has MCP wiring, manage its definitions without recreating it:

```bash
agentctl mcp add xcode
agentctl mcp add @"$HOME/.config/agentctl/private-mcp.json"
agentctl mcp list
agentctl mcp list xcode
agentctl mcp status
agentctl mcp remove xcode
```

Use `--name NAME` when targeting a container outside its project workdir.
Adding an identical definition is a successful no-op. To change an existing
definition, remove it and then add its replacement. Definition changes fail
while an `agentctl run` MCP lease is active. Removing the final definition
leaves the bridge wiring enabled so another definition can be added later.

`mcp list` prints the complete shell-quoted command line for stdio definitions,
along with process sharing, timeout, and required host variable names. For HTTP
definitions it prints only the upstream origin, local guest route, and the
names and presence of environment or Keychain credential references. It never
prints credential values, environment values, configured header values, or
HTTP URL paths and queries. Because stdio command arguments are intentionally
visible, never put credentials or other secrets directly in `command` or
`args`.

Other runtimes currently require manual configuration using URLs such as:

```text
http://127.0.0.1:47123/mcp/xcode
http://127.0.0.1:47123/mcp/example
```

## Host artifact imports

The built-in `host-artifacts` server imports approved host artifacts into
`/workdir/.host-artifacts`. Pairing it with the built-in Xcode bridge also
exposes `extract_xcode_test_attachments`:

```bash
agentctl create --mcp xcode --mcp host-artifacts
agentctl mcp add host-artifacts
agentctl mcp artifacts allow-directory "$HOME/Reports/Exports"
agentctl mcp artifacts list
```

It starts with no source grants. When the built-in `xcode` preset is also
configured, narrow Xcode ActionArtifacts rules activate automatically. Other
paths, including DerivedData and application-specific directories, require
explicit per-container host grants. The four grant
types are exact files, exact directories, file regexes and directory regexes.

See [Host artifacts](host-artifacts.md) for permission commands, MCP tool inputs,
attachment export behavior and migration from external `container-sync` servers.

## Offline Xcode MCP in an AgentVM guest

Select `guest-xcode` for the VM and `xcode` for the Mac. If you configure
both, tell your client which server to use for each project. For the guest,
the request follows this path:

```text
Container client → container loopback proxy → Mac managed relay
  → plain vm exec over Virtio → guest xcrun mcpbridge → guest Xcode
```

The proxy listens on `127.0.0.1:47123` in the container and connects to the
Mac relay over a private Unix socket. The relay launches the fixed command
below. Plain exec keeps MCP stdout separate from diagnostics on stderr.
Follow the
[AgentVM guest readiness and approval steps](../agentvm/README.md#use-xcode-mcp-in-a-disconnected-agentvm-guest)
first. The command runs on the Mac and selects the guest by name for each new
MCP session. Use a disposable container for an invocation-scoped connection.

```bash
agentctl run --temp --mcp '{
  "name": "guest-xcode",
  "command": "/absolute/path/to/agentctl",
  "args": [
    "vm", "exec", "--name", "My Xcode VM", "--",
    "/usr/bin/env", "DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer",
    "/usr/bin/xcrun", "mcpbridge"
  ],
  "shared": false
}'
```

Run this from the project folder on the Mac. Use the Mac path to `agentctl`
and the guest path to Xcode's developer
directory. If your Mac invocation uses a custom library or runner, export
`AGENTVM_STATE_DIR` or `AGENTVM_RUNNER` and include the respective names in
the definition's `env_vars`.

For example, share the Mac folder `/Users/me/Projects/Widget` in Manager
under the guest name **Widget Source**. With that folder as the container
workdir, these paths refer to the same project:

| Environment | Path |
| --- | --- |
| Mac | `/Users/me/Projects/Widget/Widget.xcodeproj` |
| Container | `/workdir/Widget.xcodeproj` |
| AgentVM guest, workspace project | `/Users/guest/workspace/Widget Source/Widget.xcodeproj` |
| AgentVM guest, traditional share | `/Volumes/My Shared Files/Widget Source/Widget.xcodeproj` |

Edit files under `/workdir` in the container. For a visible Xcode window, open
the project using **Copy Guest Path** and check `XcodeListWindows`. For a
headless client that supports `XcodeOpenWorkspace`, use the **My Shared Files**
path from `agentctl vm share list --name NAME`. Select **Read & Write** if
guest Xcode needs to write to the project.

The [container proof](../agentvm/TESTING.md#verify-the-temporary-container-route)
checks an in-place edit. If your editor replaces the file on save, verify
the guest sees the corrected source before rebuilding. In one run the Mac
saw the replacement while the guest still reported the previous file size.

Each MCP session owns its bridge. End the MCP session explicitly or exit the
temporary container invocation to stop its bridge. After shutting down or
restarting the VM, start a new session for the selected guest.

## Remote Xcode MCP bridge over SSH

When Xcode is installed on a macOS VM rather than on the Mac that runs the
container, the host relay can run `ssh` as its authorized stdio command. This
keeps the SSH configuration and identities on the Mac while carrying the
remote `mcpbridge` standard input and output to the container.

First, configure a host alias (for example `macos-beta-vm`) in the Mac user's
`~/.ssh/config`, using a key that can authenticate without a prompt. If a
dedicated key is needed, create one on the Mac and add its public half to the
VM account's `~/.ssh/authorized_keys` using the VM's normal provisioning or
console-access procedure:

```bash
ssh-keygen -t ed25519 -f "$HOME/.ssh/id_ed25519_macos_beta_vm" \
  -C "macos-beta-vm MCP relay"
ssh-add --apple-use-keychain "$HOME/.ssh/id_ed25519_macos_beta_vm"
```

Do not copy the private key to the VM or to a container. Protect the VM's
`~/.ssh` directory and `authorized_keys` with owner-only permissions.

Add an alias to the Mac user's `~/.ssh/config`, replacing the placeholder host
and user values:

```sshconfig
Host macos-beta-vm
  HostName vm.example.internal
  User developer
  IdentityFile ~/.ssh/id_ed25519_macos_beta_vm
  IdentitiesOnly yes
  AddKeysToAgent yes
  UseKeychain yes
```

`UseKeychain` and `--apple-use-keychain` are macOS-specific conveniences; omit
them if the key is managed by another SSH agent. Verify the connection and the
Xcode bridge before configuring MCP:

```bash
ssh -T macos-beta-vm true
ssh -T macos-beta-vm \
  'env DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer /usr/bin/xcrun --find mcpbridge'
```

Then start the container with a fixed SSH-based MCP definition:

```bash
agentctl run --name my-agent --mcp \
  '{"name":"xcode-vm","command":"/usr/bin/ssh","args":["-T","macos-beta-vm","env","DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer","/usr/bin/xcrun","mcpbridge"],"shared":true}'
```

`-T` prevents SSH from allocating a pseudo-terminal, which would corrupt the
stdio MCP protocol. `shared: true` allows reconnecting HTTP sessions to reuse
one remote `mcpbridge` process. Put `DEVELOPER_DIR` in the remote `env`
command arguments as shown: a definition's `env` field applies to the Mac
host process, not to the VM.

The relay starts `/usr/bin/ssh` on the Mac, so it uses the Mac's SSH alias,
known-hosts file, and SSH agent or Keychain-backed identities; no private key
is copied into the container. Password prompts and first-use host-key
confirmation cannot be answered by the background relay, so complete those
steps before starting the container.

## Definition fields

Stdio definitions accept:

- `name`
- `command`
- `args`
- `cwd`
- `env`
- `env_vars`
- `shared`
- `timeout_ms` (optional idle timeout in milliseconds from 1,000 to 3,600,000)
- `max_timeout_ms` (optional maximum duration in milliseconds from 1,000 to
  86,400,000; must be at least `timeout_ms`)

The Xcode preset enables `shared`, allowing reconnecting HTTP sessions to reuse
one `xcrun mcpbridge` process and sets a 10-minute idle timeout. Generic stdio
definitions default to a six-minute idle timeout and per-session process
isolation. Both use a one-hour maximum duration by default. For example, this
definition permits a progressing operation to run for up to 30 minutes while
requiring progress at least every 10 minutes:

```json
{"name":"builder","command":"/path/to/server","timeout_ms":600000,"max_timeout_ms":1800000}
```

The relay resets the idle timeout only for a valid `notifications/progress`
message whose `progressToken` matches the active request. It preserves a token
supplied by the client. When the client supplies none, the relay adds a private
token on the stdio hop and consumes progress for that token locally. Stderr,
raw stdout, unrelated JSON-RPC traffic, and progress with another token do not
extend the request. The maximum duration never resets.

Codex 0.154.0 defaults to a five-minute tool timeout, so calls that intentionally
run longer must also configure Codex `tool_timeout_sec`. Codex can still stop
waiting before either relay timeout. Tool arguments such as `timeout_seconds`
are application data and do not change any transport deadline. HTTP routes
continue to use their separate connection, header, idle, and total timeouts.

Literal `env` values live only for the active invocation.
`env_vars` persists only selected host environment-variable names and resolves
their current values whenever the host relay starts. Use it for host toolchain
selection, for example `DEVELOPER_DIR` when running Xcode beta.

HTTP definitions use `type: "http"`, a fixed `url`, and optional literal,
environment-backed, or Keychain-backed headers. Plaintext HTTP is limited to
host loopback. HTTPS uses normal certificate and hostname verification.

The private host registry persists safe definitions and credential references,
never literal values or resolved credentials. A container request cannot change
the authorized command, upstream URL, or configured authentication header.
Because `agentctl mcp add` changes persistent configuration rather than starting
an invocation, it rejects literal `env` and `headers` values. Use `env_vars`,
`header_env_vars`, `header_keychain_credentials`, `bearer_token_env_var`, or
`bearer_token_keychain` instead.

For the complete HTTP schema and implementation security model, see
[Managed HTTP MCP upstreams](managed-mcp-http-upstreams.md).

## Credentials

Named MCP credentials use the macOS Keychain adapter, with slots separate from
Codex and Claude authentication:

```bash
agentctl mcp credential set macos-ui-helper-token
op read 'op://Engineering/MCP/token' | agentctl mcp credential set macos-ui-helper-token --stdin
agentctl mcp credential status macos-ui-helper-token
agentctl mcp credential list
agentctl mcp credential delete macos-ui-helper-token
```

An interactive start offers a hidden prompt for a missing credential. A
noninteractive start leaves that route available with a redacted `503`.
Restart running containers after credential rotation so their relay resolves
the new value.

## Existing containers

Containers created without MCP wiring need an explicit migration:

```bash
agentctl upgrade --name agent-project --enable-mcp
```

Enabling MCP adds bridge wiring only; it does not configure an MCP server. Add
the first definitions after the upgrade without another recreation:

```bash
agentctl mcp add --name agent-project xcode
agentctl mcp add --name agent-project @"$HOME/.config/agentctl/private-mcp.json"
```

For a declarative full-set replacement during an upgrade, use `upgrade --mcp`.
Repeat `--mcp` for every server that should remain enabled:

```bash
agentctl upgrade --name agent-project \
  --mcp xcode \
  --mcp @"$HOME/.config/agentctl/private-mcp.json"
```

For Codex, agentctl reconciles its local MCP endpoint configuration after an
upgrade, after a live `mcp add` or `mcp remove`, and on later managed starts.
Changing definitions on a stopped container does not start it; reconciliation
is deferred until its next managed start. This writes only the private guest
URLs;
it does not initialize an MCP server or invoke an MCP tool. User-created or
user-modified Codex MCP entries are preserved rather than overwritten. The
ownership record is stored privately in
`~/.config/agentctl/codex-managed-mcp.json` and is included in upgrade state
backups. If an older container does not yet provide the synchronization
command, agentctl preserves its Codex configuration and prints the exact
`agentctl refresh` command needed to enable reconciliation.

For an Xcode beta definition, export `DEVELOPER_DIR` before the `run` command
and include it in the definition's `env_vars`. Export the variable again before
later `agentctl start`, `agentctl restart`, `agentctl mcp add`, or
`agentctl mcp remove` commands so the host relay can resolve it. A live
definition change restarts the shared relay and re-resolves environment-backed
values for every configured route.

The MCP port can be changed during an upgrade, or MCP support can be removed:

```bash
agentctl upgrade --name agent-project --mcp-port 48123
agentctl upgrade --name agent-project --disable-mcp
```

## Lifecycle and diagnostics

Managed relays are container-scoped background services and normally appear
with parent PID 1 after `agentctl` exits. Their process label includes the
container name, for example `agentctl-mcp-relay:agent-project`.

Relay log lines begin with an ISO-8601 UTC timestamp. The relay records request
lifecycle and sanitized HTTP outcomes, and prefixes every line written by a
stdio server to stderr with its definition name and PID. HTTP bodies, headers,
credential values, URL paths, and URL queries are not logged. Logs retain a
5 MiB current generation and one 5 MiB previous generation. Both files are
owner-only.

Use `agentctl mcp status` for a focused, read-only view of the host relay,
guest proxy, guest-to-host route, and up to five recent sanitized error events.
The latest retained stdio request timeout is shown separately so later errors
cannot hide its deadline or cancellation outcome.
It reports that server stderr occurred but directs you to the private relay log
for its contents. Historical errors do not make the command fail. Current
configuration or bridge-health problems do. A cleanly stopped container is
reported as inactive without being started and is not considered unhealthy.
The command never initializes a stdio server, invokes an MCP tool, or contacts
an HTTP upstream.

Use `agentctl doctor --host` for the authoritative mapping of relay PIDs,
containers, definitions, leases, sockets, host/guest route health, and relay
and guest-proxy log paths. It does not print log contents or probe HTTP
upstreams. Health checks do not initialize a server or invoke MCP tools. For a stopped MCP-enabled
container, `agentctl doctor --name agent-project` may temporarily start the
persisted relay, container, and guest proxy for its live checks, then restore
the stopped state.

Use `agentctl start`, `agentctl stop`, and `agentctl restart` for MCP-enabled
containers so host relay supervision follows the container lifecycle. During
shutdown the relay closes each stdio server's input first, then escalates to
`SIGTERM` and `SIGKILL` only if the server does not exit within the bounded
grace periods. If the lower-level `container stop` command is used,
`agentctl doctor --host`
highlights the relay left behind and suggests:

```bash
agentctl stop --name NAME
```

Upgrade can inspect and back up a stopped MCP-enabled container by temporarily
starting only its lazy host relay. It preserves the container's original
stopped state and does not initialize the configured MCP server.

## Related documentation

- [Unix-socket forwarding](unix-sockets.md)
- [Networking and Ollama connectivity](networking.md)
