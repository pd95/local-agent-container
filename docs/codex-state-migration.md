# Codex state migration and consolidation

**Technical design, December 10, 2026**

agentctl captures portable state bundles, plans source-specific path mappings, and merges whole stores for the supported Codex schemas. The migration preserves rollout and attachment bytes. It updates operational SQLite metadata and carries the history projections with the original offset values. Use Codex App Server to verify history and restore the verified bundle into a fresh container before switching to it.

## Supported targets

| Target Codex CLI | State migration | History migration | Indexed history |
| --- | --- | --- | --- |
| 0.175.0 | 64 | 9 | Paginated |
| 0.179.0 or 0.180.0 | 64 | 11 | Legacy, paginated or both |

Each source must match both of the target's SQLx migration and SQLite schema fingerprints. Migration numbers alone are insufficient. The two newer releases share the same pair, so their histories can be combined. A backup may have `codex_version: null` and individual threads may retain earlier producer versions. The plan selects the exact binary version for native verification and restore. The tool rejects mixed schema pairs and does not upgrade a database in place.

The original design and measurements below describe [Codex 0.175.0](https://github.com/openai/codex/releases/tag/rust-v0.175.0).

## 1. agentctl architecture

| Area | Verified behavior | Reuse or change |
| --- | --- | --- |
| State discovery | `agent.sh state export` collects shell files, `.config/agentctl`, and paths enumerated by installed runtime adapters. The Codex adapter selects immediate entries under `~/.codex` except `packages`. The legacy host fallback enumerates the default `.codex` tree and skips packages, sockets, and directory entries. | Retain adapter ownership of discovery. Give portable capture an explicit runtime, state profile, and effective Codex and SQLite roots. [Guest state contract](../agent.sh#L836) · [Codex adapter](../runtimes/codex.sh#L1577) · [Legacy backup](../agentctl#L4740) |
| State tar | The internal `container-state.tar` is an independently extractable, home-relative tar. Upgrade stages it under a temporary directory. The tar can carry rollouts, SQLite databases and sidecars under `.codex`, as well as auth, logs, configuration, shell state, and unrelated runtime state. It has no required capture manifest. | Reuse the guest transport and extraction paths. Offer durable, scoped bundles with a sidecar manifest and an explicit consistency level. [Guest export](../agent.sh#L962) · [Upgrade capture](../agentctl#L11126) |
| Backup image | Upgrade can also export a managed container filesystem, handle raw tar or an OCI layout, and build a bootable backup image from the resulting rootfs. `rescue` starts a temporary container from that image and can stream a selected archive out. Mounted state needs an independent capture or an explicit completeness check. | Support these images and exported rootfs files as legacy inputs. Recover selected content using existing OCI/export handling or the rescue lifecycle. The documented history-only extraction example selects JSONL/index paths and omits the SQLite stores required for paginated migration. [Backup-image build](../agentctl#L974) · [Rescue](../docs/rescue.md#recover-codex-state) |
| Restore | The host upgrade restore clears several runtime/configuration locations, then calls `agent.sh state import` with stdin or uses a legacy tar fallback. Guest import is replacement-oriented and preserves image-owned Codex packages. Current Codex verification compares history lines, index lines, and session file counts. The `upgrade restore` subcommand applies saved recovery actions. | Factor out tar transport, ownership repair, and state installation. Add a scoped replacement operation for a verified Codex bundle and retain whole-state restore semantics for upgrades. [Host restore](../agentctl#L4514) · [Guest import](../agent.sh#L985) · [Count checks](../agentctl#L4602) · [Recovery restore](../agentctl#L12200) |
| Upgrade and runtime versions | Upgrade recreates a container from a selected image. `upgrade --copy --new-name` retains the source and skips the full backup image. The recovery ledger records system inventory and image provenance. Regular Codex install/update follows the standalone installer and updater. There is no documented agentctl arbitrary Codex version flag. The underlying installer accepts a release selector, and a pinned image/artifact can be verified with `codex --version`. | Reuse image selection and disposable copy orchestration. For normalization, use a pre-provisioned binary with an expected version and digest. Keep the runtime binary pin independent of the recovery ledger's package version policy. [Upgrade interface](../agentctl#L2880) · [Recovery capture](../agentctl#L11600) · [Runtime installation](../runtimes/codex.sh#L1065) · [Pinned upstream installer](https://github.com/openai/codex/blob/rust-v0.175.0/scripts/install/install.sh#L99) |
| Mounts and isolated runs | `run` and `create` mount one host workdir at `/workdir`, can make that mount read-only, and support a separate home mount for new containers. The CLI supports socket mappings, temporary runs, and stdio execution. Upgrade has dedicated logic for the workdir and sockets. The extra-mount parser currently reduces entries to source and destination. | Add repeatable directory bind mounts carrying source, guest destination, and read/write mode. Use the same representation for create, run, inspect, and upgrade. Keep the socket path separate. Reuse `run --temp`, `exec --stdio`, and rescue as appropriate. [Run options](../agentctl#L2695) · [Mount inspection](../agentctl#L1087) · [Upgrade recreation](../agentctl#L10609) · [Stdio execution](advanced-container-usage.md#bridge-stdio-protocols-into-a-container) |

Existing backups are **potentially sufficient inputs** for a default-home installation when they contain the full rollout trees, both core databases with any required WAL data, and all referenced files. They need independent provenance and consistency checks. On the running upgrade path, the state tar is captured before the container stop, while the full image export normally follows the stop. The fixed default-home selectors can miss separate database roots, volumes, or custom configuration. Existing recovery metadata gives useful inference about the source environment. Add a portable manifest for source identity, effective state roots, version evidence, and snapshot integrity without invalidating existing backups. [Capture order](../agentctl#L11126) · [Export extraction](../agentctl#L4427)

## 2. What Codex 0.175.0 stores

### Observed in this container

The inspection used a read-only filesystem binding for the active state. SQLite queries ran against scratch copies of the primary databases and their corresponding WAL files, with a file-stability check around the copy. Rollout inspection read the first record and inspected its structure. The table reports aggregate metadata from a live sample. Production capture needs a consistent snapshot across files and databases.

| Area | Observation |
| --- | --- |
| SQLite location | The managed Codex home contained `state_5.sqlite`, `thread_history_1.sqlite`, `goals_1.sqlite`, `memories_1.sqlite`, `queue_1.sqlite`, and `logs_2.sqlite`. The state, thread-history, and log databases had nonempty WALs. |
| Migrations and integrity | The maximum applied SQLx migrations were **64** for state, **9** for history, and **2** for each of the other four databases. `PRAGMA user_version` returned **0** in each. Both core scratch databases passed SQLite `quick_check` and had zero reported foreign-key violations. |
| Indexed conversations | **244 paginated threads** across three working directories, with **243 unarchived and one archived**. There was one history projection row per thread, **3,858 turns**, and over **56,000 items**. Recorded producer versions included **0.116.0** and **0.175.0**. |
| Rollout files | **69 plain JSONL** and **175 Zstandard-compressed JSONL** rollouts. All 244 first records declared paginated history and matched their indexed thread and archive status after resolving compressed siblings of canonical paths. |
| Relationships and projects | The state DB held **97 spawn edges**, **two attached thread records**, and **one thread section**. Three rollout headers carried a `history_base` reference. The `projects`, `project_roots`, and `thread_attachments` tables existed and were empty. |

`history.jsonl`, `session_index.jsonl`, configuration, logs, auth state, and shell snapshots also coexist in the home. The adapter would select those entries as well as the observed core databases and rollouts. The versioned history bundle should be narrower. The current host-managed backup-image process was traced in source. The guest tar contract was also exercised with a disposable mixed-history fixture, including byte-for-byte checks for the archived and active rollouts and SQLite files after guest import. The focused macOS test in the verification section exercised Apple Container backup image creation and extraction. Representative existing backups still need coverage.

### Verified from the pinned upstream implementation

- **Metadata and location.** `state_5.sqlite` stores thread UUIDs, absolute selected rollout paths, cwd, archive status and timestamps, history mode, titles and names, ancestry-related fields, sections, projects, and related tables. Codex can put SQLite files outside `CODEX_HOME` via `sqlite_home` or `CODEX_SQLITE_HOME`, subject to managed configuration. Discover both roots and identify schemas from required tables, columns, and SQLx migrations/checksums. A filename or `user_version` alone is insufficient. [SQLite runtime](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/state/src/sqlite.rs) · [State migrations](https://github.com/openai/codex/tree/rust-v0.175.0/codex-rs/state/migrations) · [Core config](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/core/src/config/mod.rs)
- **History and offsets.** `thread_history_1.sqlite` projects turns, items, realtime items, and a per-thread continuation position. Turn start/end offsets and projection cursors refer to the decoded JSONL byte stream. A paginated header can inherit a prefix from another rollout using a rollout ID, ending ordinal, and byte offset. Revert can select a new physical rollout ID while keeping the thread UUID. The selected path in SQLite is authoritative for an indexed paginated thread. Compression lookup can resolve a canonical `.jsonl` path to its `.jsonl.zst` sibling. [History migrations](https://github.com/openai/codex/tree/rust-v0.175.0/codex-rs/state/thread_history_migrations) · [History position](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/protocol/src/protocol.rs#L3572) · [Rollout resolution](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/thread-store/src/local/thread_rollout_resolver.rs) · [Compression](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/rollout/src/compression.rs)
- **Legacy and paginated coexist.** New local threads default to paginated mode in this release. Legacy rollouts remain readable, and background paginated rollout migration is disabled by default. Recent versions can contain histories in either mode, regardless of the installed binary version. Confirm the mode from both metadata and the rollout. [Local thread store](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/thread-store/src/local/mod.rs#L580) · [Feature defaults](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/features/src/lib.rs#L1624)
- **Archive lifecycle.** Archive and unarchive move managed rollout files, update path and archive metadata, and can act on related descendants. Keep existing active/archived placement and timestamps during migration. A portable export needs its own format. [Archive implementation](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/thread-store/src/local/archive_thread.rs) · [Unarchive implementation](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/thread-store/src/local/unarchive_thread.rs)
- **Additional state.** Project roots and thread project membership are explicit in the state DB. Thread attachments and any referenced blobs need format-specific validation when present. Queue, goals, memories, recent input history, logs, and account state have independent migration policies. An initial history profile should preserve conversation data and metadata, leave queued execution inactive, and disclose excluded adjunct state in the plan. [Projects schema](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/state/migrations/0049_projects.sql) · [Attachments schema](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/state/migrations/0055_thread_attachments.sql) · [Database families](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/state/src/sqlite.rs#L50)

## 3. Supported Codex interfaces

| Interface | Verified semantics and intended use |
| --- | --- |
| `codex resume --all`, `resume ID -C DIR`, `fork ID -C DIR`, `[tui] resume_cwd = "current"` | The installed CLI exposes the selectors and cwd flag for resume/fork. `--all` broadens the picker across cwd filters. Explicit `-C` and the TUI setting control the cwd used when opening a thread. A fork creates a new thread. An invocation-level cwd override is insufficient for durable project reassignment across a history collection. [Pinned CLI](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/cli/src/main.rs) · [TUI cwd resolution](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/tui/src/session_resume.rs) |
| `codex archive ID`, `codex unarchive ID` | Both commands accept UUID or session name. Both round-tripped a disposable paginated fixture thread. Reserve them for a lifecycle smoke test on a copy, since they change archive state and timestamps. [Pinned CLI](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/cli/src/main.rs) |
| `codex migrate-rollouts --json` and `--apply --json` | Reports or converts eligible legacy rollouts within one Codex home. `--thread` selects IDs. The offline fixture reported three eligible histories, converted two selected threads including an archived one, and later reported those two as already paginated. Source/archive membership and the synthetic user text agreed before and after. Report-only left the fixture file hashes unchanged. Run both modes in a disposable home because startup behavior and configuration vary by version and invocation. [CLI implementation](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/cli/src/migrate_rollouts.rs) · [Conversion implementation](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/thread-store/src/local/rollout_migration.rs) |
| App Server `thread/list`, `thread/read`, `thread/turns/list`, `thread/items/list` | Use local JSON-RPC over stdio. Page active and archived results separately and select provider/source filters deliberately. An empty provider list includes all providers. Default source filtering and hidden attached threads make a single default list insufficient. The cwd filter is exact. In the fixture, paged items exposed paginated messages and legacy full `thread/read` exposed legacy messages. Compare those separately and reconcile with raw store inventory. [Pinned protocol](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/app-server-protocol/src/protocol/v2/thread.rs) · [App Server docs](https://developers.openai.com/codex/app-server) |
| App Server `thread/resume`, `thread/fork`, `thread/inject_items` | Offline `thread/resume` opened a synthetic paginated thread with the same ID and an explicit new cwd without starting a model turn. The indexed cwd persisted after shutdown, while the initial rollout header retained the source cwd. The protocol also supports experimental resume from in-memory Responses history or rollout path, experimental fork from a path, and appending model-visible items. The pinned request registry lacks bulk thread import with preserved IDs, lifecycle, timestamps, graph, and history projections. [Pinned request registry](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/app-server-protocol/src/protocol/common.rs) · [Resume and fork parameters](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/app-server-protocol/src/protocol/v2/thread.rs#L365) |
| App Server `project/import`, `project/list` | The pinned protocol exposes experimental project APIs. `project/import` takes roots, metadata, an idempotency key, and optional **existing** thread IDs. In the fixture it created a project, assigned an existing thread visible through the `projectId` list filter, and returned the same project on a repeated call. This is a candidate for building project associations after state installation. Desktop behavior remains open. [Project protocol](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/app-server-protocol/src/protocol/v2/project.rs#L104) · [Project persistence](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/state/src/runtime/projects.rs#L153) |

Upstream reports supply useful failure fixtures. Issue #47087 asks for supported cross-platform import and includes a reported paginated recovery where a selective SQLite merge exposed many more descendants than rollouts alone. Discussion #46461 is a Windows profile migration report on older Codex. Issue #46766 documents stale archive-path failures, and #28868 reports trouble with symlinked cold archive storage. These are user reports. Use fixture and release-specific results to decide compatibility. [Cross-platform request](https://github.com/openai/codex/issues/47087) · [Profile migration](https://github.com/openai/codex/discussions/46461) · [Stale archive path](https://github.com/openai/codex/issues/46766) · [Cold storage](https://github.com/openai/codex/issues/28868)

## 4. Third-party tooling

| Tool and inspected revision | Evaluation |
| --- | --- |
| `codex-migrate` 1.0.8 | Strong reference for workspace prefix matching, import planning, collision reporting, transactional backups, rollback, and validation. The scanner accepts files whose extension is `.jsonl`, so it would omit the 175 compressed rollouts in the observed home. Its writer upserts `state_5.sqlite` thread rows and the index. It has no corresponding paginated projection, offset, or rollout-lineage handling. Keep it out of the migration execution path for this target. [Scanner](https://github.com/ChenglongLi777/codex-migrate/blob/37f5300c15447921baf3b98d8ef09d07a3a60008/src/scanner.rs#L63) · [SQLite writer](https://github.com/ChenglongLi777/codex-migrate/blob/37f5300c15447921baf3b98d8ef09d07a3a60008/src/sqlite_adapter.rs#L86) · [Merge planner](https://github.com/ChenglongLi777/codex-migrate/blob/37f5300c15447921baf3b98d8ef09d07a3a60008/src/merge.rs) |
| `codex-session-migration-skill` | Python workflows for transfer bundles, selective rebind, index recovery, and rollback. The scripts center on JSONL, the session index, and `state_5.sqlite` thread metadata. Its Desktop notes are useful for a discoverability test matrix. The inspected implementation provides no validated 0.175.0 paginated projection migration. [Scripts and Desktop notes](https://github.com/ColinKiiim/codex-session-migration-skill/tree/6dd2a4220143c0b9969494d9572832a968df2382) |
| `session-migrate` | Selects sessions into handoff bundles and installs rollout files and shell snapshots. It includes matching index and history lines for review. Useful for understanding a file handoff or legacy fixture. It lacks the paired SQLite and rollout migration required here. [Codex bundle implementation](https://github.com/mkiiim/session-migrate/tree/918ef40d4bc94f0707962c8171100cb5221aa821/codex) |
| `Codex-Session-Manager` | Tauri tool with Desktop-oriented repair checks, rollout and index inspection, and `state_5.sqlite` and global-state backup logic. Useful for Desktop troubleshooting cases. Its inspected state repair paths lack a demonstrated merge of paginated history and physical lineage. [Rust implementation](https://github.com/fengchenzxc/Codex-Session-Manager/blob/724c8bc391634b2d83f09e4cf0cc5147894ae2d0/src-tauri/src/lib.rs) |

This compatibility assessment comes from source inspection and the observed storage layout. Third-party runtime tests remain pending. Consider integrating a future upstream importer or third-party release only after it passes the same schema, dependency, content, and lifecycle tests as the adapter.

## 5. First implementation

The state CLI runs wherever agentctl is available with Python 3.11 or newer. Native verification also uses a trusted Codex binary matching the plan's target version. The inspector defaults to aggregate JSON. Use `--show-paths` for a private report of the original working directories, their conversation and archive counts, and the explicit project roots. Inspect each source this way before choosing mappings.

```bash
agentctl state inspect --codex-home ~/.codex --redact --json
agentctl state inspect --image agent-project-b-backup-YYYYMMDDHHMMSS --json
agentctl state backup --name agent-project-a --out sources/project-a.tar
agentctl state backup --image agent-project-b-backup-YYYYMMDDHHMMSS --out sources/project-b.tar
agentctl state backup --codex-home ~/.codex --out sources/macos-native.tar
agentctl state extract --archive sources/project-a.tar --out sources/project-a
agentctl state inspect --source sources/project-a.tar --json

agentctl state migrate plan --manifest migration.json --out migration.plan.json
agentctl state migrate apply --plan migration.plan.json --dry-run --json
agentctl state migrate apply --plan migration.plan.json
agentctl state migrate verify --plan migration.plan.json --native --json

agentctl create --name agent-unified --image agent-python --workdir "$PWD/unified-workspace" \
  --mount "$PWD/project-a:/mnt/projectA:rw" --mount "$PWD/project-b:/mnt/projectB:rw"
agentctl state restore --name agent-unified --plan migration.plan.json --dry-run
agentctl state restore --name agent-unified --plan migration.plan.json
agentctl refresh --name agent-unified
agentctl run --name agent-unified --runtime codex --online \
  --cmd codex -c 'tui.resume_cwd="session"' resume --all --include-non-interactive
```

For a new conversation, choose its project directory at launch. The managed Codex launch defaults to `/workdir`, which is the container's primary mount. To start in another mounted project, use its guest path.

```bash
agentctl run --name agent-unified --runtime codex --online \
  --cmd codex -C /mnt/projectA
```

For a migrated conversation on Codex 0.180.0, check the directory before
continuing. In a two-project test, the local TUI with
`tui.resume_cwd="session"` opened the mapped directory. The TUI connected to
a shared App Server with `--remote` reopened the same fork in its historical
`/workdir` and updated the indexed cwd, even with that setting. An explicit
`-C` preserved the mapped directory. Use the thread ID and the guest path
from your migration plan when resuming through a shared server.

```bash
codex resume --remote unix:///path/to/server.sock THREAD_ID -C /mnt/projectA
```

The resumed fork kept its ID and inherited turns. A rollout's `history_base`
can point to an archived ancestor, which may itself depend on an earlier
rollout. Preserve the full chain when backing up or restoring a fork.

To choose from the current host directory, run `agentctl run --name agent-unified --online --project-cwd` from inside a mounted project. Agentctl uses the longest matching project mount and carries any subdirectory into the guest. An explicit project mount wins a tie with `/workdir`. If two project mounts match equally, choose the guest path explicitly. This launch sets the process directory for the new conversation and passes `tui.resume_cwd="session"` to Codex. The local picker followed the saved directory in testing. For shared-server resume on 0.180.0, use the explicit `-C` example above. Refresh any container created from an image built before `--project-cwd` was added. This includes a newly created restore target using that image.

Stop all writers before capture. For `--name`, stop the managed container first. For a native home, close Codex clients and daemons that use it. The tool checks file stability across the capture window and replays SQLite journals in scratch. The portable tar includes `manifest.json`, rollout trees, attachments, index, and the two core database families where present. Treat the tar as private conversation data. General upgrade backups and source originals remain available for recovering auxiliary state.

Capture and migration check inherited rollout paths and referenced byte boundaries. They also decode compressed rollouts to the end of each stream. This requires Python's Zstandard module, a discoverable `libzstd`, or the `zstd` command on PATH. The read-only inspector can still report its inventory and flag the unavailable decoder.

Use `--source` for an older home-relative state tar, extracted backup, or portable bundle. Supply `--original-codex-home` when an older capture lacks that boundary and must become a native migration input. Set `--sqlite-home` for an external database location that the tool cannot infer from the native CLI configuration. Pass `--codex-bin` to query a trusted alternate or Desktop-bundled binary. Managed image capture reads the default-home files through the rescue lifecycle. Back up additional mounted or separately configured homes through their explicit source paths.

A versioned manifest names immutable portable sources, source-specific path rules, an empty target, its guest Codex home, and the pinned Codex version. Use paths relative to the manifest for host-side inputs and guest-absolute paths for operational metadata. Configure the corresponding guest mounts at creation. Use whole bundles with completed metadata backfill and the [supported pair](#supported-targets). Each indexed rollout must match its thread and history mode. Paginated histories require their projections and valid decoded byte boundaries. A legacy thread is read from its rollout without converting it. The importer rejects UUID and file conflicts, preserves existing project IDs, and assigns each unassigned thread to the longest matching prefix in its own source's mapping.

```json
{
  "schema_version": 1,
  "runtime": "codex",
  "sources": [
    {
      "id": "container-a",
      "path": "sources/project-a.tar",
      "path_mappings": [
        {"from": "/workdir", "to": "/mnt/projectA"},
        {"from": "/workdir/.worktrees/docs", "to": "/mnt/projectA-docs"}
      ]
    },
    {
      "id": "container-b",
      "path": "sources/project-b.tar",
      "path_mappings": [{"from": "/workdir", "to": "/mnt/projectB"}]
    },
    {
      "id": "macos",
      "path": "sources/macos-native.tar",
      "path_mappings": [{"from": "/Users/example/dev/projectA", "to": "/mnt/projectA"}]
    },
    {
      "id": "linux",
      "path": "sources/external-linux.tar",
      "path_mappings": [{"from": "/home/example/dev/projectA", "to": "/mnt/projectA"}]
    }
  ],
  "target": {
    "base": "empty",
    "output": "migration-target",
    "guest_codex_home": "/home/coder/.codex",
    "codex_version": "0.180.0"
  },
  "policies": {"conflicts": "error", "configuration": "target"}
}
```

The plan records source hashes, effective mappings, and expected counts. Its `mapping_summary` reports the total and archived conversation counts and the explicit project-root count for each source mapping, including mappings that matched zero records. Counts follow the longest matching prefix. Its source and output paths are relative to the saved plan, so the plan and bundles can move together between the migration environment and the Mac if they keep the same layout. `plan` and `apply --dry-run` use disposable staging and leave production untouched. `apply` writes `codex-state.tar` into the configured output directory and verifies any artifact from a repeated apply. Changed inputs or decisions require a new plan. Mount paths must be provisioned in the target before native resume. Selective migration can add source-local thread IDs, project IDs, cwd prefixes, and archive filters once dependency closure is available.

`verify` checks the bundle against the staged plan. Rollout and attachment hashes must match exactly. SQLite files can have different layouts when their schemas and stored records agree. The JSON result reports `verification: "structural"` for those checks and `verification: "native"` when the same invocation also completes App Server verification. The existing `verified` flag indicates that the structural checks passed.

`verify --native` compares complete legacy turns from `thread/read` and cursor-paginated turns and items for paginated threads by ID and reports the checked conversations in `native_threads_verified`. It checks that the database-only active and archived lists retain the same thread IDs as the sources and that the target's cwd and project filters return the corresponding threads, including noninteractive sources. `native_listed_threads` counts results from that compatibility listing. `native_indexed_unlisted_threads` counts indexed conversations absent from that listing whose metadata and history were still checked by ID. `native_signed_out_list_threads` comes from the separate default signed-out query, which can also scan rollouts. Codex uses the creator IDs recorded on account-scoped threads when filtering the resume picker. The inspector reports a matching-account warning when a creator ID is present and an informational diagnostic when the scope marker has no creator IDs.

Run native verification in an isolated migration environment before production cutover. Restore independently rechecks the bundle structurally and streams the files through the guest state transport. It can run on a host without Codex App Server, and its success reports structural verification. Archived threads remain archived. To resume one, use `codex unarchive THREAD_ID` in the restored home first.

`restore --dry-run` checks that the target exists and is stopped without starting it or taking service locks. It also checks Remote Control registration, active managed MCP leases, and published socket paths. The JSON result reports `destination_preflight: "host"` and lists the guest checks still pending. Actual restore rechecks the destination, then starts it to check the Codex version, Codex and SQLite homes, existing history, and running Codex processes. It requires a fresh target with the exact Codex version from the plan. The guest checks the version against the checksummed transfer before publishing the history. The guest verifies the transfer and checks the target again at publication. If the container already has a Codex home with configuration or credentials, restore retains that previous home in a private rollback directory.

For a stopped managed MCP target, restore validates the socket mapping and private registry. It starts a temporary host relay for the socket mount, runs the scoped import, then stops the container and relay. The guest proxy and Codex configuration sync wait for a normal start. If relay state already exists, use `agentctl doctor --host` to inspect it before retrying. Named backups read the stopped filesystem or mounted home directly.

## 6. End-to-end workflow and architecture

1. **Capture immutable inputs.** Keep original backup images, raw archives, and native snapshots. For a new capture, stop all writers to the relevant Codex home, including Desktop/App Server and Remote Control where applicable, and preserve the prior lifecycle state. Capture the files and database journals as a unit. Checkpoint or create standalone SQLite copies on staging. Treat an existing capture of unknown consistency as unproven until validated. An online SQLite snapshot of one DB alone cannot synchronize rollouts and other databases.
2. **Extract and inventory.** Read agentctl home-relative tar, raw rootfs/OCI backup, or external home with the same portable source abstraction. Validate archive member paths and links before extraction. Read only recognized entries, reject traversal and special-file writes, retain unknowns in the immutable original, and report omissions. A versioned bundle manifest should record the capture method and consistency, container/image ID when known, OS/architecture, runtime binary version and hash when available, original homes and guest roots, schema fingerprints, and member checksums.
3. **Provision migration mounts.** Bind the source directory read-only, a scratch workspace writable, and a fresh output directory writable in a dedicated temporary container. Provision project mounts with their final guest paths before native verification. Define directory bindings once and have upgrades round-trip their access modes. Run the worker offline with a controlled configuration and a trusted pinned Codex binary. Disable source config execution, inherited hooks, forwarded sockets, and credential access in that environment.
4. **Plan and normalize.** Inspect and select before copying large histories. Resolve dependency closure and bind conflicts to source fingerprints. Prepare writable copies of the affected stores and apply a compatible Codex schema upgrade using the pinned toolchain as required. Use `migrate-rollouts --apply` on eligible legacy threads only when the plan calls for canonicalizing them. Record per-thread outcomes, compare contents before and after, and stop on failures or unresolved skipped threads. Keep already-paginated sources paginated.
5. **Build a staged target.** Start from a clean home initialized by the pinned runtime, or a verified snapshot of the intended target as a named base input. Import supported records and referenced files with deterministic keys and explicit merge decisions. Use a private same-filesystem stage, then publish a verified manifest and artifact after database and file checks. Record the final in-guest storage paths independently of the staging filesystem location. Mount a test home at those final paths when verification requires them.
6. **Deploy and retain rollback.** Restore the verified bundle into a new unified container using existing guest tar transport and ownership repair. Start with target-owned runtime defaults and authentication, then verify again at the real guest paths. Retain the original containers and backup artifacts through cutover. For eventual replacement of an existing container, capture a rollback bundle and preserve its lifecycle and mounts before an exclusive, scoped restore. A failed install keeps the previous verified state selectable. Publish a cutover only after the new target passes verification.

Keep Bash responsible for parsing, container lifecycle, locks, backup discovery, and transport. Constrain any new guest state profile or restore mode to its selected adapter. Implement the format-aware worker in a language with safe tar, JSON, SQLite, and streaming Zstandard support. Prototype on the existing Python image, then choose a distributable worker for macOS and Linux with pinned dependencies and explicit schema support. Own the format adapter in the Codex runtime layer. Keep schema-specific SQL and byte processing out of the host Bash wrapper.

## 7. Mapping, compatibility, and conflicts

### Operational paths and projects

- Match absolute lexical path **components**, per source, using the longest matching prefix. Preserve the unmatched suffix. `/workdir/tools` maps under `/mnt/projectA`, while `/workdir-old` requires its own rule. Reject ambiguous equal-priority rules, unresolved traversal, and incompatible path flavors. Evaluate historical path strings without resolving them on the migration machine. Record the source case policy and validate actual destination mount case rules.
- Map each worktree according to its intended target checkout. A worktree at a distinct original path can use a more specific mapping or an explicit thread override. Source Git remote and branch can help report candidates. Keep those historical Git facts intact and use the configured destination path as the operational identity. Verify mount existence and access mode, especially for nested mounts and linked worktree metadata.
- Rebind `threads.rollout_path` to the final guest Codex home and map `threads.cwd`, `project_roots.path`, and project associations. Preserve rollout headers, historical workspace roots and turn contexts, command outputs, and message text. Use `tui.resume_cwd="session"` for the local picker. For shared-server resume on Codex 0.180.0, pass the intended guest path with `-C`. Direct App Server clients should pass the selected thread's mapped cwd on resume. They can also supply `runtimeWorkspaceRoots` when a thread has additional historical workspace roots that need rebinding. [Cold resume settings](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/app-server/src/request_processors/thread_processor.rs#L4323)
- Treat cwd and explicit Codex project membership as independent fields. Preserve or coalesce projects using a manifest identity and mapped roots, then assign existing threads through a verified project API or the pinned schema. Preserve labels and section associations when supported. Name matches alone can conflate different projects.

### Native writer and version gates

- Discover the selected graph before writing. Include logical forks, parents and spawned/attached descendants as selected, physical rollout-prefix dependencies, archive location, and referenced attachments. Report implicit dependency additions. Preserve folder placement, timestamp and index semantics, and distinguish shared-prefix files from user-visible threads. Missing objects and unresolved graph edges block affected native imports.
- Preserve physical rollout bytes and all projection rows, including the rows keyed by a reverted rollout's physical UUID. Keep compressed siblings, archive paths, and inherited prefixes intact. A future operation that modifies the rollout byte stream needs position translation. The tested metadata relocation leaves the byte stream intact.
- Merge the pinned SQLite record sets in scratch transactions with native constraints. Keep lineage, archive state, titles, timestamps, and associations. Verify index paths, database integrity, counts, and payload hashes, then compare conversation content through App Server. Projection checks and native reads are required to distinguish recoverable rollout bytes from a usable paginated store.
- Support the observed 0.175.0 core migration signatures first. Accept older legacy inputs only through verified read/normalization fixtures. A mixed home is valid if each selected thread passes its format checks. Treat unknown/newer schema signatures, unsupported account-scoped visibility, and missing adjunct blobs required by a selected thread as explicit capabilities or blockers. A version string alone cannot certify an older imported home or a newer Desktop build.
- Keep target configuration by default. Support opt-in allowlisted fields and report conflicting values with sensitive data redacted. Disclose exclusions such as authentication, account enrollment, remote-control registrations, runnable hooks/MCP definitions, caches, logs, histories of prompt input, and pending execution. Goals and memories can receive separate policies once their effects are verified. Retain excluded material in the original capture.

### Conflict rules

| Situation | Default disposition |
| --- | --- |
| Same thread UUID, equivalent content, mapped metadata and lineage | The implemented writer rejects UUID overlaps. A future deduplication policy can compare content, mapped metadata, and lineage before recording both provenances. |
| Same thread UUID, different content or one history is a prefix | Block. Allow a manifest to select a source explicitly. Track displaced histories as retained in source bundles or optional exports. Add keep-both with deterministic UUID remapping only when all logical, SQLite, and physical lineage references can be translated and verified. |
| Same content and UUID, divergent archive/title/cwd/project metadata | Treat as a metadata conflict. Require a named resolution, or an explicit precedence rule scoped to fields and sources. |
| Distinct UUIDs with matching text or titles | Import both. |
| File, physical rollout ID, index, project, or attachment collision | Compare identity and checksums, then either deduplicate an equivalent object or block for explicit resolution. Preserve the distinction between logical UUID and physical rollout ID. |
| Missing parent, prefix rollout, or referenced blob | Report the missing dependency and block the affected native import. Keep original material available for export or a later migration. |
| Unmapped or unreachable target project path | Mark the selection blocked for native deployment until a mapping is supplied or the manifest explicitly accepts an unavailable path with reduced resume guarantees. |

## 8. Verification and tests

1. **Capture and restore integration.** Test the guest export/import contract, full rootfs and OCI extraction, older tar without manifest, mounted state, separately configured SQLite roots, live WAL-only rows, and secure archive extraction. Validate that source bytes remain unchanged. Use Bash 3.2 and current Bash for host wrappers, with stdin-dependent Apple Container calls checked for `exec -i`.
2. **Versioned fixture matrix.** Generate fixtures with real pinned Codex and retain synthetic legacy homes from older releases. Include mixed history, an archived compressed thread, reverted rollouts, inherited prefixes, attached/subagent graphs, timestamps, provider differences, projects and attachments. Include absent or contradictory index records, malformed rollouts, stale DB paths, duplicate and divergent IDs, non-ASCII paths that change byte counts, and namespace- or case-sensitive path mappings.
3. **Store invariants.** Compare manifest checksums and counts by source, project, archive state, and format. Run SQLite integrity and foreign-key checks, then cross-database and filesystem checks for ID and edge coverage, archive placement, selected paths, and valid ordinals and decoded byte boundaries. Account for every selected thread as imported, deduplicated, explicitly excluded, or blocked.
4. **Native history equivalence.** Against disposable source and target copies, use App Server to gather metadata and cursor-paginated turns and items for every supported thread. Compare content in order and compare metadata with the expected mapping. Normalize only known API projection artifacts. Verify additional history records and blobs independently of client visibility. Report incomplete pagination, inaccessible account-scoped state, missing objects, and lost fields as structured failures. Keep historical content out of logs and default reports.
5. **Resume and archive checks.** Verify the correct project and cwd in native thread listing and on offline resume with no new turn. Exercise archived thread open or unarchive/rearchive in a disposable verification copy. Test representative forks and attached or spawned descendants. On the Mac, verify actual Apple Container bind modes, a real backup/restore round trip, and Desktop grouping if Desktop visibility is a target. An explicitly authorized test fixture with an offline model stub can verify one continuation without sending source history to a provider.
6. **Failure and replay.** Interrupt capture, normalize, build, publish, and deploy. Simulate concurrent writers, source drift, stale plans, failures between DB imports, disk exhaustion, and a failed candidate boot. Repeated runs must preserve originals and produce equivalent plans and verified state. Exercise rollback and assert that unrelated runtime and auth files survive scoped restore.

### Byte-preserving relocation on Codex 0.175.0

| Check | Observed on an offline disposable fixture |
| --- | --- |
| History and listing | App Server metadata and project/cwd-filtered lists agreed with all four relocated threads from two sources, including two archived threads. The paged turn and item values matched their source histories. All six compressed files had the original hashes at publication. |
| Resume and restart | With the selected thread's mapped cwd in the request, resume returned the relocated path in both the first process and a fresh App Server. A cold raw `thread/resume` without that field chose the historical cwd. The local TUI used the mapped directory with `tui.resume_cwd="session"` on 0.175.0 and in a separate 0.180.0 test. On 0.180.0 the TUI connected to a shared server with `--remote` used the historical `/workdir` despite that setting. Passing the mapped path with `-C` preserved it. |
| Fork and continuation | A fork retained the source conversation, and a new turn sent the inherited context to an isolated loopback fixture provider. The continuation appeared in the fork's native history. |
| Archive/unarchive and inherited prefixes | Archive and unarchive kept the archived thread's history readable. The active fixture used native revert to create an inherited prefix with a distinct physical rollout ID. Its original and selected compressed rollouts and positional references survived the merge. |
| Consistency and recovery | Codex Doctor reported a missing inventory row and duplicate logical thread ID for an older retained revert rollout. The selected paths resolved without stale rows or archive mismatches. On a copy with the projection database removed, reads returned no paged turns. `migrate-rollouts --apply` reported the rollouts as already paginated, and an explicit resume did not rebuild the missing pages. With both databases removed, the relocated indexed cwd was also lost. Keep the two databases and payloads together for rollback. |
| Deployment | The scoped `agent.sh state import` round-tripped a plan-verified bundle into an isolated guest home and preserved an existing target configuration marker. App Server matched every restored thread against its source. A second restore was rejected because the target contained history. |

The source and target fixtures used the pinned Linux binary. Run the focused host test from the checkout on a Mac with Apple Container and Python 3.11 or newer. The test uses `agent-plain` by default and uses the supported Codex version in that image. Set `AGENTCTL_TEST_CODEX_STATE_IMAGE` to an existing fixture image with a supported runtime if needed.

```bash
bash tests/run-tests.sh --tier full --filter test_codex_state_migration_round_trip
```

This host test creates disposable containers and a backup image. It checks named and image-based capture, bind permissions after recreation, restore dry-run against missing, running, and stopped targets, and scoped restore into a fresh container. Desktop project visibility still requires a native Desktop check. The redacted inspector can collect schemas, rollout counts, cwd counts, projects, and attachment information from those sources.

The focused migration test passed on macOS with Apple Container, including a 49-second run with the updated cleanup checks. Backup image creation uses `container build` and stops the builder afterward. The test verified that the builder stopped, and the run reported no leaked containers.

A separate inspection streamed the Python worker over AgentVM's guest command transport into a running macOS VM with no shared directory. The inspected home reported Codex CLI 0.172.0 and matched the pinned state database fingerprints. It contained no indexed threads, rollouts, or history projection database.

Inspection through a shared checkout in a second macOS VM found active paginated threads produced by Codex CLI 0.172.0. A fresh read-only comparison against the managed Linux 0.175.0 home found identical migration and schema fingerprints for all six SQLite databases. The two core databases matched the pinned migration schemas, and metadata backfill was complete on both sources. The Linux sample held 72 plain and 175 compressed rollouts, including one archived rollout.

A private snapshot of the managed Linux home passed single-source planning, dry-run application, and publication to disposable storage. Codex 0.175.0 App Server then matched the paged turns and items for all 247 threads with network access disabled. Bundle checks verified all 247 rollout hashes. The signed-out list returned 122 threads. The source capture and staged target were removed after verification.

A portable capture from the populated macOS VM held four paginated threads across two recorded working directories. The captured home passed a single-source trial and a consolidation trial with the Linux snapshot. Offline Codex 0.175.0 App Server matched all paged histories in both trials. The combined target contained 251 threads and 251 byte-identical rollout files with no UUID conflicts. All threads had the expected project associations. App Server listed the same 187 threads as the source stores, and the target's cwd and project filters returned the expected thread IDs. The VM working directories received separate temporary target roots because their relationship to the shared checkout was unverified. The VM source archive kept its original checksum, and the temporary targets were removed after verification.

A second consolidation combined the four VM threads with two threads captured from a stopped Linux container. App Server matched all six histories and all three project assignments. All six rollout hashes and both source archive hashes matched. The two Linux threads carry creator IDs and require the matching login. The four VM threads carry an account scope marker with no creator IDs. The extended picker list exposed those four threads while signed out. The Mac restored the combined bundle into a fresh container. Signed-in resume showed all six conversations and used the selected conversation's mapped directory, including after restarting Codex.

The Mac also verified new-conversation launch by running `--project-cwd` from the host checkout's `docs` subdirectory. Codex opened in `/mnt/local-agent-container/docs` on the same pilot container.

After the socket check was corrected to skip directory mounts, `agentctl doctor` passed on the stopped pilot container. It checked user-state readability, backup, and runtime health, then returned the container to its stopped state.

A three-source rehearsal added a stable, read-only snapshot of the active Linux home to the two pilot archives. Offline verification matched all 253 histories and rollout hashes. One Linux thread had a saved Codex-managed worktree alias. The alias resolved to the same linked checkout as a project subdirectory, so its mapping used that subdirectory's new guest path. A read-only Git check verified the relocated checkout with a second bind at `/workdir` to satisfy its existing absolute Git metadata.

An older backup image contained 188 paginated conversations, including one archived conversation. All 188 IDs were present in the current Linux snapshot. Offline App Server comparison matched every turn and item for those IDs. Keep the older archive as fallback material. The current snapshot already covers its conversation histories.

The fresh stopped Linux capture then passed planning, dry run, and offline native verification with the other two sources. The staged bundle contained 253 verified histories and 253 byte-identical rollout files, including one archived conversation. All source archive checksums matched the plan after verification. The managed restore dry run passed, and the fresh unified container on the Mac showed the main checkout, its linked worktree, and both VM fixture directories as separate groups in the signed-in Codex command center.

The Mac restored the four-thread VM bundle into a fresh test container and the redacted inspection found both test projects and four paginated histories. The run exposed a warning when copying the image-owned `AGENTS.md` symlink and an inspector flush error on nonblocking stdout. The restore now copies the target home with its original modes and links while allocating ownership to the restoring user. The inspector waits for writable stdout so it can emit a complete JSON response. The updated focused Mac test passed in 48 seconds, including the assertion against ownership warnings. A local regression test verified JSON output under backpressure.

The signed-in resume picker showed all four VM conversations. A separate offline App Server check of the saved target found four conversations in an unfiltered list and the same two conversations per project when filtering by cwd or project ID. The picker's `Cwd` and `All` filters control the list. Codex treats an explicit `-C` as a working-directory override when opening a thread. A fresh Mac restore returned four paginated threads and two projects, and signed-in resume opened the selected sessions in their corresponding project directories with `-c 'tui.resume_cwd="session"'` and no `-C`. For noninteractive histories such as the VM fixture, pass `--include-non-interactive` to make them eligible for the picker. [Pinned picker](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/tui/src/resume_picker.rs) · [Pinned resume cwd behavior](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/tui/src/session_resume.rs)

## 9. Incremental implementation

1. **Inspect and capture.** The versioned portable tar and redacted inspector cover native homes, legacy state tars, managed exports, and managed backup images. Use the Mac reports to expand the compatibility matrix.
2. **Plan and provision.** The planner applies named-source mappings to whole bundles. The focused Mac test verified that read-only and writable directory binds retain their modes after upgrade.
3. **Prove native migration.** The pinned fixture demonstrates metadata-only relocation and same-version multi-source merge. Extend coverage for partially selected graphs, external attachments, more provider variants, and explicit conflict resolutions before expanding scope.
4. **Verify and deploy.** The focused Mac test captured an Apple Container backup image and restored a verified bundle into a fresh stopped container. The cutover verified production grouping and project launch on the Mac. A rehearsal of the production rollback remains open. Add further schemas and Desktop support based on inspection and fixtures.
5. **Consider an independent archive.** Expose export separately from `state migrate`. An initial versioned JSONL format could store canonical messages/items and metadata, plus checksummed original rollouts or attachments as optional payloads. Markdown and an SQLite FTS5 index can be derived views for browsing and search. Mark gaps where the API or parser cannot recover content, and render archived content as data. This is a parallel access path for project knowledge, including histories that fail native compatibility checks.
