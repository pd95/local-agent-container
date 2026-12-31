# Images

`agentctl build` manages the curated image set, timestamped snapshots, and
image-local dependency resolution.

## Curated images

The primary curated images are:

- `agent-plain`
- `agent-python`
- `agent-swift`

`agent-office` remains only as a legacy compatibility image.

Image naming convention:

- `DockerFile` -> `agent-plain`
- `DockerFile.<name>` -> `agent-<name>`

## Listing images

`agentctl images` shows each managed image with the creation time, total variant
size, platform, and abbreviated image ID reported by Apple's container runtime.

Use names-only output when feeding the result to another command:

```bash
agentctl images --raw
```

## Building images

Basic examples:

```bash
agentctl build
agentctl build --image agent-python
agentctl build --snapshot
```

Each successful build keeps the stable tag and also creates an immutable UTC
timestamp tag.

### Preinstalled runtimes

You can choose which runtimes are built into an image:

```bash
agentctl build --runtimes codex,claude --default-runtime claude
# Or install every runtime currently registered with agentctl:
agentctl build --runtimes all --default-runtime codex
```

Rules:

- if `--default-runtime` is omitted, the first runtime in `--runtimes` becomes
  the default
- `--runtimes all` expands to every manifest in `runtimes.d`, keeping `codex`
  first as the default unless `--default-runtime` is supplied
- `--default-runtime <name>` still works by itself for the single-runtime case

Image builds use the copied in-image `agent.sh runtime install ...` flow, so
runtime installation logic is shared with later in-container installs.

### Runtime startup implications

The image default runtime becomes `/etc/agentctl/preferred-runtime` in the built
image. `agentctl run` then uses that effective preferred runtime for:

- startup behavior
- auth replay
- local/online launch-mode decisions

### Custom Dockerfiles

If a custom local Dockerfile uses `FROM agent-python`, `agentctl build` resolves
the local dependency chain first.

### Direct build equivalent

Example for `agent-plain`:

```bash
container build -t agent-plain -f DockerFile .
```

Multi-runtime example:

```bash
container build \
  -t agent-plain \
  -f DockerFile \
  --build-arg AGENT_RUNTIMES=codex,claude \
  --build-arg AGENT_DEFAULT_RUNTIME=claude \
  .
```

## Refreshing vs upgrading

Use `refresh` when you want to update an existing container in place from the
same image family after pulling or rebuilding a newer local checkout.

Use `upgrade --image ...` when you want to recreate an existing container from a
different curated image.

In short:

- `refresh`: keep the same container and update managed files in place
- `upgrade`: recreate the container from its existing image or a different
  image and preserve user state

### Enable process reaping in an existing container

New containers created by `agentctl` use Apple's init process as PID 1 to reap
orphaned child processes. Update the host checkout and run the following command
to recreate an older container from its existing image.

```bash
agentctl upgrade --name my-project
```

The upgrade uses the normal backup flow and requires no image rebuild. Stopping
the old container clears the zombies that have already accumulated. The
recreated container reaps orphaned processes as they exit.

## Upgrade examples

Move a container from `agent-plain` to `agent-python`:

```bash
agentctl upgrade --name my-project --image agent-python
```

If you also want the new image's owned defaults restored into `~/.codex`, add:

```bash
agentctl upgrade --name my-project --image agent-python --overwrite-config
```

If the project directory moved on the host, update the bind mount at the same
time:

```bash
agentctl upgrade --name my-project --image agent-python --workdir /new/path/to/project
```

If you also want the recreated container to follow the new project name:

```bash
agentctl upgrade --name my-project --new-name my-project-renamed --workdir /new/path/to/project
```

If you want to test the new image or mount settings without touching the source
container, use copy mode:

```bash
agentctl upgrade --name my-project --new-name my-project-copy --copy --image agent-python
```

To preview the plan before recreating anything:

```bash
agentctl upgrade --name my-project --new-name my-project-renamed --workdir /new/path/to/project --dry-run
```

For a stopped source, dry-run reads container/image metadata and host
configuration without starting containers, creating temporary image containers,
or exporting the filesystem. Installed packages, runtimes, and features are
reported as not inspected; recovery details are determined during the actual
upgrade. Inherited SSH forwarding is shown, but the installed SSH client feature
is unknown until source state can be inspected. Explicit `--ssh` still previews
ensuring that feature is installed.

A missing managed MCP relay socket is normal while the source is stopped and
does not prevent the preview. Invalid user-managed sockets, workdirs, target
images, and published-socket conflicts still report configuration errors.

## What Upgrade Preserves

`upgrade` keeps the `/workdir` mount and named-container identity by default
while switching the image underneath the container.

Modern upgrades preserve broader user state, not just `~/.codex`. The state
transfer path includes:

- `~/.codex`
- `~/.config/agentctl`
- `~/.claude`
- `~/.claude.json`
- `~/.config/opencode`
- `~/.local/share/opencode`
- `~/.pi/agent`
- `~/.qwen`
- common shell startup files and history for `coder`, including `~/.profile`,
  `~/.bashrc`, `~/.bash_history`, and zsh/ash/sh equivalents

Before removing the source container, `upgrade` compares its preservable
installed-runtime state with the state archive. If any runtime state is missing
or reduced, the upgrade stops with a diagnostic and leaves the source container
available for inspection. Runtime path-enumeration failures likewise fail the
backup instead of producing a successful partial archive.

New containers and upgrades also persist an image baseline snapshot at
`/etc/agentctl/system-manifest.json`. That lets later upgrades compare against
the original image even if it is no longer present locally.

The stored baseline records:

- image package list
- installed runtimes
- installed features
- image default runtime
- image preferred/default effective runtime metadata

## Upgrade Behavior

Before recreation, `upgrade` summarizes OS packages that are absent from the
target image and reports how many missing top-level packages the recovery plan
will offer. It does not print the complete dependency-level difference by
default. Use `--package-details` when troubleshooting an upgrade to see that
full preflight inventory.

## Upgrade recovery

Each upgrade records a versioned recovery ledger in
`~/.config/agentctl/upgrade-recovery/`. It carries source package, runtime,
feature, and default `/opt/venv` Python-package intent through later upgrades,
including entries deferred during an earlier image transition.

When attached to a terminal, `agentctl upgrade` offers to restore compatible
items near completion. OS packages use the target repository's current version;
compatible Python packages use their captured version by default. For scripts,
use `--restore` to accept defaults, `--restore=all` to select every action
offered by the interactive `all` choice, or `--no-restore` to defer.
Resume later with:

```bash
agentctl upgrade restore --name my-project --interactive
agentctl upgrade restore --name my-project --status
agentctl upgrade restore --name my-project --history
agentctl upgrade restore --name my-project --dry-run
agentctl upgrade restore --name my-project --all-compatible
```

Status, history, dismissal, and restoration temporarily start a stopped container
using its managed MCP setup, then return it to its stopped state. A container
that was already running stays running. Startup, ledger read, and invalid-ledger
errors are reported separately from a missing recovery ledger.

`--dry-run` prints the saved plan without changing the container. If the
container is stopped, it reports that you must start it first; dry-run never
starts it automatically. Inspection and installation modes cannot be combined.
`--all-compatible` restores its default-compatible items without a prompt. To
permanently skip one item, use `agentctl upgrade restore --name my-project
--dismiss ITEM_ID`; use `--status` or `--dry-run` to obtain its item ID.

Selected DPKG packages are checked against APT metadata after one `apt-get
update`. Available requests are restored in one batched `apt-get install`
transaction. Unavailable names or locked versions remain failed, with a warning
identifying each request, but do not block the available subset. No package
replacement is guessed and no failed request is automatically dismissed.
Retries check availability again. Metadata update or inspection failures stop
the DPKG installation attempt instead of treating packages as unavailable.

Selected APK packages are passed to one `apk add` transaction. If a batch command fails after installing only some
packages, agentctl checks each requested package and records its individual
restored or failed state in the recovery ledger. For a failed DPKG transaction,
an already-installed dependency is considered restored only when it is also
marked as manually requested; locked recovery also verifies the exact captured
version. Each recovery attempt ends with restored, failed, and deferred counts
from the saved plan, including failures from earlier attempts. Follow-up messages
distinguish failed actions from deferred actions. For an unavailable request,
review the target repositories or explicitly dismiss the item if it is obsolete;
retrying an unchanged request may fail again.

After starting the replacement container, upgrade synchronizes managed tooling
and packaged defaults from the host before configuring features or restoring
state. Active user configuration and the image build-version marker are
preserved; the tooling-version marker is updated after synchronization succeeds.
This also applies when the target image was built by an older agentctl version,
so a separate refresh after upgrade is unnecessary. Synchronization failure
stops the upgrade before state restoration. If the source was already removed,
the failure reports the retained user-state archive path. Preserve that archive
before retrying; Remote Control is not restarted on an unrestored replacement.
Managed MCP relays remain leased during stopped-source inspection and backup,
then throughout replacement setup and restoration, so relays using temporary
credentials do not expire during tooling synchronization.
The upgrade releases its lease on completion or failure.

Successful container recreation still returns exit status 0 when recovery is
incomplete, but the final upgrade/copy message explicitly says `recovery
incomplete` and includes the failed/deferred counts. Standalone `upgrade restore`
returns status 1 if a selected action fails, after saving its results and
cleaning up its temporary startup. Successful selected actions return 0 even
when unselected failures remain in the saved plan. Inspection returns 0 when
the inspection succeeds; operational errors return nonzero.

If target inspection fails after recreation, the latest source inventory can
be saved without a matching plan. This can happen even when an earlier plan
exists. In either case, `--status` reports that the latest inventory needs a
plan. Run `agentctl upgrade restore --name my-project --replan` on the
replacement to build it from that inventory and the current container's
manifest. Then use `--status` to review it. For selectable actions, use
`--interactive` to choose items or `--all-compatible` to accept defaults.
If you pass `--restore-version-policy` when replanning, pass the same policy
when restoring.

Tagged APK packages require confirmation when their repository is absent from
the target. Use `--restore=all` during upgrade to authorize repository changes
and their dependent packages. In the interactive menu, select the repository
and dependent packages individually or enter `all` to authorize every selectable
action. Plain `--restore`, `--all-compatible`, and pressing Return select the
recommended actions. Incompatible entries and entries that require manual
recovery remain in the recovery plan. Known Alpine edge repository tags can be
reconstructed. Unknown tags remain manual recovery items.

The version policy controls package restoration:

- `mixed` (the default) uses the target repository's current OS-package
  versions and, when compatible, restores the captured `/opt/venv` lock.
- `latest` installs requested Python packages at their current available
  versions.
- `locked` makes a best-effort request for captured OS-package versions and
  restores the captured Python lock. It can fail when the target repository no
  longer provides a recorded version.

Repository recovery is limited to the target package manager: APK repositories
are incompatible with Debian targets, and APT sources are incompatible with Alpine
targets. This also applies to actions inherited from earlier upgrades. Saved
repository actions are checked again before writing target configuration.

Custom repositories are recorded without credentials and require explicit
authorization before they are enabled. Package-manager transitions retain OS
items as pending rather than guessing a cross-distribution package mapping.
The backup image remains the recovery path for arbitrary filesystem state.

When a stopped container cannot start, upgrade can capture its exported
filesystem. This records a partial package inventory. With `--no-backup`,
agentctl warns before removing the source because there will be no backup image
for filesystem recovery.

For offline Python recovery, `upgrade restore --status` lists the distributions
found under `/opt/venv`, their versions and whether a `REQUESTED` marker was
present. The export cannot verify the interpreter version or produce an exact
package lock. Compare the inventory with project requirements and any retained
backup before reinstalling packages manually. APT source configuration also
requires manual review after offline capture.

When only manual or incompatible items remain, `upgrade restore` directs you to
`--status`. Use `--interactive` when the plan still has selectable items.

Compatible missing runtimes and features are preselected in the recovery menu;
they are installed only when the user accepts or explicitly selects them.

If the current preferred runtime is not available after the upgrade, `agentctl`
warns and drops the stale user override so the recreated container falls back to
the target image default instead of keeping a broken preference.

## Legacy Upgrade Caveats

For older source containers that do not support the modern `agent.sh state`
contract, `upgrade --no-backup` is rejected.

In that case, keep the backup image enabled so the original container
filesystem can be recovered if needed.

## Backup Image Rescue

Use `rescue` to temporarily inspect an upgrade backup image without refreshing
it or mounting the current workdir:

```bash
agentctl rescue --image agent-my-project-backup-20260516113757
```

By default, `rescue` creates a temporary container, opens `/bin/sh` as root, and
removes the container when the shell exits. Use `--cmd` for a single command:

```bash
agentctl rescue --image agent-my-project-backup-20260516113757 --cmd sh -lc 'cat /etc/agentctl/smoke-marker'
```

Use `--keep --name NAME` when you want to leave the rescue container running for
multiple inspection commands:

```bash
agentctl rescue --image agent-my-project-backup-20260516113757 --name recover-my-project --keep
```

For a fuller recovery checklist, runtime state counting, and restore examples,
see [rescue.md](rescue.md).

## Local image references after an Apple runtime upgrade

Apple container can retain an older short-name image alongside a newly built
registry-qualified image, for example `agent-plain:latest` and
`docker.io/library/agent-plain:latest`. Its short-name lookup may select the older
image through a retained local-build annotation.

Agentctl uses the exact registry-qualified local reference when image metadata
identifies one for the requested repository and tag and that exact reference is
present. This applies to run/upgrade image selection, timestamp tagging, and local
base images in dependent builds. Explicit registry references and pinned tags
remain explicit; images available only under legacy short names remain usable.
Existing images and containers are preserved. Dependent builds use a temporary
DockerFile with the resolved base reference and preserve its DockerFile-specific
ignore rules; repository DockerFiles stay intact.

Build failures stop before tagging the old image or building dependent images,
and return the failed build's exit status. Check the build error before retrying;
a successful timestamp tag alone does not mean an image was rebuilt.

## Snapshots, Rebuilds, and Cache

Snapshot and rebuild options:

- `--snapshot`: add a new timestamp tag without rebuilding
- `--rebuild`: rebuild without Dockerfile layer cache
- `--pull-base`: refresh upstream base tags before build
- `--refresh-base`: delete the base image first to force a refetch

Notes:

- `--rebuild` does not pull newer upstream `FROM` tags by itself
- use `--pull-base` when you want newer remote base image content
- use `--snapshot` when you only want an immutable tag for the image you
  already have locally

## Image Management

```bash
agentctl images
agentctl images --latest
agentctl images prune --keep 1 --dry-run
agentctl images rm --image agent-custom --dry-run
```

- `agentctl images prune`: remove old timestamp tags while keeping stable tags and
  every tag whose immutable digest is used by an existing running or stopped
  container
- `agentctl images rm --image <name>`: explicitly remove an image family
  entirely; unlike pruning, this command does not protect container-referenced
  images

Pruning fails without deleting anything when agentctl cannot verify container
or image digest metadata. After the last container using a retained digest is
upgraded or removed, a later prune can remove those old timestamp tags.

## Image-Owned and Active Configuration

The curated images carry image-owned defaults used by `refresh`,
`reset-config`, and runtime adapters, including:

- `/etc/agentctl/codex/config.toml`
- `/etc/agentctl/codex/local_models.json`
- `/etc/agentctl/image.md`
- `/etc/agentctl/image-version`
- `/etc/agentctl/tooling-version`
- `/etc/agentctl/claude/settings.json`

`agent.sh system manifest` (and therefore `agentctl system-manifest`) exposes
the two version markers as `image_version` and `tooling_version`. Images that
predate version tracking report `unknown`.

The global `AGENTS.md` guidance inside the image points at the image-owned
metadata file instead of storing mutable user state inside `~/.codex`.

Host-side baselines use the same runtime grouping:

- `defaults/codex/`
- `defaults/claude/`
- `defaults/opencode/`
- `defaults/qwen/`
- `defaults/pi/`

These files are tracked and provide working starting points. Personal defaults
belong in the ignored `defaults.local/<runtime>/` overlay. A file there replaces
the tracked file with the same name during image builds and `agentctl refresh`.
For example:

```bash
cp defaults/codex/config.toml defaults.local/codex/config.toml
# Edit defaults.local/codex/config.toml, then rebuild the desired images.
agentctl build
```

Additional Codex `*.config.toml` profiles placed in
`defaults.local/codex/` are included as image defaults. Avoid putting auth
tokens or other secrets in either defaults directory: image layers and
container defaults are not secret storage.

Image-owned defaults and active runtime configuration are separate layers:

- `defaults/<runtime>/` contains the repository's tracked baseline.
- `defaults.local/<runtime>/` contains ignored host-local overrides of that
  baseline.
- `/etc/agentctl/<runtime>/` contains the resulting image-owned baseline inside
  a container.
- Runtime home directories such as `/home/coder/.codex/` contain the active
  user configuration read by the runtime.

`agentctl refresh` updates the image-owned baseline in `/etc/agentctl`, but
deliberately preserves existing active configuration under `/home/coder`. For
example, after changing `defaults.local/codex/gemma.config.toml` and refreshing
an existing container, Codex continues to read the existing
`~/.codex/gemma.config.toml` until the Codex configuration is reset or that
single file is replaced manually.

One local-model launch migration is an exception: Codex removes the old
`model_context_window = 131072` line from active `gpt-oss`, `qwen`, and `gemma`
profiles, including edited copies. Other context overrides are preserved.
The local model catalog uses the smaller of Ollama's advertised context length
and a configured `num_ctx` when both are available.
When Ollama reports a thinking capability without supported controls, Codex
records the capability but does not offer guessed reasoning effort levels.

To replace the active configuration with the refreshed defaults, use one of:

```bash
agentctl run --name <container> --reset-config --cmd true
agentctl runtime reset-config codex
```

For Codex, resetting replaces the managed `config.toml`, default
`*.config.toml` profiles, `local_models.json`, and `AGENTS.md`. It may remove
custom profiles, MCP servers, providers, local model metadata, and the runtime
preference, so use it deliberately. If only one profile changed, copying that
file from `/etc/agentctl/codex/` to `~/.codex/` avoids resetting unrelated
configuration.

The related `upgrade --overwrite-config` option performs this reset while
recreating a container from another image. It is not an option for the
in-place `refresh` command.

OpenCode, Qwen Code, and Pi normally generate their Ollama provider settings at
runtime because the endpoint and selected model can vary. Their tracked folders
are therefore intentionally empty. Optional local defaults use these filenames:

- `defaults.local/opencode/opencode.json`
- `defaults.local/qwen/settings.json`
- `defaults.local/pi/models.json`

Builds place supplied files in the matching `/etc/agentctl/<runtime>` directory;
refresh deploys them to that image-owned baseline in existing containers. Qwen
Code and Pi merge their
launch-time model and endpoint into user configuration. OpenCode uses an
existing configuration unchanged, so a local OpenCode default should use a
portable endpoint such as `http://host.container.internal:11434/v1` unless a
fixed endpoint is intentional.

## Related docs

- [runtimes.md](runtimes.md)
- [bootstrap.md](bootstrap.md)
