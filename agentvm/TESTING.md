# AgentVM testing

See the [AgentVM README](README.md) to build and use the app. Run tests in
Xcode on **My Mac**. Use the shared **AgentVM Mac Proofs** scheme and choose
**Product → Test** for the default suite.

## Swift style

Use the formatter included with Xcode. Both commands use the same project
configuration and cover Manager, Guest, their support code, and proof tests.
Run them from the repository root.

```bash
bash agentvm/swift-style.sh format
bash agentvm/swift-style.sh lint
```

Xcode builds run strict linting. Swift 6 concurrency checking and Swift
warnings-as-errors apply to the project.

## Live proof prerequisites

Run the named tests individually in the scheme listed for that proof. The live
proofs may restore and boot disposable VMs, download large images, or use a
saved seed. Run **AgentVM Prepare Proof** first for workflows that use the seed.
A proof may keep its fixture for a retry or require a separate cleanup test.
The Test Run recovery proof uses the configured library and retains its proof
base.

For **AgentVM Prepare Proof**, set `AGENTVM_PROOF_IPSW` to a readable local
`.ipsw` in the scheme’s **Test** environment. Without it, the proof checks the
configured library for `installers/macOS-26C62.ipsw`, then looks for
`UniversalMac_27.3_26C62_Restore.ipsw` in the reference fixture directory.

The developer-tools proofs resolve their installer files in
`agentvm/.agentvm/installers` relative to the directory two levels above the
checkout that contains the tests. This is the reference checkout in a nested
worktree layout. Those tests require `Xcode_27.3.xip` or
`Command_Line_Tools_for_Xcode_27.3.dmg` as specified below. The files are supplied
locally. `AGENTVM_PROOF_IPSW` only selects the restore image.

## Prepare a seed and verify restore

1. Select **AgentVM Prepare Proof** and run `RestoreTests/preparesVMForAssistedRestart()`.
   Its progress window opens at the start of the restore. You can leave this
   test running while away from the Mac. The restored VM stays stopped as a
   reusable seed. Subsequent runs reuse it and copy just the disk and platform
   files into a disposable proof workspace.
2. When ready, select **AgentVM Assisted Proof** and run
   `RestoreTests/verifiesPreparedVMAtSetupAssistant()`. On each boot, wait for
   macOS Setup Assistant, click inside the guest, press Command-Q, and choose
   **Shut Down**. The progress window shows the five-minute deadline for each boot.

Verification checks clean runner exit on both boots and removes the working
copy on success. An unsuccessful verification keeps the working copy for retry.

## Cached and older restore images

To verify an image already on disk, select **AgentVM Cached Restore Proof**
and run `CachedRestoreProofTests/preparesNextCachedImage()` individually. It
uses the newest compatible cached build without a boot record on this Mac.
Switch to **AgentVM Cached Boot Proof** and run `bootsPreparedCachedImage()`.
Once Setup Assistant is visible,
save the console evidence and write the version and build (for example,
`27.3 26C62`), followed by a newline, to `setup-assistant-<boot ID>` in
the active `agentvm/.build/cached-restore-proof-*` directory. Its `proof-status`
file gives the boot ID. The test stops the runner, records the observed boot,
and removes the disposable VM. To abandon a failed or prepared VM, run
`discardsPreparedCachedImage()` in **AgentVM Cached Restore Cleanup**.
The installer in the configured library is reused in place.

Use **AgentVM Sonoma Restore Proof** to run `SonomaRestoreProofTests/downloadsSonoma()`
and then `restoresAndBootsSonoma()`. These download and boot macOS 14.6.1 build
23G93 in a disposable library. Once Setup Assistant is visible, save the
console evidence and write `14.6.1 23G93` followed by a newline to
`setup-assistant-<boot ID>` in the active `agentvm/.build/sonoma-proof-*`
directory. Its `proof-status` file gives the boot ID. The test stops the
runner and removes the proof library on success.

For older releases, use **AgentVM Legacy Restore Proof**. Run the named
`downloadsVentura()`, `restoresVentura()`, and `bootsVentura()` tests in order
for macOS 13.6 build 22G120. Use the three corresponding Monterey tests for
macOS 12.6 build 21G115. For each visible Setup Assistant, follow the same
boot ID confirmation procedure in the `ventura-proof-*` or `monterey-proof-*`
library, using that release's version and build in the evidence file. A
failed observation keeps the stopped proof VM for a cold-boot retry. Use
**AgentVM Legacy Restore Cleanup** to run `discardsVentura()` or
`discardsMonterey()` after the final failed observation and remove that VM
and its downloaded installer.

To check installer discovery against Apple, run
`VMRestoreImageCacheTests/findsLatestCompatibleImageAndDownloadsSmallAppleFile()`
in **AgentVM Prepare Proof**. It fetches restore image metadata and checks the
HTTPS transfer with a small Apple file.

## Temporary SSH and automatic Guest setup

**AgentVM SSH Bootstrap Proof** runs
`SSHBootstrapTests/identifiesAndDetachesAHostOnlyConnection()` with the stopped
seed. It uses a disposable copy, verifies a fresh DHCP lease and a reply on
the host-only interface, and checks automatic detach during the same VM boot.
Remote Login stays off during this network check. macOS may ask for Local
Network permission on the host. The guest requires no interaction.

In the same scheme, run `SSHBootstrapTests/installsGuestAndProvesSSHRetiredAfterColdBoot()`
to verify unattended AgentVM-Guest installation on macOS 27. The disposable
copy gets a private network and Remote Login for setup, then the guest turns
Remote Login off and shuts down. The test checks that SSH refuses connections
after cleanup and again after a cold boot, when AgentVM-Guest must reconnect.
A passing run removes the working copy and keeps the restored seed for later
tests.

**AgentVM Automatic Setup Proof** runs
`SSHBootstrapTests/resumesAutomaticSetupWithoutPasswordAfterRetirement()`.
It checks automatic setup on an opted-in VM record, then resumes cold-boot
verification without the password or the first boot's temporary shutdown
record. The test removes its disposable copy after verifying that SSH is off
and the private network is detached.
The Debug proof also sends synthetic text from a private Mac pasteboard to
the offline guest, copies it back, and compares the result.

In the same scheme, run `RestoreTests/createsAndStartsWithAutomaticGuestSetupFromRestoreImage()`
to verify restore and automatic setup through the Manager startup path in a
fresh disposable library. It uses the configured or cached installer and
requires no guest interaction.

Run `RestoreTests/createsVMWithRequiredSoftwareAndFinishesSetup()` in the
same scheme for a fresh restore with the full Codex package from
`agentvm/inputs/installers/codex-package-aarch64-apple-darwin.tar.gz`.
Use Xcode directly if the restore takes longer than the test client's timeout.
Confirm normal shutdown in the disposable VM if prompted. The test checks
that the required job verifies after temporary SSH retirement, setup releases
the queue, and a new Guest boot completes setup. It removes its proof library.

## Developer tools

Run the named `VMDeveloperToolsProofTests` individually in **AgentVM Automatic
Setup Proof**.
For Xcode, run `preparesGuestForXcodeInstallation()` and then
`installsAndVerifiesXcodeThroughManagerInAnOfflineGuest()`. The first test
prepares a disposable copy of the saved seed and retires temporary SSH. The
second boots that copy offline and removes it when the proof ends. For Command
Line Tools, run `installsAndCompilesWithCLTThroughManagerInAnOfflineGuest()`.
In the proof’s **AgentVM Installer Proof** window, start the installation from
**Install Software…**. Import the installer into the proof library and select
its product. Use the installer path in the
`agentvm/.build/developer-tools-proof.json` cue. If the guest prompts for
administrator approval, use the disposable account password in
`agentvm/.build/developer-tools-proof.credential`. The test removes its cue
and credential when it finishes. The CLT proof requires a
matching package receipt and a successful compile, link, and execution. The
Xcode proof checks the installed version, build, and first-launch status.
Review the Xcode and Apple SDKs Agreement before starting the Xcode proof.
Choosing Install accepts that agreement inside the disposable Guest and
installs required components. Verify the matching build is ready before
opening Xcode. Check that neither UI automation nor MCP access was granted.
For a queue retry, use **Finish Setup** after a failed first launch. Check
that it verifies the installed build without staging a second archive.

## Keychain and saved administrator

With a Keychain-enabled build and the Mac unlocked, run these tests individually
in **AgentVM Keychain Proof**. They use synthetic entries for one VM and two
base revisions in an owned proof library.

1. Run `VMAdministratorKeychainTests/savesVMAndBaseRevisionPasswordsBeforeRebuild()`.
2. Choose **Product → Clean Build Folder** and rebuild with the same signing team.
3. Run `readsRenamedVMAndExactBaseRevisionPasswordsAfterRebuild()`.
4. Run `removesTheIsolatedKeychainProof()` to remove all proof entries and files.

Run `VMAdministratorKeychainTests/rejectsAConcurrentReplacementOrDeletion()` to
check stale writes. With the reusable restore seed from **AgentVM Prepare Proof**,
run `VMAdministratorVerificationProofTests/verifiesAndReplacesSavedAdministratorOffline()`.
It prepares a disposable account and clone, verifies a first save with Guest
Commands disabled, rejects a wrong candidate, rechecks a stale entry and verifies
its replacement. It checks clean shutdown and removes its own entry and library.

Run `VMAdministratorVerificationProofTests/distinguishesFreshAccountsWithIdenticalShortNames()`
in **AgentVM Keychain Proof**. It creates two disposable guest accounts from
the pre-account seed in sequence. It checks the same short name and numeric
user ID with different persistent IDs, then places the first binding on the
second clone. Recheck must fail before using the old password and preserve
the saved entry. Verify and save the second password, then recheck it.

Run `VMAdministratorVerificationProofTests/copiesOnlyTheVerifiedAdministratorFromTheSelectedDisk()`
in **AgentVM Keychain Proof** with the same seed. It uses an isolated proof
library to check independent credentials for a direct clone, a base and its
clone, two refresh drafts, a new revision, a new base and a replacement VM.
It rechecks the drafts offline with Guest Commands disabled, forgets a copy
and checks the original entry. Allow space for the temporary base disks.

For the Guest controls, open a disposable VM with a saved password and the
current AgentVM-Guest. Choose **Recheck** and decline in the console. Repeat
with approval and check the reported result. Try **Update…** with a wrong
password, then recheck the original. Approve a correct update and compare the
result in Manager. Restart the VM and check that the new session starts unchecked.

## Temporary clones

Use the saved proof seed and **AgentVM Keychain Proof** on My Mac. Run the
following `VMTemporaryCloneProofTests` individually in order.

1. Run `preparesTemporaryCloneBase()` to prepare the isolated library.
2. Run `opensTemporaryCloneForNativeRestart()`. In the proof Manager choose
   **Temporary VM** and name it **AgentVM Proof — Temporary Clone to Keep**.
   Read the deletion warning, then clone. Restart from the guest Apple menu.
3. After the guest reconnects, run `keepsTemporaryCloneAfterRestartAndForceStop()`.
   This test force stops only the disposable clone.
4. Run `makesARunningTemporaryClonePermanentAndKeepsItAfterShutdown()`.
5. Run `retiresOnlyTheTemporaryCloneAndItsSavedPasswordAfterCleanShutdown()`.
   Check that the new temporary clone disappears without a Trash entry, its
   synthetic credential is forgotten and the base and promoted VM survive.
   The test removes the proof library.

## Guest accounts and offline reconnect

Use **AgentVM Account Proof** to run
`RestoreTests/provisionsGuestAccountWithAndWithoutRemoteLogin()`. The test uses
two copies of the prepared VM and opens **AgentVM Proof Manager** for each.
Choose **Finish Guest Setup…**, enter a guest password locally, and sign in
as `agentvmproof`. Verify Remote Login under **System Settings → General →
Sharing**, first off and then on as directed by the progress window. Shut down
from the guest after each check. Successful runs keep the seed and remove the copies.

To verify AgentVM-Guest on a prepared VM, select **AgentVM Guest Proof** and
run `RestoreTests/installsGuestAppAndReconnectsOffline()`. Complete Setup
Assistant, install AgentVM-Guest with **Open at login** selected, and shut
down from the guest after **AgentVM Proof Manager** reports **Connected** for
AgentVM-Guest and **Disconnected** for Network. On boot two, sign in to the same
guest account, wait for it to reconnect, and shut down again. Both boots keep
VM networking disconnected. A resumed fixture with AgentVM-Guest already
installed verifies reconnection.

## Console-free startup and guest commands

Run `RestoreTests/preparesVMForAssistedRestart()` in **AgentVM Prepare Proof**
with a local macOS 27 IPSW if this checkout has no prepared seed. Then run
`VMGuestCommandProofTests/timesOutAndInterruptsGuestWaitWithoutStoppingTheVM()`
in **AgentVM Console-Free Proof** on **My Mac**. The test starts a copy
without Guest, interrupts the startup CLI, and verifies a subsequent timed
wait leaves the same runner alive.

In the same scheme, run
`VMGuestCommandProofTests/startsOfflineWaitsAndExecutesWithAndWithoutATerminal()`
individually. The test uses a copy of the checkout's prepared seed and a
disposable library. It provisions a synthetic
account, clones a base with the saved exec preference enabled, and uses the
real CLI to start the clone offline and wait for command readiness.

The test checks for a closed console, binary stdin larger than a pipe buffer,
separate stdout and stderr, exit status, wrong-VM and wrong-boot rejection,
and guest process cleanup after canceling the CLI with input or output
blocked. It holds guest stdin and host stdout for 35 seconds in separate
runs and checks the final stdout and stderr bytes. It changes the size
of a test-owned PTY, interrupts a guest command, checks terminal restoration,
then opens the console for the same boot. A one-run override leaves the saved preference
enabled. The proof demonstrates a clean guest-initiated shutdown and checks
that the CLI can request shutdown on the next boot. It removes its disposable
VMs and base after a pass and retains the seed.

### Offline installer library

Use the prepared restore seed and **AgentVM Console-Free Proof** on My Mac.
Run `VMGuestCommandProofTests/preparesOfflineInstallerProof()` first.
For the Codex path, place both full Apple silicon packages named
`codex-package-aarch64-apple-darwin-0.172.0.tar.gz` and
`codex-package-aarch64-apple-darwin-0.177.3.tar.gz` in
`agentvm/.agentvm/installers`. Run the following tests individually.

1. In `installsFromGuestWithoutManagerOrCommands()`, open **Install Software…**
   in the proof Guest and install 0.172.0. The test checks the original boot,
   another offline VM, staging cleanup and the original and managed copies.
2. In `upgradesOfflineCodexFromManager()`, use **Install Software…** in the
   proof Manager to choose 0.177.3. The test verifies the upgrade and inventory,
   stops the VM and removes the proof workspace.

For connected shutdown and queue isolation, run
`VMGuestCommandProofTests/verifiesConnectedShutdownAndOfflineQueueIsolation()`
in **AgentVM Console-Free Proof**. It uses the full Codex package in
`agentvm/inputs/installers/codex-package-aarch64-apple-darwin.tar.gz`.
The offline VM shares a read-only proof file for that boot and installs the
package while online CLT waits. The test checks staged bytes and cleanup. The second
VM uses the official online Codex installer and requests automatic shutdown.
Check both boot identities, network states, verified versions and clean stops.
The test creates its own fresh pair and removes the proof workspace.

To verify base publication, run
`VMGuestCommandProofTests/preparesOfflineInstallerProof()` in **AgentVM
Console-Free Proof**. With the same Codex archive, run
`publishesQueuedRefreshAsRevision()` and then `publishesQueuedRefreshAsNewBase()`
individually. The first test rejects both premature saves and starts the draft
again. In the second, choose **Restart VM** in AgentVM-Guest. In both proof
consoles, wait for **Refresh Restart Verified** and choose **Shut Down and
Finalize**. Check that macOS proceeds without a second confirmation when
there are no unsaved changes. Both tests verify the new base lineage and
an empty queue in a new clone. The second test also clones a stopped VM
with a pending job, verifies that only the source keeps the job, and removes
the proof workspace.

For an independent app check, prepare a fresh pair and run
`VMGuestCommandProofTests/installsOfflineApplicationFormats()`. It creates
synthetic applications and stages a standalone bundle, ZIP and disk image
on one offline boot. The test checks inventory and removes the workspace.

### Software distribution

Run `VMCodexDownloadTests` in **AgentVM Mac Proofs** on My Mac. The tests
use temporary libraries and synthetic packages. They exercise release
selection, failed transfers, cancellation and reuse, session changes,
storage preview and cleanup. Deletion is confined to those fixtures.

For the offline workflow, prepare a fresh pair with
`VMGuestCommandProofTests/preparesOfflineInstallerProof()` in **AgentVM
Console-Free Proof**, then run
`VMGuestCommandProofTests/downloadsFromOfflineGuestAndReusesThePackageInAnotherRunner()`.
The proof uses the local 0.172.0 archive listed above as the transfer source.
In the first Guest, open **Install Software… → Codex CLI → Download on Mac**, choose
**Check Releases**, verify the version and size and choose **Download & Install**.
The proof checks one transfer, verified reuse by the second runner, offline
operation with Guest Commands disabled, clean shutdowns and workspace cleanup.
This exercise uses a local proof provider. A live upstream package download
requires a separate explicit selection in Manager or Guest.

### Guest package requests

Run `GuestPackageTests`, `VMHomebrewCatalogTests` and `VMInstallationQueueTests` in **AgentVM Mac
Proofs** on My Mac. The package tests use synthetic tool output. They cover
two Python environments, exact versions, retries, missing tools and ambiguous
Homebrew versions. The queue tests exercise cancellation, stale sessions,
recovery and persistence. The online tool tests simulate dispatch, network
availability and lost results. The local Homebrew test stages a synthetic
package in each network state. These tests do not run native installers.

In **AgentVM Console-Free Proof**, run
`VMHomebrewCatalogTests/searchesOfficialHomebrewCatalogWithoutHostBrew()`
to fetch both public indexes and check `chatgpt` and `jq` against the same
disposable cache. This requires Mac networking and no host Homebrew.

For an offline check, use a prepared restore seed and **AgentVM Console-Free
Proof**. Run `VMGuestCommandProofTests/preparesOfflineInstallerProof()` and
then `VMGuestCommandProofTests/checksOfflinePackageRequestsAcrossGuestRestart()`.
The proof uses two disposable VMs with Guest Commands disabled. It checks a
missing Python environment and either missing Homebrew or a network block.
It restarts the first VM, retries one request, dismisses the failures, verifies
attention and isolation, shuts down both VMs and removes the workspace.

For native installs, use a disposable connected VM with a current Guest,
Homebrew, Command Line Tools and Python 3 with pip and venv. Start with
Guest Commands disabled. Check each result from the Guest console.

1. In Manager, choose **Install Package… → Homebrew** and enter `jq`.
   Confirm the formula and choose **Install**.
   Compare the verified version with `/opt/homebrew/bin/brew list --formula --versions jq`.
2. With Manager closed, search for `chatgpt` in Guest. Confirm **Cask** and
   choose **Install**. Check the version with
   `/opt/homebrew/bin/brew list --cask --versions chatgpt` and verify the
   Guest inventory. No account sign-in is needed.
3. In Guest, choose **Install Package… → Python → Create Environment…**.
   Install `idna` version `3.7` in `docs` and `3.10` in `tools`. Under
   `~/Library/Application Support/AgentVM/Environments`, run
   `docs/bin/python3 -I -m pip show idna` and
   `tools/bin/python3 -I -m pip show idna`. Check each version and location.
4. Restart the disposable VM offline. Refresh **Installed Software** and
   compare both versions and interpreter labels. Request the same version
   again in `docs` and check that Guest verifies it offline. Request `3.10`
   in `docs` and check that the version in `tools` cannot satisfy it.
   Reconnect and retry the blocked request. Check that only `docs` changed.

### Installation queue and VM attention

Use the prepared restore seed and **AgentVM Console-Free Proof** on My Mac.
For each of these tests, first run
`VMGuestCommandProofTests/preparesOfflineInstallerProof()` on a fresh proof
workspace. Use both Codex archives listed above for the first two tests.

- `VMGuestCommandProofTests/runsOfflineInstallationQueueAcrossRestart()`
  checks an offline queue with Guest Commands disabled and a second VM
  running. It restores a pre-result snapshot after a real installation
  to simulate a lost receipt. Check that the first attempt is verified
  without new staging, pause survives, the second version installs after
  resume and the missing-Xcode check reports an unverified result.
- `VMGuestCommandProofTests/schedulesOfflineInstallationAndStopsOnlyItsOwnBoot()`
  checks reorder and cancellation while stopped, stale edits after launch,
  latest and exact versions, clean shutdown of the dedicated installation
  boot and a clone with an empty queue.
- `VMGuestCommandProofTests/routesClosedConsoleInstallationApproval()`
  sends a synthetic ZIP with two apps to each VM. Both consoles stay closed
  across multiple heartbeat intervals. Choose **Cancel** when the first
  console opens. The second VM stays headless until its own request opens
  the console. Select **Second.app** and choose **Install**. The test
  checks the two outcomes, inventory and stale actions. It invokes the same routing
  path as the notification action. Routine proofs suppress macOS alerts.
- `VMGuestCommandProofTests/verifiesNativeAttentionAcrossRunnerLoss()`
  requires existing macOS notification authorization and Notification Center.
  Run it individually on a fresh disposable pair prepared as above. The test
  explicitly enables delivery only for its proof runners. It creates a two-app
  chooser in each VM and checks the delivered IDs. Leave the alerts untouched.
  The test terminates one disposable runner while its chooser is waiting,
  restarts that VM, and checks that the old alert disappears while the other
  VM’s request stays visible. When the Disabled console opens, cancel the
  synthetic chooser. Both VMs must then shut down cleanly. Never run this
  check on a user VM.

In **AgentVM Mac Proofs**, run `VMInstallationQueueTests`,
`VMConsoleToolbarTests`, `ConsolePlacementTests` and
`VMDeveloperToolsRunTests` for queue recovery, stale actions, request
isolation, toolbar restoration and notice layout.

### Offline Guest updates

Build the **AgentVM** scheme twice without changing the Guest sources. Check
that Manager and the embedded Guest share the version from `VERSION` and the
same increasing build number. Run `GuestPackagingTests` and `GuestBuildTests`
in **AgentVM Mac Proofs** to check the signed labels, legacy fallback and
fingerprint comparison. A new build number alone should leave the installed
Guest connected without offering a replacement.

In **AgentVM Console-Free Proof**, use the prepared restore seed and run
`VMGuestCommandProofTests/preparesOfflineGuestUpdateProof()`. This creates
two disposable clones with the current update-capable Guest. Build a different
Guest revision with the same signing configuration before running either
proof below. A Manager-only edit leaves the Guest fingerprint unchanged.
Each proof consumes its own pair of clones.

For connected startup, prepare one pair with `preparesOfflineGuestUpdateProof()`
and rebuild Guest without changing its sources. Run
`VMGuestCommandProofTests/updatesConnectedGuestForInstaller()`. The first
clone checks quiet startup, the one-boot opt-out and a queued online Codex
install with automatic replacement. Change Guest source, rebuild and run
`updatesConnectedGuestAfterSourceChange()` with the remaining clone.
Both installs require a matching signed replacement, a new Guest session,
verified Codex and clean automatic shutdown with Guest Commands disabled.
The second test removes the workspace.

For manual recovery, prepare a separate pair using `preparesOfflineGuestUpdateProof()`,
rebuild without Guest source changes and run `approvesMatchingInstallerBuildInManager()`.
The proof opts out of automatic updates, checks the waiting job and Manager’s
update eligibility, then calls the same approval action as **Update Guest…**.
It verifies the new signed session, the queued installation and clean shutdown.

Run `VMGuestCommandProofTests/updatesOfflineBeforeGrantingCommands()` for
automatic startup. It starts one clone with `--no-guest-update`, updates the
other with commands disabled, checks isolation, then starts the first with
`--allow-exec --wait-for-guest` and runs `/usr/bin/true`. Both replacements
must match the signed offer without networking or a console.

For manual approval run `updatesTwoOfflineGuestsWithoutOpeningAConsole()`.

In the proof Manager, choose **Update Guest…** on the first clone, cancel, and
check the original build is still connected. Choose it again and confirm.
The proof checks a fresh signed build and session with commands disabled,
then checks the second clone still has its original session and command access.
It updates that clone through the same approval path, checks ended access,
confirms both CLI reports and cleanly stops and removes the fixtures.

## Unattended shutdown

In **AgentVM Shutdown Proof**, set \`AGENTVM_SHUTDOWN_PROOF_BASE\` in the Test
environment to the name of a disposable macOS 27 base with automatic login
and AgentVM-Guest opening at login. Run
\`VMShutdownProofTests/stopsOfflineCloneWithoutGuestCommandsOrConsole()\`
individually on My Mac. If the console opens for an older Guest, use
**AgentVM Setup → AgentVM-Guest → Replace & Connect** and close the console.
The proof uses the real CLI with \`stop --wait\`, checks the matching clean
shutdown receipt and released runner lock, then moves its clone to Trash.
An unsuccessful run leaves the named clone available for inspection.

For a manual check, keep a second disposable VM running. Lock the first guest
and use **Shut Down Guest** in its console toolbar. Verify the second VM
stays connected and the stopped VM can be cloned. Repeat with a synthetic
unsaved TextEdit document and check its contents after startup. If an app
blocks shutdown, check the console and resolve the prompt before continuing.

## Offline guest Xcode MCP

Prepare a disposable ordinary VM named **AgentVM Proof — Guest Xcode MCP**
in the configured library. Install Xcode 27.3 and the current AgentVM-Guest,
complete Xcode first-launch setup, and enable
[ordinary Xcode MCP approval](README.md#use-xcode-mcp-in-a-disconnected-agentvm-guest).
Quit Xcode in the guest. Add one **Read & Write** share named
**Guest Xcode MCP Proof** using a dedicated Mac folder, then shut down the VM.
In the proof checkout, place the following
local configuration in `agentvm/.build/guest-xcode-mcp-proof.json`. The UUID
is the folder name under the library's `instances` directory for this VM.
The Node.js executable is on the Mac and the developer directory is in the VM.
For a custom library location, set `AGENTVM_STATE_DIR` in the scheme's Test
environment to the absolute Mac path of that library.

```json
{
  "vmID": "00000000-0000-0000-0000-000000000000",
  "developerDirectory": "/Applications/Xcode.app/Contents/Developer",
  "nodePath": "/path/to/node"
}
```

In Xcode on **My Mac**, select **AgentVM Guest Xcode MCP Proof** and run
`VMGuestXcodeMCPProof/buildsAndTestsOfflineThenReconnectsAfterRestart()`
individually. If needed, sign in to the proof guest, open AgentVM-Guest, and
approve the client and the shared workspace in the guest. The proof waits
for the console to close before proceeding on each boot. At shutdown, the proof
reopens the console so you can confirm **Shut Down** if prompted.
If approval expires,
retry the focused test once the guest is stopped.

The test runs the managed relay and its client on the Mac. It verifies the
shared project and the absence of a guest network attachment, gets an
intentional Swift compiler diagnostic, fixes the same shared file, builds,
and receives a passing `GuestXcodeMCPTests.testGuestBuild` result. It closes
the workspace and its client while the VM is running and checks a second stream ends on
shutdown. It starts the same VM offline with a fresh boot ID and opens the
workspace in a fresh MCP session. The test removes its temporary fixture
and stops its proof boots. Inspect `agentvm/.build/guest-xcode-mcp-proof-*`
for the build and test responses, relay logs, and whether the server reported
pending workspace approval on either boot.

### Verify the temporary container route

The Mac proof connects to the relay's Unix socket directly. To check the
container proxy and Codex registration, run this focused check on the Mac
from the proof checkout with the built AgentVM app, `jq`, and an `agent-plain`
image with Codex and MCP support. Use the same disposable VM and dedicated
share as above. Start the stopped VM first.

```bash
./agentctl vm start --name 'AgentVM Proof — Guest Xcode MCP' --headless --no-network --allow-exec --wait-for-guest
bash agentvm/tests/verify-guest-xcode-container.sh "$PWD/agentvm/.build/Guest Xcode MCP Proof"
```

If the share lives elsewhere, supply its actual Mac path. For a new workspace
project, pass the **My Shared Files** path from `vm share list` as the second
argument. The headless proof compares the returned path exactly. The script
opens the proof console. Leave the command running, approve the fresh workspace in
the guest if prompted, and close the console. The temporary container must report
`Codex registered guest-xcode through the container proxy.` and
`Guest diagnostic, clean build, named native test and session closure passed.`
Expect the Mac and guest to read the same corrected source, then the Mac to
read the passing test response and confirm disconnected networking. The check
edits the file in place. In a separate run, replacing it by renaming a new
file left the guest reporting the old size after the Mac saw the new file.
For editors that save by replacement, verify the guest sees the new contents
before rebuilding. The script removes the temporary project and leaves the VM running.
If test discovery lags behind the build, the client waits up to 30 seconds
for the named test and prints the returned list if it is still missing.
Shut it down with `./agentctl vm stop --name 'AgentVM Proof — Guest Xcode MCP'`
and confirm shutdown in the guest if prompted.

### Verify workspace projects

Use the reusable restore seed and **AgentVM Console-Free Proof** on My Mac.
Run `VMGuestCommandProofTests/preparesOfflineInstallerProof()` once to
prepare the disposable Installer Library fixtures. Then run
`VMGuestCommandProofTests/sharesProjectsAcrossAnOfflineRestart()`. It uses
three offline boots to check saved and temporary links, read-only and
writable access, local files, cleanup after removal, and byte comparisons
after atomic and in-place saves. The disposable sibling remains stopped.

Run `VMGuestCommandProofTests/reviewsLiveShareInManager()` individually on
the same fixtures. In **AgentVM — Workspace Proof**, use **Add Folder…**
to choose the folder in the ignored `tmp/avm-144-manager.json` cue. Leave
the review open for more than five seconds. Check **Read Only**, choose
**This Boot Only** and click **Share Now**. Look for the verified Guest path
and **Copy Guest Path**. The test checks the selected folder, unchanged
command policy, unsaved lifetime and clean shutdown.

Run `VMGuestCommandProofTests/disconnectsAndReusesWorkspaceNamesWithoutLosingOtherWrites()`
individually. The CLI proof refuses unconfirmed changes, holds two writable
descriptors across disconnect, checks that only the disconnected write fails,
and reuses a temporary name for different contents. It checks saved reconnect,
restoration on reboot and permanent removal across another boot.

Run `VMGuestCommandProofTests/reviewsProjectDisconnectInManager()` individually.
In **AgentVM — Workspace Proof**, click **Disconnect Project…** for
**Manager Project**. Check the warning about lost writes and click **Cancel**.
Check the link remains verified. Confirm **Disconnect Project…**, wait for
cleanup, then confirm **Reconnect Project…**. Once the link is verified again,
confirm **Remove…**. The test checks the same boot, saved state, fresh backing,
link cleanup and intact Mac folder with commands disabled.

Run `VMGuestCommandProofTests/reviewsConsoleProjectInGuestFinder()` separately.
The test supplies synthetic folder items to the console review and opens the
disposable VM’s display. Cancel **Cancel Proof**. For **Writable Proof** select
**Read & Write**, check the warning, keep **This Boot Only** and click
**Share Now**. For **Read Only Proof** verify the remembered writable choice,
select **Read Only** and click **Share Now**. Watch for the corresponding
marker in Guest Finder after each confirmation. The proof checks the open
response, VM isolation and the disabled command grant. To check actual drag
delivery separately, drop a single disposable folder from Mac Finder onto
the Guest display and cancel the review. No mapping should appear.

Retire the stopped proof library with `VMGuestCommandProofTests/retiresWorkspaceProofVMs()`.

### Verify guest Xcode MCP approval and restoration

Use the same stopped disposable proof VM and configuration. Build with
[Keychain access](README.md#guest-administrator-passwords), save the signed-in
guest administrator, and update AgentVM-Guest in the VM before the test.
Start with ordinary Xcode MCP approval and the VM stopped. To check or update
the installed Guest, run
`VMGuestXcodeMCPProof/preparesSelectedGuestForXcodePolicy()` in
**AgentVM Guest Xcode Policy Proof**. For an older Guest that cannot report
Xcode MCP, update it manually from **AgentVM Setup** first. The test compares
the installed Guest with the setup copy. It starts the VM offline with commands
enabled using the same signed build as the test and opens the console if the
copies differ. Choose **Replace & Connect** in the guest. The test waits for
the replacement to reconnect, checks the selected Xcode and ordinary approval,
then requests shutdown.
Confirm it in the guest if prompted.

With the proof VM stopped, select **AgentVM Guest Xcode Policy Proof** on
**My Mac** and run
`VMGuestXcodeMCPProof/verifiesHeadlessApprovalRestartCloneAndRestoration()`
individually. The console opens at shutdown after each headless check. Confirm
**Shut Down** if prompted. Leave any new workspace approval request unanswered
during the final ordinary-approval check.

The test enables all-agent permission without general guest command access.
It then opens fresh workspaces without approval on two offline boots with
command access. The Xcode 27.3 proof clone reported **Disabled**. The test
checks that result with AgentVM and directly with `xcrun mcp-server status`
on the clone, then moves the clone to Finder Trash. It checks that the source
still allows all agents, restores ordinary approval on the selected VM, and verifies
that another fresh workspace requires approval. Check the guest's actual
permission before reusing the VM if the test is interrupted.

## Offline OpenAI route mock

Prepare this checkout's seed in **AgentVM Prepare Proof**. On **My Mac**,
run `VMGuestCommandProofTests/streamsSyntheticResponsesOnlyToTheSelectedOfflineBoot()`
in **AgentVM OpenAI Route Proof**. The Debug test uses a disposable VM and
attaches a synthetic Responses stream to the selected offline runner. It
checks a completed stream, wrong selection and capability rejection, route
and method rejection, cutoff after the foreground connection ends, fresh
grant access, and cutoff when the VM is asked to stop.

In the same scheme, run `VMGuestCommandProofTests/revokesTheProductionRouteAndDeniesOtherOfflineVMs()`
when the Mac has capacity for two more VMs. It verifies that a foreground
launch configured for one disposable VM fails in the other guest and after
the route closes.

Run `VMGuestCommandProofTests/runsForegroundCodexThroughTheOfflineGatewayWithSyntheticInference()`
in the same scheme to exercise the foreground launcher, guest loopback relay,
and Mac gateway together with a disposable guest. It checks the guest TTY,
checks that the launcher and Codex process expose no bearer in their arguments
or environment, and attempts to reuse the closed route. These proofs use
Node.js on the Mac and synthetic clients and responses.

The default **AgentVM Mac Proofs** scheme covers first-write recovery in
`GuestOpenAIDesktopTests`. The cases simulate a rejected write, an applied
write whose reply was lost, and conflicting edits before reconnection. It
checks web search is disabled on relay activation and restored afterward.
The `VMGuestCommandProofTests` selectors still apply to the console,
foreground, shared, and live proof files.

Place the official `codex-package-aarch64-apple-darwin.tar.gz` under
`agentvm/.build/openai-proof-installers/`. Run
`VMGuestCommandProofTests/runsSharedOfflineCodexWithNativeClients()` in
**AgentVM OpenAI Route Proof**. The test stages stock Codex in a disposable
offline guest. It verifies two explicit attachments to the routed App Server
from different directories, named-profile inference and `codex exec --cd`,
cold resume with the saved model, preservation of ordinary Codex settings,
and revocation of a pending inference request. It uses synthetic inference.

Use `VMChatGPTAccountTests` in **AgentVM Mac Proofs** for callback, ID-token,
scope, and account-lock checks. A Keychain-enabled build also exercises
separate synthetic registrations and cleans up their entries. For the live
account check, authorize `agentctl vm chatgpt sign-in` in the Mac browser and run
`agentctl vm chatgpt models` to verify the selected account’s model catalog.

For live inference, place the official `codex-package-aarch64-apple-darwin.tar.gz` under
`agentvm/.build/openai-proof-installers/`.
With an authorized Mac account, run
`VMGuestCommandProofTests/runsRealCodexAndAShellCommandInADisconnectedGuest()`
individually in **AgentVM OpenAI Live Proof**. The test stages the full signed
Codex package in a disposable VM, verifies a shell command and completed
response, and resumes the same conversation through a fresh route. It opens
the Codex model picker and makes another turn after switching models in one
TTY session. It runs a direct shell command from the TUI and checks that
Codex reports completion and an empty background terminal list. It checks that
the guest stayed disconnected and preserved its Codex preferences and
synthetic auth file. It then opens the shared connection using `--serve`
and submits a live prompt from the guest with native `codex exec`. This test
uses the selected account’s ChatGPT plan and needs two available models.
The same proof saves relay authorization, uses it without a Mac foreground
command, then starts the VM headless with networking attached and verifies
another routed turn. It also checks ordinary guest internet access and
revokes saved permission from the Mac CLI without disconnecting networking.

For the desktop check, also stage the official Apple silicon ChatGPT app ZIP
as `agentvm/.build/openai-proof-installers/chatgpt-desktop.zip`. Run
`VMGuestCommandProofTests/runsSignedOutDesktopCodexAndRestoresItsDefault()`
individually in **AgentVM OpenAI Live Proof**. The test verifies the packages'
signatures and installs them in a clean disconnected proof VM. In its console,
enable **Relay**, confirm the Mac account, then select **Use ChatGPT on the Mac
as Codex Default** in AgentVM-Guest. The test checks a plain Codex CLI turn,
then opens ChatGPT automatically. In
a new Codex chat, ask it to reply with DESKTOP, RELAY, and VERIFIED joined by
underscores. The test checks the guest's assistant transcript, adds an
unrelated edit, and waits for **Restore Previous Codex Default**. It checks
that the prior provider, model, and web-search setting return and the
unrelated edit survives.

## Bases and revisions

For the base workflow, prepare a stopped VM as above and run
`RestoreTests/savesBaseAndBootsPersistentClone()` under **AgentVM Base Proof**.
On the source copy, macOS 27 first-boot provisioning creates a proof account
and enables automatic login. Install AgentVM-Guest with **Open at login**,
create a Desktop folder named
`Base proof marker` in the source, then shut down from the guest’s Apple menu.
In the clone, sign in to the same account, confirm the inherited folder,
rename it to `Clone only`, and shut down again. The test checks offline
reconnection and compares the source, base, and overlay files. The proof
workspace is removed on success and retained for retry on failure.

Select **AgentVM Base Refresh Proof** and run
`BaseRefreshProofTests/verifiesPublicationKeepsExistingClonePinned()` five
times, using the same saved seed. Each invocation starts one guest in a
disposable library. The test writes the console PID, expected marker, and
instruction to `agentvm/.build/base-refresh-proof-state.json`. Capture the
Desktop evidence and write the observed folder name followed by a newline to
`agentvm/.build/base-refresh-observed-<boot ID>` before shutting down normally.
The source and the original clone first show folder `1`. The refresh VM
changes it to `2`. After publication, the same original clone still shows `1`
and a new clone shows `2`. Publish the refresh in the proof Manager with
**Save as New Revision…**. The last pass removes the disposable library.

Run `BaseRefreshProofTests/verifiesSeparateBaseKeepsOriginalCurrentAndExistingClonePinned()`
in the same scheme for the separate-base path. Choose **Save as New Base…**
after shutting down the refresh VM. The proof checks that the original base
is still current, the new base starts at Revision 1, and both clones boot
with their expected Desktop folder.

## Test Run and recovery

Use **AgentVM Test Run Proof** and
`RestoreTests/verifiesTheSavedBaseAndRemovesItsTestVM()` to exercise **Test Run…**.
Install AgentVM-Guest with **Open at login** in the provisioned source copy,
then shut down from its Apple menu. The test uses that saved base, checks
the temporary VM’s offline AgentVM-Guest connection and clean shutdown,
and verifies removal while the source and base stay intact.

To prove **Check Again** after a missing Guest connection, run the following
`VMTestRunRecoveryProofTests` individually under **AgentVM Test Run Proof**.
They copy the saved Prepare Proof seed into the regular library and use a
synthetic account. The test base stays in that library.

1. `preparesTheSavedSeedCopyInTheRegularLibrary()` prepares the named donor.
2. `opensOnlyTheRecoveryDonorForLoginPreparation()` opens its Manager proof.
   Start the donor and use **Stop Opening at Login** in the guest app’s menu.
   Shut down normally, then close the donor Manager proof window.
3. `savesThePreparedRecoveryBaseAndRemovesOnlyItsDonor()` saves the base and
   removes the stopped donor.
4. `verifiesCheckAgainReusesTheOriginalBootAndCleansUp()` opens the base in
   Manager. Start **Test Run…** and wait for the failed Guest connection.
   Open the installed guest app inside that test console. Wait for
   `guestConnected` in `agentvm/.build/test-run-recovery-state.json`, then
   choose **Check Again**. Confirm native shutdown and close the proof Manager
   after **Last test passed**. The test checks that the original boot was used,
   the test VM was removed, and the base and seed disks still match.

If the proof window times out after recording the missing connection, run the
last named test again. It opens the same test run from its saved observation.
Inside the test guest, the installed app is in **Home → Applications**. If you
open it before reopening the proof window, run
`recordsGuestRecoveryOnTheEarlierObservedBoot()` first to verify the heartbeat
and preserve the same-boot witness for **Check Again**.
