# AgentVM

AgentVM runs persistent macOS virtual machines on Apple silicon. Open
`AgentVM.xcodeproj` on a Mac running macOS 27 or later, then run the **AgentVM**
scheme in Xcode. The Manager opens on its local library.

Choose **Create VM…**, pick an existing macOS restore image, and review the
name and resources. Manager opens the console when the restored VM starts.
The **Restore Image** menu lists compatible, cached downloads and includes
**Choose Local IPSW…** for an existing file. Open **Restore Images…** to check
Apple's latest compatible release for this Mac and download it to the
AgentVM library's `installers` folder. Download progress and cancellation are
in that sheet. Choose the cached image in Create VM once it is ready.
For macOS 27 or later, **Guest Setup** can create the initial administrator on
the first startup. Choose **Install AgentVM-Guest automatically** to turn on
automatic sign-in and have AgentVM-Guest open at login. AgentVM uses temporary
SSH on a private network, verifies that SSH is off after a restart, and opens
the console with networking disconnected. To connect, shut down, set **Network
on Startup** to **Connected** in Manager, then start the VM. While a VM is
stopped, its startup preference is editable in Manager. A VM that starts
connected can disconnect and reconnect from the console during that boot.
**Enable Remote Login (SSH)** is available as a separate
choice for ongoing SSH access. Sign in with the new account, or
use macOS Setup Assistant when creating the administrator manually. Closing a console
keeps the VM running. Use **Shut Down** or shut down inside macOS when done.
Each VM remembers its console’s windowed position and size between boots.
If a display is disconnected, AgentVM opens the console on an available screen.
System shortcuts stay on the Mac by default. Click the keyboard icon in the
console toolbar to send supported shortcuts to the VM. Click it again to
return them to the Mac. The setting lasts for the current VM run.

Use **Send Mac Clipboard to VM** in the console to copy plain text from the
Mac, then paste normally inside the guest. Use **Copy VM Clipboard to Mac**
after copying plain text in the guest. If the Mac clipboard changes during
the transfer, AgentVM keeps the newer contents. The signed-in guest needs the
current AgentVM-Guest app running. This works with VM networking disconnected.
To update, open AgentVM-Guest from **My Shared Files → AgentVM Setup** and
choose **Replace & Connect** when the builds differ.

To capture a restored VM as a base, shut down macOS normally in the guest
and choose **Save as New Base…** from **More Actions**. The base captures the
guest’s disk, including accounts and settings. The source VM stays available
with its own disk. From the CLI, use `agentctl vm base save --vm NAME --name BASE`
and `agentctl vm base list`.

Select a saved base under **Bases** and choose **Clone…**. The new
VM inherits the base’s guest files, accounts, and settings and appears in the
library stopped. Its disk writes are private to that VM. Use
`agentctl vm create --base BASE --name NAME` for the same operation from the CLI.
Networking is disconnected by default and can be enabled when creating the
VM. Each start uses the saved setting. `agentctl vm start --name NAME --no-network`
forces a disconnected start for that boot. Both `create --ipsw` and `create --base`
accept `--network connected` or `--network disconnected` to set the preference.
Clones inherit guest settings, including any enabled Remote Login service.

In Manager, select **Temporary VM** in **Clone…** to move the clone to Finder
Trash after a clean guest shutdown. AgentVM then forgets any saved credentials
for that clone. Use **Make Permanent** while the VM is running or stopped to
keep it. A guest restart or Force Stop keeps the temporary clone in the library.

Use **Refresh…** in **More Actions** on a current base revision to open a
writable refresh VM.
**Network on Startup** defaults to **Connected** so the VM can download updates.
Choose **Disconnected** for an offline refresh. On a stopped draft, use
**Developer Tools…** to start it with selected installers. In AgentVM-Guest,
the **Refresh** checklist can open **Software Update** in the guest’s System
Settings. When your changes are ready, restart and then choose
**Shut Down and Finalize**. Confirm the native macOS prompt if shown. You can
also shut down the VM normally. In Manager, choose **Save as New Revision…**
to update the original base or **Save as New Base…** to publish the refresh
under a separate name at Revision 1. The working VM stays in your library.
**Clone…** and `agentctl vm create --base NAME` use the current revision of the
chosen base, and existing VMs keep their exact original disk dependency. Use **Previous Revisions** to
inspect older revisions. The restore image shown for the base describes where
it originated. On that base, choose **Start Refresh VM** to resume a stopped
draft with its saved network setting, or **Open Refresh VM** to bring up a
running draft's console. Select the draft in the sidebar to review its settings
while stopped.

On a stopped VM with a saved base, choose **Upgrade Base…** in **More Actions**.
Select a newer revision or a different base, review the carried-over CPU,
memory, startup networking, and shared folders, then choose **Create Replacement**.
The replacement starts from the selected base and waits in Manager for you to
start it. Guest-local files and settings stay with the original VM. To go back,
shut down the replacement, follow **Original VM**, and start it. Shared Mac
folders keep their contents across both VMs.

Enable **Copy Codex data** before creating the replacement to copy the original
Codex folder for the same macOS user. From **Codex Migration** on the
replacement, start the original to copy its data, then start the replacement
to import it. Open the current AgentVM-Guest in each VM and keep Codex closed
during the transfer.

Import replaces the persistent contents of the replacement’s standard `~/.codex`
folder, including settings, conversations, and file-based sign-in in `auth.json`.
The replacement keeps its installed Codex packages. Keychain sign-in stays with
its VM. A replacement with existing conversations or a different sign-in is
protected. Sign out of a different account in the replacement before retrying.
Use the same shared project paths when resuming. Paths to files outside the
Codex folder keep their original values. Sign in again if Codex prompts for it.

On a saved base, choose **Test Run…** in **More Actions** to check that macOS
starts and AgentVM-Guest connects while networking is disconnected. AgentVM
requests a clean shutdown and removes the temporary VM after a pass. If Guest
does not connect, open the test console, sign in, and open AgentVM-Guest. Choose
**Check Again** to continue checking that boot, or shut it down and discard it.
If macOS asks you to confirm shutdown, AgentVM opens the test console.
After a pass, open **Guest Details** to see the macOS version and build,
free storage, and tools detected at standard installation paths inside the
test VM. Older AgentVM-Guest versions can still pass with details unavailable.
The CLI uses `agentctl vm base test --name BASE` with the same test controls.

With a macOS 27 or later IPSW, the CLI accepts `--guest-user NAME` and
`--password-stdin` on `agentctl vm create --ipsw FILE`. Supply the password
as a single UTF-8 line on standard input. Add `--guest-full-name NAME` to set
the display name. Choose `--install-guest` for automatic installation or
`--enable-ssh` for ongoing Remote Login. AgentVM keeps the
account settings in its library and uses the password only for the startup
request. If startup needs a retry, use **Finish Guest Setup…** in Manager or
`agentctl vm start --name NAME --password-stdin` with the original password.
Once automatic setup has turned off SSH, **Finish Verification** or
`agentctl vm start --name NAME` resumes without the password. If AgentVM cannot
verify SSH retirement, the guest stays isolated.

In a Keychain-enabled build, **Remember guest administrator in Mac Keychain**
can save the credentials entered for Create VM or a successful setup retry.
Use **Guest Administrator** in a VM or base revision to remember credentials
manually, update them, or forget the saved entry. **Show Password…** requires
authentication on the Mac. Recording an existing password does not change or
verify it in the guest. Entries belong to individual VMs and exact base revisions.
Renaming keeps the saved entry. Deleting a VM or base in Manager forgets the
saved entries for the items moved to Finder Trash. If you put the files back,
you can save the guest password again from **Guest Administrator**.
A Finder copy of the same library shares those Keychain entries.

In an ordinary VM, open AgentVM-Guest and choose **Request Saved Administrator
Password…**. Click **Approve Password Request…** in the console toolbar.
The Mac authentication prompt names the VM and guest account. After approving,
choose **Copy Password** inside the guest.
AgentVM clears that clipboard entry after 30 seconds if it is still current.
The console’s copy-to-Mac action skips the password entry. Other apps inside
the VM can read its clipboard.

To enable Keychain access in a local build, provision `local.agentctl.AgentVM.Manager`
for Mac development in Xcode and add these settings to the ignored
`agentvm/Signing.local.xcconfig`:

```text
DEVELOPMENT_TEAM = YOUR_TEAM_ID
CODE_SIGN_ENTITLEMENTS = AgentVM-Keychain.entitlements
CODE_SIGN_IDENTITY = Apple Development
CODE_SIGN_STYLE = Automatic
```

In Finder in the VM, open **My Shared Files → AgentVM Setup → AgentVM-Guest**.
Choose **Install & Connect** to install the menu bar app for the guest user.
The installed app opens its window until initial setup reaches AgentVM.
Closing the window keeps the app running. Use **Open AgentVM-Guest…** in its
menu to see connection details again. Opening at login is optional.
Manager shows AgentVM-Guest’s connection independently of the VM’s network setting.

Manager and `agentctl vm` use `~/Library/Application Support/AgentVM` by
default. Click the library path in Manager to open it in Finder. Use **Choose
Library…** in the adjacent Library Options menu. The chooser starts at the
current library. A valid existing library opens directly. If the folder is
empty or contains only cached installers, choose **Create Library** to
initialize it. AgentVM saves the choice for Manager and `agentctl vm`.
To relocate the current library, shut down its
VMs, move the folder in Finder, and choose its new location in Manager.
Set `AGENTVM_STATE_DIR` to use a specific library for a separate run. This
setting takes precedence over the saved location. `agentctl vm --help`
lists the available operations.

Use **Delete** in **More Actions** for a stopped VM or base. Deleting the
current base moves its full revision history to Finder Trash. From a previous
revision’s details, **Delete** moves that revision alone. Finish active
operations and remove dependent clones before deleting their base. Trashed
files still use disk space until Finder Trash is emptied.
Control-click a VM or base in the sidebar to use its actions directly.

## Installer discovery

Manager uses `VZMacOSRestoreImage.latestSupported` to discover a compatible
macOS version and its build. It starts the IPSW download after confirmation
and publishes the file to the local cache after Virtualization confirms the
downloaded image's build and host compatibility. Cancelling preserves the
previously selected image. [Apple's restore image documentation](https://developer.apple.com/documentation/virtualization/vzmacosrestoreimage/latestsupported)

In **Restore Images**, use **Load Version List** to fetch the virtual Mac
catalog from IPSW.me. AgentVM remembers the last successful list and shows
one latest listed release per macOS major alongside every cached image.
Use **Check for Latest** to ask Apple which latest image this Mac supports.
Links from IPSW.me must use Apple's CDN, including any redirects. AgentVM
verifies the exact version, build, and host compatibility before caching them.
[IPSW.me virtual Mac catalog](https://ipsw.me/VirtualMac2,1/)

**Booted on This Mac** marks an exact build that an AgentVM proof observed at
Setup Assistant. The label’s help gives the date and host macOS build. Boot
history is specific to this Mac and survives removal of the downloaded IPSW.
In **Create VM**, choose an image marked **Download** and click **Download &
Continue** to get it without leaving the form. Create becomes available after
AgentVM verifies the image and the form satisfies its resource requirements.
Control-click a cached image in **Restore Images** to move that installer to
the Finder Trash. AgentVM blocks removal while a restore is using the image.
The **on disk** value describes file allocation. Shared APFS blocks can affect
the space reclaimed when the trash is emptied.

On a stopped VM running macOS 15 or later, choose **Developer Tools…** from
**More Actions**. Select local Apple installers for Xcode, Command Line Tools,
or both, then choose **Start VM and Install**. AgentVM-Guest reads the archives
directly from the read-only **AgentVM Installers** share. The VM can stay offline.
Approve installation in the guest's macOS administrator prompt, then follow
progress in Manager. If Xcode needs first-launch setup, open it in the guest
and follow its prompts. To update AgentVM-Guest, open it from **My Shared Files →
AgentVM Setup** in Finder.

For a standalone local Command Line Tools installation, enable **Use saved
administrator for Command Line Tools** to use this VM’s saved guest password
once. If AgentVM cannot use it, approve the installation in the guest. Online
Command Line Tools uses macOS’s normal installer prompt.

Homebrew, Codex CLI, and Command Line Tools default to online installation from
**Developer Tools & Files** in Create VM or **Developer Tools…** on a stopped
VM. Use a connected startup. Apple’s Command Line Tools installer presents its
own approval. A fresh Homebrew setup may ask for administrator approval in guest
Terminal. Guest verifies the tool versions and runs `brew update` for an
existing Homebrew installation. Codex CLI sign-in happens after installation.
[Command Line Tools](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools/)
· [Homebrew installation](https://docs.brew.sh/Installation)
· [Codex CLI](https://learn.chatgpt.com/docs/codex/cli)

For offline setup, select **Local File** for Command Line Tools or for an
official Homebrew `.pkg` (7.0.4 or later). Guest installs
it from **AgentVM Installers** after native administrator approval and verifies
the package version. For offline setup, start with networking disconnected.
If the saved plan also includes online tools, finish those first and then start
the VM again to install the local Homebrew package.

For offline Codex CLI setup, choose **Local File** and select
`codex-aarch64-apple-darwin.tar.gz` from the [official Codex releases](https://github.com/openai/codex/releases/latest).
Guest verifies the OpenAI-signed Apple silicon executable and installs it for
the signed-in guest user. In guest Terminal, run `~/.local/bin/codex --version`
even if `~/.local/bin` is missing from your PATH. Use the same picker with a
newer archive to update. The release archive contains the standalone CLI.
Sign-in and use of online services require a connection.

Enable **Additional Files** and choose **Add Files or Folders…** to share items
for manual use. Find them under
**My Shared Files → AgentVM Installers → Additional Files** until the VM shuts
down, or choose **Open Additional Files** in AgentVM-Guest. Choose **Start VM**
when you only want to share files.

In **Create VM**, use the **Developer Tools & Files** section to select the same installers
and files ahead of time. AgentVM mounts them on the first ordinary boot. If you
enable automatic Guest setup, the share becomes available after temporary SSH
has been turned off and verified. Otherwise, sign in and open AgentVM-Guest
from **My Shared Files → AgentVM Setup** to start the selected tool installation.
Additional files are available in Finder as soon as the share is mounted.

You can drop files and folders from Finder on the corresponding picker controls.
Drop each installer on its tool row and put manual files in **Additional Files**.

In the installed **AgentVM-Guest** window, use **Developer Tools** to choose a
local Xcode `.xip` or `.aea`, or a Command Line Tools `.dmg` or `.pkg`. macOS
opens the selected file. Finish in Archive Utility or Installer as directed,
then choose **Check Installation**. Copy Xcode archives from read-only shares
to guest Downloads before expanding them. AgentVM-Guest requires macOS 15 or later.

Manager’s **Browse Apple Downloads** opens the relevant Apple download search
in your browser. AgentVM-Guest uses the [public release list](https://xcodereleases.com/api/1/released.json)
to find releases that match the guest's macOS version and Apple's published
support ranges. Xcode archive links go to Apple. For Command Line Tools, the
sheet opens Apple's filtered download list, where you can check package requirements.
[Apple's Xcode system requirements](https://developer.apple.com/xcode/system-requirements)

## Swift style

Use the formatter included with Xcode. Both commands use the same project
configuration and cover the Manager and its Mac proofs.

```bash
bash agentvm/swift-style.sh format
bash agentvm/swift-style.sh lint
```

Xcode builds run strict linting. Swift 6 concurrency checking and Swift
warnings-as-errors apply to the project.

## Mac proofs

Use **AgentVM Mac Proofs** on **My Mac** for the unattended fixture tests.
For a real restore and restart, use these focused tests in Xcode.

With a Keychain-enabled build and the Mac unlocked, run these tests individually
in **AgentVM Keychain Proof**. They use synthetic entries for one VM and two
base revisions in an owned proof library.

1. Run `VMAdministratorKeychainTests/savesVMAndBaseRevisionPasswordsBeforeRebuild()`.
2. Choose **Product → Clean Build Folder** and rebuild with the same signing team.
3. Run `readsRenamedVMAndExactBaseRevisionPasswordsAfterRebuild()`.
4. Run `removesTheIsolatedKeychainProof()` to remove all proof entries and files.

In the same scheme, run `VMDeveloperToolsProofTests/preparesGuestForSavedAdministratorCLT()`
and then `installsAndCompilesCLTWithTheSavedAdministrator()`. The first test
prepares a copy of the reusable restore seed. The second verifies offline
installation and compiles and runs a program in the guest without typing the
synthetic guest password. The cached Apple installer stays on the Mac.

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

1. Select **AgentVM Prepare Proof** and run `RestoreTests/preparesVMForAssistedRestart()`.
   Its progress window opens at the start of the restore. You can leave this
   test running while away from the Mac. The restored VM stays stopped as a
   reusable seed. Subsequent runs reuse it and copy just the disk and platform
   files into a disposable proof workspace.
2. When ready, select **AgentVM Assisted Proof** and run
   `RestoreTests/verifiesPreparedVMAtSetupAssistant()`. On each boot, wait for
   macOS Setup Assistant, click inside the guest, press Command-Q, and choose
   **Shut Down**. The progress window shows the five-minute deadline for each boot.

Point `AGENTVM_PROOF_IPSW` at a local restore image in the scheme’s Test
environment if the proof does not find the cached macOS 27.3 installer in the
reference checkout. Verification checks clean runner exit on both boots and
removes the working copy on success. An unsuccessful verification keeps the
working copy available for retry.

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

Run the named `VMDeveloperToolsProofTests` individually under the same scheme.
For Xcode, run `preparesGuestForXcodeInstallation()` and then
`installsAndVerifiesXcodeThroughManagerInAnOfflineGuest()`. The first test
prepares a disposable copy of the saved seed and retires temporary SSH. The
second boots that copy offline and removes it when the proof ends. For Command
Line Tools, run `installsAndCompilesWithCLTThroughManagerInAnOfflineGuest()`.
In **AgentVM Installer Proof**, start the installation from **Developer Tools…**
using the named local Xcode 27.3 or Command Line Tools 27.3 artifact. Approve
the native prompt with the disposable guest account. The CLT proof requires a
matching package receipt and a successful compile, link, and execution. The
Xcode proof checks the installed version, build, and first-launch status.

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
