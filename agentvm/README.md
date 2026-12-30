# AgentVM

AgentVM runs local macOS virtual machines on an Apple silicon Mac running
macOS 27 or later. The project was tested with Xcode 27.3. The companion
AgentVM-Guest app runs on macOS 15 or later inside the VM.

## Quick start

1. Open `agentvm/AgentVM.xcodeproj` in Xcode. Select **AgentVM** on **My Mac**
   and run it. Manager opens your local library.
2. Choose **Create VM…**. Select a cached image or use **Choose Local IPSW…**.
   For a listed image marked **Download**, select it and click **Download &
   Continue**. If you need to find an image first, open **Restore Images…**.
3. Set the name, disk size, CPU, memory, startup networking, and any shared
   folders. Use **Guest Setup** to configure the initial administrator on a
   macOS 27 or later image.
4. Select any [developer tools and installer files](#developer-tools-and-installer-files)
   you want during setup, then create the VM. Manager opens its console after
   the restore and startup.

## Finish guest setup

On a macOS 27 or later image, **Install AgentVM-Guest automatically** sets up
automatic sign-in and opens AgentVM-Guest at login. AgentVM uses temporary SSH
on a private link and verifies that Remote Login is off after a reboot. The
first verified session opens with networking disconnected. If Guest asks for
a connected start to install tools, shut down, select **Connected** under
**Network on Startup**, then start again. Choose **Enable Remote Login (SSH)**
during creation if you want ongoing SSH access instead of automatic Guest
installation.

If you create the administrator manually, finish macOS Setup Assistant and
sign in. On macOS 15 or later, open **My Shared Files → AgentVM Setup →
AgentVM-Guest** in guest Finder. Choose **Install & Connect**. Enable **Open at
login** if you want Guest to reconnect automatically after signing in.

Follow the next action at the top of AgentVM-Guest. Finish any selected tool
installations and choose **Mark Files Done** after using additional files. Under
**Unattended Use**, Guest checks automatic login and whether the idle lock
requires a password. Use the links to open **Users & Groups** or **Lock Screen**,
or choose **Keep Current Settings** if you want to keep your preferences.
Manager and `agentctl vm status` show fresh readings for the signed-in guest
account. A fresh clone can reset the lock delay to **Immediately** even if
the source used **Never**. When a clean Guest shutdown confirms **Never** and
automatic login for the same account, a new direct or base clone can show the
repair once at first login. **Open Lock Screen…** opens Lock Screen in the guest.
Choose **Never**, enter the signed-in user's password and confirm the change.
**Keep Current Settings** keeps the clone's lock delay without dismissing other
issues. A saved administrator password does not authorize this change. If the
source reading was unavailable, review the current setting with **Recheck
Settings**. Display sleep and the screen saver have separate timers.

Use **Review Permissions…** during setup or **Review Guest Permissions…**
later. Access is optional. Guest checks its own Accessibility and Screen
Recording status. Choose a request only for the access you need. Use
**Request Accessibility…** once, then **Review App Access…** if no prompt
appears. On macOS 27.3, the Guest opens **Privacy & Security → System & App
Protection Override**. An empty list can still have an entry under **+ →
Recently Requested → AgentVM-Guest**.

- For unattended automation across all apps in a dedicated, trusted VM,
  choose **Override System Protections**. Review the native warnings and
  confirm in Guest. This lets AgentVM-Guest control apps and settings, read,
  change or delete all VM data, see background windows and capture keystrokes.
  Commands running through Guest may also gain access. Guest Commands still
  require separate approval.
- To limit access, select **Choose Apps** and add only the targets you need.
  **Always** permits unattended control of the selected app. **Ask First**
  can interrupt a command and prompt for temporary access. After approving,
  retry with a fresh command. The choice **Allow Until Tomorrow** expires.
- Use the information button beside AgentVM-Guest to review selected apps.
  To revoke or change scope, select AgentVM-Guest and click **−**. Add it
  again only if needed. You can skip this setup.

Clones can inherit app permissions from the source disk. Review or revoke
access before making a reusable snapshot, and check the clone before running
commands. Recheck after replacing AgentVM-Guest. A new build can change
which permissions macOS recognizes.

Earlier systems can show
**Privacy & Security → Accessibility**. Enable the installed app there or
add `~/Applications/AgentVM-Guest.app` if offered. If macOS asks to reopen
Guest, do so when idle and recheck. **Allowed** reports the app’s current
Accessibility check. It does not show which targets are permitted or prove
that a particular command can control them.

Review Full Disk Access in guest Privacy & Security and
Automation for the specific app requesting control. Check **AgentVM-Guest →
System Events** for shutdown and restart. Command and installer workers run
from AgentVM-Guest.app. Check the actual command or helper separately when it
needs access. Choose **Skip for Now** to continue without grants.
With a [Keychain-enabled build](#guest-administrator-passwords), Guest can
validate a manually created administrator’s password locally. Choose **Save
Password…** in Guest and approve **Authenticate and Save** on the Mac, or
choose **Skip for Now**.

At **Restart to Finish Setup**, choose **Restart VM** or restart normally
inside macOS. **Later** lets you finish configuring Finder, the Dock, and System
Settings first. Sign in to the same guest account after restart. Once Guest
reconnects and setup is complete, its window stays closed at subsequent logins.
Use the Guest menu bar item to reopen it. Manager shows the Guest connection
independently of the VM’s network setting.

## Manage a VM

Select a stopped VM and click its CPU or memory value to open **Hardware
Settings**. For a guest running macOS 13 or later, edit **Shared Folders** in
the VM details, choose **Read Only** or **Read & Write**, and click **Apply**.
Click a folder’s source path to open it in Finder. A running VM shows saved
and boot-only shares. See [live project sharing](#share-a-project-with-a-running-vm).

Set **Network on Startup** before starting the VM. A VM that starts connected
can disconnect and reconnect using the console toolbar. To connect a VM that
started disconnected, shut it down, change the saved startup setting, and
start it again.

Manager and `agentctl vm status --name NAME` warn when two recent readings
from the same guest boot show a difference of at least five minutes. Check the
Mac’s clock first. In the guest, open **System Settings → General → Date & Time**.
To stay offline, turn off **Set time and date automatically** and set the time
manually if permitted. Verify the guest’s UTC time against the Mac with
`date -u` on each system. The warning clears after a fresh reading within the
threshold. Check the clock again after a cold boot or a long suspension.

Use **Open VM Manager** in the console toolbar or `./agentctl vm manager` to
open Manager or bring its existing window forward. Closing the console hides
its Dock icon and keeps the VM running. Choose **Shut Down** in Manager or
the console. A signed-in user with the current AgentVM-Guest can shut down
offline through macOS System Events, even when Guest Commands are disabled.
If the guest needs attention, open the console to check for unsaved changes
or a prompt. Older or unavailable Guest builds use the macOS shutdown request.
**Force Stop…** becomes available if shutdown stalls and can lose unsaved work.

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

Manager and Guest use the repository’s `VERSION` and a shared, automatically
assigned local build number, such as **0.8.2 (Build 52)**. Each Guest build
reserves the next number in `agentvm/.build/AgentVM-build-numbers`. Canceled
builds can leave gaps. Deleting that directory resets the sequence, and other
checkouts have their own numbers. The numbers identify builds within a checkout.

Manager, `agentctl vm status --name NAME` and the Guest comparison show the
installed and offered versions when available. Hover over a version in the
app to see its Git revision and signed ID. Use `agentctl vm status --name NAME --details`
for these details in the CLI. Older Guests may show **Version unavailable**. A new build number
alone never requires replacement.

On ordinary connected and disconnected starts, AgentVM automatically updates a compatible Guest
when the signed copy in AgentVM Setup has different Guest code. Changes to
Manager or the Git revision alone skip replacement. The guest must sign in
and run AgentVM-Guest. The console can stay closed.

Online tools and local Command Line Tools, Homebrew and Xcode installers
require the running Guest to match the signed worker in AgentVM Setup.
When one of these jobs is ready at startup, AgentVM can replace Guest once
to match that worker, even when the source code is unchanged. It checks the
new session before starting the job. If you skip automatic updates or the
replacement cannot be confirmed, the job waits. Finish active work and
choose **Update Guest…** in Manager. Other eligible jobs can continue.

Guest Commands stay disabled unless enabled for this boot. With
`agentctl vm start --name NAME --headless --no-network --allow-exec --wait-for-guest`,
AgentVM waits for the signed replacement and its command session before
reporting readiness. Check Manager or `agentctl vm status --name NAME` for progress.

To skip automatic replacement, turn off **Guest Updates on Startup** in
Manager while the VM is stopped, or pass `--no-guest-update` for one start.
To update a running compatible Guest, finish active work and confirm
**Update Guest…** in Manager. This ends existing command access. To use
commands again, shut down normally and start with Guest Commands enabled.

Older Guests need a one-time manual upgrade. Open AgentVM-Guest from
**My Shared Files → AgentVM Setup** in the console and choose
**Replace & Connect**. If an update fails, check the installed app there
and use the same manual route if needed. Start a new boot with Guest
Commands enabled if access ended.

Use **More Actions** or Control-click the VM’s sidebar row for **Rename…** and
**Clone…**. You can clone a stopped VM and start its copy in one step with
**Clone and Start**.

## Bases and revisions

### Save and clone a base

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

On connection, the installed AgentVM-Guest checks the VM name against the
guest Computer Name and local hostname. It tries to synchronize them once
per requested name. The Bonjour name includes a VM-specific suffix so clones with
similar names remain distinct. Rename a stopped VM and start it to check the
new names. Manager and `agentctl vm status` display the guest’s actual values.
If macOS requires approval, choose **Apply Names…** in Guest or check
**General → About** and **General → Sharing**
inside the guest. A displayed `.local` name does not establish network reachability.

In Manager, select **Temporary VM** in **Clone…** to permanently delete the new
clone and its files after a verified clean shutdown. Shared Mac folders stay
in place. AgentVM forgets the clone’s saved credentials after removal.
Choose **Make Permanent** before shutdown to keep the VM. Restart, Force Stop
and unverified stops keep the clone. Existing temporary clones retain their
Finder Trash policy. Use the info button beside **Temporary** to check the policy.

### Refresh a base

Use **Refresh…** in **More Actions** on a current base revision to open a
writable refresh VM.
**Network on Startup** defaults to **Connected** so the VM can download updates.
Choose **Disconnected** for an offline refresh. On a stopped draft, use
**Install Software…** to queue software. Finish the queue before restarting and
finalizing the draft. In AgentVM-Guest,
the **Refresh** checklist can open **Software Update** in the guest’s System
Settings. When your changes are ready, choose **Restart VM** and then
**Shut Down and Finalize**. Both actions use macOS System Events. Save any
changes if macOS asks. With an older Guest or if Guest becomes unavailable
during shutdown, confirm the native prompt if shown. A refresh with queued
software requires finalization before saving. In Manager, choose **Save as New Revision…**
to update the original base or **Save as New Base…** to publish the refresh
under a separate name at Revision 1. The working VM stays in your library.
**Clone…** and `agentctl vm create --base NAME` use the current revision of the
chosen base. Existing VMs keep their original base revision. Use **Previous
Revisions** to inspect older revisions. The restore image shown for the base
describes where it originated. On that base, choose **Start Refresh VM** to
resume a stopped draft with its saved network setting, or **Open Refresh VM**
to bring up a running draft’s console. Select the draft in the sidebar to
review its settings while stopped.

### Upgrade a VM to a newer base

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
After import, the previous replacement Codex folder stays in a hidden
`.agentvm-codex-import-…` folder in the same guest home.
If AgentVM cannot verify an interrupted import, keep the hidden folders. The
matching `.agentvm-codex-stage-…` file identifies the import folder by its
`operation` value. Check that folder for files you need before making changes.
Use the same shared project paths when resuming. Paths to files outside the
Codex folder keep their original values. Sign in again if Codex prompts for it.

### Test a base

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

## Command line

Build the **AgentVM** scheme in Xcode, then run `./agentctl vm --help` from the
repository root. If you use a build in a different location, set
`AGENTVM_RUNNER` to the built AgentVM executable. Use `./agentctl` in the
examples if `agentctl` is outside your `PATH`.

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

### Start and run commands without a console

Use \`agentctl vm stop --name NAME\` to request shutdown and \`agentctl vm status
--name NAME\` to check progress. Add \`--wait\` to wait up to 90 seconds for a
clean shutdown of the selected boot. If the VM is already stopped, this checks
its last clean shutdown record. Temporary VMs support the request without
\`--wait\` because a clean stop removes the VM from the library.

In Manager, enable **Allow commands from this Mac** on a stopped VM to run
commands as its signed-in guest user. Existing VMs and new clones default to
disabled. The CLI can set the preference when cloning a base. Use
`start --allow-exec` or `start --no-exec` to override it for one run.

```bash
./agentctl vm create --base BASE --name NAME --exec enabled
./agentctl vm start --name NAME --headless --no-network --wait-for-guest
./agentctl vm exec --name NAME -- /usr/bin/uname -a
./agentctl vm exec --name NAME --tty
./agentctl vm console --name NAME
```

Headless start and command access are independent of the network setting.
Start normally returns once the VM is running. With `--wait-for-guest`, it
waits for the command service in that boot and requires command access to be
enabled. The wait defaults to 120 seconds. Override it with
`--guest-timeout SECONDS`. A timeout or interrupted wait leaves the VM running.

Command access requires the current installed AgentVM-Guest in the active
guest user session. Enable Guest's **Open at login** and configure guest
automatic sign-in if you want the session to become ready without using its
console. To update an older Guest, open AgentVM-Guest from **My Shared Files →
AgentVM Setup** and choose **Replace & Connect**. Command access ends when the
guest session goes away or changes. Shut down and start again to restore it.
The signed-in user's lock screen can remain active while commands run.

Pass the command and its arguments after `--`. It starts in the guest user's
home directory. Plain exec streams stdin, stdout, and stderr separately and
returns the command's exit status. With `--tty` the streams use a guest
terminal, with interrupts and resize events from the Mac terminal.
Use `--tty` alone to open the user's shell. Closing the CLI ends the command
session and leaves the VM running.

### Share a project with a running VM

In **Shared Folders**, choose **Add Folder…** or drop one Mac folder on the
section heading. Check the source and guest name, then choose access and
duration. **Read Only** is the initial choice. Manager remembers the last
confirmed access for new folders on this VM, including boot-only shares.
Check access each time. **Read & Write** lets Guest change or delete the real
Mac files. The CLI defaults to **Read Only** unless you pass `--read-write`.
You can also drop one ordinary Mac folder onto the running VM’s console display.
The review starts with **This Boot Only** and the same access choice as
Manager. Choose **Share Now** or **Save & Share Now**. Guest opens the
verified link in its own Finder. Finder may show the underlying mount name.
If the folder was shared but Finder did not open, use the verified path in
**Shared Folders**. Cancel leaves sharing and the remembered choice alone.

**This Boot Only** lasts until shutdown, even if you
close Manager or reopen AgentVM-Guest. **Save & Share Now** also saves the
project for later starts. While stopped, use **Apply** for changes to saved
folders. Shut down to rename, change access or remove a traditional share.

**Save and close open files first.** Live disconnection removes the mapping
immediately. Open handles can fail and writes can be lost. AgentVM cannot
check for open files. The Mac folder stays in place.

For a workspace project, choose **Disconnect Project…** to end access for
this boot. A saved project returns on the next start, or choose **Reconnect
Project…** to restore access now. Wait for the new verified link and reopen
the project. For a boot-only project, use **Add Folder…** to share it again.
**Remove…** also forgets the saved project. If link cleanup is pending, check
the status again when Guest is connected. A local replacement stays in place.

Workspace links require macOS 15 or later and the current installed
AgentVM-Guest. The signed-in user's `~/workspace` is a writable local
directory. Each project links to its own folder under **My Shared Files**.
Local folders can coexist with links. Existing shares retain their original
paths. Check the absolute Guest path in Manager or with `vm share list`.
**Attached** means the folder is already exposed to Guest. Wait for
**Workspace link verified** before using the link. If another item occupies
the name, preserve it and choose another name after shutdown. If Guest
cannot see the share, check the connection and try a normal restart. At the
next ordinary login, Guest removes its own obsolete links and preserves
replacements. A linked Git worktree can build while Git fails if its
`.git` file points outside the share.

```bash
./agentctl vm share add --name "$vm" --folder "$PWD" --share-name Widget
./agentctl vm share add --name "$vm" --folder "$other" --share-name Demo --read-write --this-boot
./agentctl vm share list --name "$vm"
./agentctl vm share disconnect --name "$vm" --share-name Widget --confirm
./agentctl vm share reconnect --name "$vm" --share-name Widget --confirm
./agentctl vm share remove --name "$vm" --share-name Widget --confirm
```

Use `remove` without `--confirm` when stopped. Sharing works without enabling Guest
Commands or networking. With Guest Commands already enabled, compare a
saved file up to 16 MiB using a path relative to that project.

```bash
./agentctl vm share verify --name "$vm" --share-name Widget --file 'Sources/Example.swift'
```

This retries missing or stale reads for up to eight seconds. A successful
check applies to the sampled file at that time. Save and check again after
another edit. A stalled filesystem operation can outlast the retry window.
An open IDE may still hold an unsaved editor buffer. Check the project's
active file and build result separately.

### Use Xcode MCP in a disconnected AgentVM guest

Use a guest with full Xcode, the current AgentVM-Guest, and a signed-in macOS
user. Complete Xcode first-launch setup in the guest. Enable Xcode MCP with
ordinary client and workspace approval. In Manager, add the Mac project
folder to **Shared Folders**. Choose **Read & Write** if the client will edit
the project. Use the path shown by **Copy Guest Path** or `vm share list`.
For a workspace project this is the absolute path under the signed-in user's
`workspace`. For a traditional share it is
`/Volumes/My Shared Files/<share name>/`. Use that guest path in MCP tool
calls and edit the corresponding shared files from the Mac. For a container
client, see [how the same folder appears in all three environments](../docs/managed-mcp.md#offline-xcode-mcp-in-an-agentvm-guest).

With **While Xcode is Open** selected in Guest Xcode’s Intelligence settings,
open the project in Xcode first and approve the named client. In the Xcode
27.3 proof, `XcodeListWindows` returned the underlying My Shared Files path
after opening a workspace link. Use the reported window identifier for builds.
This visible-window route worked while AgentVM’s separate server status
showed **Disabled**. Closing Xcode ends this form of access.

On the Mac, select the VM and the developer directory of the Xcode installation
**inside that VM**.

```bash
vm='My Xcode VM'
developer_dir='/Applications/Xcode.app/Contents/Developer'
./agentctl vm start --name "$vm" --headless --no-network --allow-exec --wait-for-guest
./agentctl vm status --name "$vm"
./agentctl vm exec --name "$vm" -- /usr/bin/env "DEVELOPER_DIR=$developer_dir" /usr/bin/xcrun --find mcpbridge
./agentctl vm exec --name "$vm" -- /usr/bin/env "DEVELOPER_DIR=$developer_dir" /usr/bin/xcrun mcp-server status
```

After a Mac editor saves a shared source file, a fresh guest read may briefly
return the old bytes or report a missing file. This can happen with both
atomic replacement and in-place writes. Before rebuilding, compare the bytes
from the guest with the saved file on the Mac. Use `vm share verify` above
or run the following example from the Mac project folder. Set `guest_project`
to the verified absolute Guest path from `vm share list`. For a traditional
share use its path under **My Shared Files**.

```bash
(
  set -o pipefail
  if /path/to/agentctl vm exec --name "$vm" -- /bin/cat "$guest_project/Example.swift" </dev/null |
    /usr/bin/cmp -s Example.swift -
  then
    printf '%s\n' 'Files match.'
  else
    comparison_status=$?
    printf '%s\n' 'Files differ or could not be read. Check both paths and retry before building.' >&2
    exit "$comparison_status"
  fi
)
```

Use the path to your checkout’s `agentctl`.
Build after the comparison exits successfully. If it fails, check the paths
and retry the comparison. A fixed delay or a matching file size can miss
stale contents.

On a running VM, **Selected Xcode** and **Xcode MCP** in Manager and
`vm status` report the guest's selected developer directory, approval policy
and server activity. The policy action uses the guest's `xcode-select`
installation. A relay with an explicit `DEVELOPER_DIR` can target a different
Xcode. Check that installation separately. A stopped server can start when
a client connects.
An unverified status means AgentVM has no current reading. Check that the
selected Xcode is ready and update AgentVM-Guest if needed.

If this VM’s saved entry needs a check, sign in to the guest and choose
**Guest Administrator → Recheck** in Manager first. If the account changed,
follow [Guest administrator passwords](#guest-administrator-passwords) to
verify a replacement. With a saved administrator for the signed-in guest user, choose **Enable…**
for ordinary approval, or **Allow All Agents…** for an unattended guest.
The same choices are available from the Mac:

```bash
./agentctl vm xcode-mcp --name "$vm" --approval ordinary
./agentctl vm xcode-mcp --name "$vm" --approval all-agents --confirm-all-agents
```

**Allow All Agents** changes Apple's guest-wide permission. Every agent in
that guest can open projects without client or workspace approval, including
projects in writable shares. The setting can persist across restart. Check
each clone separately. A fresh clone of the offline Xcode 27.3 proof VM reported
**Disabled** while its source allowed all agents. Use **Require Approval…** or `--approval ordinary` to
restore ordinary approval. Previously approved clients and workspaces may
retain their grants. Check the resulting permission with `vm status`.

These changes use a scoped Virtio request and the saved guest administrator.
AgentVM invokes the guest’s `sudo` once for the selected Xcode and checks the
resulting permission. If authorization fails, check the guest’s administrator
access and Xcode MCP status before retrying.
They work independently of **Allow commands from this Mac**. The relay itself
still requires guest commands. [Xcode 27 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes)

If Guest is still waiting, open the selected VM's console, sign in and open
AgentVM-Guest. If Xcode MCP reports that permission is disabled, enable the
server with ordinary approval in the guest. Without saved credentials, run the following from the Mac and
authenticate as a guest administrator. Check for `Permission: enabled` before
connecting.

```bash
./agentctl vm exec --name "$vm" --tty -- /usr/bin/sudo /usr/bin/env \
  "DEVELOPER_DIR=$developer_dir" /usr/bin/xcrun mcp-server enable
```

Configure a Mac stdio MCP client to launch the following command with your
absolute Mac path to `agentctl`. Keep stdout and stderr separate by using plain
`vm exec`.

```bash
/absolute/path/to/agentctl vm exec --name "$vm" -- \
  /usr/bin/env "DEVELOPER_DIR=$developer_dir" /usr/bin/xcrun mcpbridge
```

For example, use `codex mcp add guest-xcode --` followed by that command.
In the client, select `guest-xcode` for the VM. The built-in `xcode` preset
uses the Mac's Xcode.
When Apple asks for approval, open the selected guest console with
`./agentctl vm console --name "$vm"`. Approve the client and the intended
workspace inside the guest. When the Xcode app is closed, click the hammer
icon in the guest’s macOS menu bar to check for pending requests from Xcode’s
background service. Close the console after approval. If a request times out
or its approval expires, reconnect and retry the same guest workspace.
[Apple's Xcode MCP guide](https://developer.apple.com/documentation/xcode/giving-external-agents-access-to-xcode)

Closing the client ends its bridge. After a VM restart, start a new MCP
session and complete any approval Xcode requests. If command access was
revoked by a guest login session change, restart the VM to restore access.
To connect from an agent container, use the
[managed guest Xcode relay](../docs/managed-mcp.md#offline-xcode-mcp-in-an-agentvm-guest).

## Sign in with ChatGPT on the Mac

Build AgentVM with [Keychain access](#guest-administrator-passwords). Start sign-in
from your Mac terminal and approve AgentVM’s ChatGPT access in the browser.
The Manager stores the session in its private Mac Keychain group.

```bash
./agentctl vm chatgpt sign-in
./agentctl vm chatgpt status
./agentctl vm chatgpt models
```

Use `chatgpt accounts` to list saved registrations and `chatgpt use ID` to
select one. `chatgpt sign-in --add` registers another account or workspace.
Use `chatgpt sign-in ID` to reauthorize an existing registration, or
`chatgpt sign-out` to end the selected account’s session on the Mac. A
signed-out registration remains selectable for reauthorization.
Use `chatgpt sign-in ID --consent` to enable ChatGPT plan access for a saved
registration that lacks it.

Start the VM with Guest command access enabled. Install Node.js 18.3 or later
on the Mac and the full Codex CLI package in the guest, with
`~/.local/bin/codex` available. Once the guest user signs in, open **Relay** in
the Mac's VM console toolbar and choose **Allow for This VM**. Confirm the
Mac account and guest user. Match the registration ID to `chatgpt accounts`
if saved registrations share an email. AgentVM saves that permission and starts a fresh
relay on later eligible boots, including when the VM starts headless. The relay
works with VM networking connected or disconnected and stays active when you
close the console or change the network setting. Clones start with relay access
off.

Check readiness in **Relay** or `agentctl vm status --name NAME`. Choose **Turn
Off** to stop the VM runner's relay and clear saved permission, or run
`agentctl vm codex --name NAME --disable-relay` with the console closed. Choose
**Retry Relay** if startup fails or you stopped the connection in the guest.

For a connection run by a Mac shell, start the VM and run `--serve`.

```bash
./agentctl vm start --name NAME --headless --no-network --wait-for-guest
./agentctl vm codex --name NAME --online --serve
```

Keep the Mac command open while using the connection. Choose **Open Codex
Shell** from the AgentVM-Guest menu, or use the environment commands printed
by `--serve` in an existing guest shell. Select the native
`agentvm-chatgpt` profile to use the Mac relay from your project directory.

```bash
cd /path/to/project
codex --profile agentvm-chatgpt
codex --profile agentvm-chatgpt exec 'Summarize this project.'
```

AgentVM installs `~/.codex/agentvm-chatgpt.config.toml` and refreshes its
connection settings on each authorization. Local, direct online, and
relayed sessions use the same `~/.codex` history. To use the relay from the
Codex view in ChatGPT desktop and from plain `codex`, choose **Use ChatGPT on
the Mac as Codex Default** in AgentVM-Guest while the relay is ready. Quit and
reopen the desktop app and start a new Codex chat. Guest ChatGPT sign-in is
unnecessary for the configured Codex provider. Codex web search is disabled
while the relay is the default. **Restore Previous Codex Default** recovers
your previous web-search setting and is available even after the relay stops.
If you previously copied
the relay provider into `config.toml` manually, remove those relay settings
before using the automatic action.

If you launch Codex independently in a guest with an HTTP proxy, exempt
`127.0.0.1` from that proxy. For a shell, include it in `NO_PROXY` and
`no_proxy` while retaining your existing exclusions. **Open Codex Shell** and
the AgentVM-managed Codex processes set the loopback exception for you.

For multiple interactive clients on the relay’s App Server, or to resume a
routed conversation with its saved model, use its private socket. Select
the exact routed conversation when resuming. A new session takes its working
directory from `--cd`. A resumed session uses its saved directory.

```bash
relay="unix://$HOME/.codex/agentvm-chatgpt/app-server.sock"
codex --remote "$relay" --cd "$PWD"
codex --remote "$relay" resume THREAD_ID
```

Each grant covers the approved account and guest login for the current VM
boot. The Mac retains the ChatGPT credentials and checks requested models
against the authorized catalog. Closing a guest Codex window keeps the
connection available. **Stop ChatGPT Connection** in AgentVM-Guest stops it
for the current boot. Press Control-C to stop a connection started with
`--serve`. VM shutdown or guest logout also ends the grant. Stop the account's
active relays before signing out or reauthorizing it on the Mac.

For a single Codex session in a Mac terminal, use the foreground launcher.

```bash
./agentctl vm codex --name NAME --online --tty --model MODEL
```

Choose the initial `MODEL` from `chatgpt models`, or omit `--model` to start
with the first model in the account’s catalog. Use Codex’s `/model` to change
models during the session. The foreground route ends when Codex exits.
Update AgentVM-Guest before using the foreground launcher with this build.
For saved conversations, use the exact thread ID on the private socket
shown above. The shared history can contain threads from every provider.

Models that use Code Mode require the matching `codex-code-mode-host`.
Install the full Codex package through **Install Software…** to keep the CLI,
helper and resources together. If you previously installed the CLI alone,
choose the full package in **Installer Library** to upgrade the managed installation.
If you added the helper using the earlier AgentVM instructions, leave its
symlink in place. The upgrade switches both links to the new package and
keeps the old helper file in `agentvm-offline`.

## Guest administrator passwords

In a Keychain-enabled build, **Remember guest administrator in Mac Keychain**
can save the credentials entered for Create VM or a successful setup retry.
Use **Guest Administrator** to remember credentials or forget a saved entry.
Create, setup retry, stopped VMs and exact base revisions allow an unverified
first save. To replace a VM’s saved entry, start the VM, sign in as the local
administrator and open the current AgentVM-Guest. Choose **Update Saved
Credentials…** and **Verify and Save** in Manager. A rejected password leaves
the previous entry in place. **Recheck** tests the saved password without
changing it. Both actions work offline with Guest Commands disabled.

AgentVM-Guest shows the result for the current account, session and saved entry.
For **Recheck** or **Update…** in Guest, open the VM console and approve the
request on the Mac. Update AgentVM-Guest if the controls are unavailable.
**Show Password…** requires authentication on the Mac. Entries belong to
individual VMs and exact base revisions.

After a successful **Verify and Save** or **Recheck** with the current Guest,
AgentVM copies the account-bound password when you clone that VM or save it
as a base. Clones and refresh drafts use the selected base revision’s entry.
Each copy is independent. A replacement VM uses its target revision’s entry.
Start the destination, sign in and choose **Recheck** before using the saved
password for Xcode MCP or saving a new revision or base.
If the signed-in account differs, use **Update Saved Credentials…** instead.
An unverified first save, a rejected recheck or an older Guest without an
account identifier cannot supply a new copy. Test Runs skip credential copying.

To correct a base revision’s saved credentials, select the base in Manager.
For an older revision, expand **Previous Revisions** and select the revision.
Under **Guest Administrator**, choose **Forget Saved Credentials…** and confirm
**Forget**. This immediately removes that revision’s entry from the Mac Keychain.
Choose **Remember…**, enter the account name and password, and click **Save**.
The new entry stays **Unverified** because a base revision cannot run directly.
The manually saved entry won’t carry over to new clones. Verify the password
in a running VM and save a new base or revision for future clones. Updating a
clone’s entry leaves the base entry unchanged.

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

## Library and disk usage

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

Use **Disk Usage…** in Library Options to see allocated space for VM and base
revision disk images. Shared APFS blocks can affect how much space is reclaimed
when an item is deleted.

Use **Delete** in **More Actions** for a stopped VM or base. Deleting the
current base moves its full revision history to Finder Trash. From a previous
revision’s details, **Delete** moves that revision alone. Finish active
operations and remove dependent clones before deleting their base. Trashed
files still use disk space until Finder Trash is emptied.
Control-click a VM or base in the sidebar to use its actions directly.

## Restore images

Manager uses `VZMacOSRestoreImage.latestSupported` to discover a compatible
macOS version and its build. Choose **Check for Latest** to look up that image,
then click its cloud icon to download it. Manager caches the IPSW under
`installers` in the library after Virtualization confirms the
downloaded image's build and host compatibility. Cancelling preserves the
previously selected image. [Apple's restore image documentation](https://developer.apple.com/documentation/virtualization/vzmacosrestoreimage/latestsupported)

In **Restore Images**, use **Load Version List** to fetch the virtual Mac
catalog from IPSW.me. AgentVM remembers the last successful list and shows
the latest listed release per macOS major, previously booted builds in the
catalog, and cached images.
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

## Developer tools and installer files

### Install in a running VM

Open **Library Options → Installer Library…** in Manager. Choose **Import…**
to keep a copy, or **Show in Finder** to add installers to the library’s
`Software` folder. The catalog scans subfolders and keeps distinct releases
with the same filename. Every VM in the library can request these files.

In a running VM, use **Install Software…** in Manager or under **Developer
Tools** in AgentVM-Guest. Choose the exact item and confirm. The VM can
stay offline with Guest Commands disabled. Guest can request the item
while Manager is closed. The runner shares only the selected installer
under **My Shared Files → AgentVM Setup → installers** for that request.
Finish any native approval in Guest. A catalog request grants no access
to saved administrator passwords.

Standalone apps and apps found in ZIP archives or disk images install in
the guest user’s **Applications** folder. Choose an app if several are
available. An existing app with the same name requires manual review.
Packages open in Installer. Unsupported files are available in Downloads
for manual use. Check the result in Guest after a manual handoff.

Expand **Installed Software** in Manager for the last observation and its
time. Use **Refresh** to rescan a connected Guest. Each base revision keeps
its own snapshot. Guests that support single installations can continue
using that workflow until updated. Use **Replace & Connect** to get the
queue and other new features.

### Review software updates

In a running VM or writable refresh draft, expand **Installed Software** and
choose **Check for Updates…**. Update Guest first if this action is missing.
Manager requests a fresh inventory, checks the Installer Library and looks up
available Codex and Homebrew offers on the Mac when applicable. A failed lookup
can leave local offers available. Checking never installs software.

Select individual offers or use **Update All…** to add the newest eligible
offer per product to the selection. Remove any you want to skip, then choose
**Queue Update** or **Queue N Updates**. **Pin** saves an exclusion immediately
for this VM. **Unpin** removes it. Explicit installs use their own selections.
The queue runs the reviewed updates in order. If an installed version changes,
cancel the stale request and check again. An interrupted installation may have
made changes. Use **Check Installation** before retrying.

- **Codex CLI** uses an exact library item or an official download on the Mac.
  The Guest must recognize the installed executable as managed in this session.
  Otherwise use **Install Software…** to select an installer explicitly.
- **Python packages** require a connected Guest and a manually entered exact
  version in an existing named environment. AgentVM checks the interpreter and
  installed version before installing a wheel without changing dependencies.
- **Homebrew formulae** use a fresh core catalog offer and require networking
  in Guest. AgentVM rechecks the named formula with Homebrew before upgrading.
  Homebrew may also upgrade dependencies. Pinned, versioned, ambiguous or
  changed formulae require review. For Homebrew
  itself or Command Line Tools, enter the target and complete the guided steps
  in Guest. **Check Again** verifies the result. These steps never run a bulk
  upgrade. Casks remain manual.
- **macOS** uses Guest Software Update. On a connected VM, an explicit check
  reads the available releases in Guest. If no complete offer is available,
  enter the release and build manually. Approve and restart in Guest. AgentVM checks
  the same account, a new Guest boot, the release and exact build, and fresh
  inventory before continuing. If the result is unclear, use **Check Again**.
  AgentVM does not change networking or install updates on the host.
- **Xcode** still uses **Install Software…** with a newer archive, explicit
  agreement and first-launch verification. Move the old app in Guest first.
  Other apps can use their own updater. These choices stay outside Update All.

Canceling before dispatch leaves the draft usable. An update that may have
changed the VM blocks saving a refresh until verified, even after cancellation.
Recheck the result or complete a new reviewed update for the same product.
If the final update verified a macOS restart, proceed to **Shut Down and
Finalize**. Later changes require another restart. The original base and its
existing clones retain their previous software.

### Install packages in Guest

With a compatible Guest connected, choose **Install Package…** beside
**Installed Software** in Manager or under **Developer Tools** in Guest.
Use **Refresh** in Manager or **Refresh Packages** in Guest to check the
available tools and environments. You can queue requests with Guest Commands
disabled and leave Manager closed when using Guest.

- **Homebrew** uses the guest user’s Homebrew installation. Search by name
  or description. For example, `jq` is a formula and `chatgpt` is a cask.
  Select a result if both types share a name or you see a spelling suggestion.
  **Install** or **Add to Queue** confirms the name and type. Homebrew chooses
  the release in Guest. The catalog version is informational. The queue and
  inventory show the installed version after verification.
- AgentVM caches the official Homebrew core and cask catalogs on the Mac for
  24 hours. Guest can search through its runner with Manager closed and the
  VM offline. Use **Refresh** if the catalog is stale or unavailable. Custom
  taps are outside this workflow. Install Homebrew and its prerequisites
  first. Some casks require interactive installation in Guest Terminal.
- **Python** uses pip in one named virtual environment. Select an existing
  environment or choose **Create Environment…**. Guest uses the first
  available Python 3 from Homebrew, Command Line Tools or Python.framework.
  Environments live under `~/Library/Application Support/AgentVM/Environments`
  in Guest. The picker shows the interpreter version. Enter an optional
  exact numeric **Package version** such as `2.32.5` or leave it blank to
  accept any installed version. New packages and dependencies require wheels.

Guest checks the selected destination before installing or retrying. A
matching installation can be verified offline. New downloads require Guest
networking. Homebrew requests wait for Guest networking after the first
offline check. Connect the VM and choose **Retry** for failed jobs. AgentVM leaves
network settings unchanged. An interrupted job gets a read-only check
before retry. If an environment was renamed or removed, dismiss the request
and select the intended destination again. Guest never falls back to global
Python. A failed creation may leave a partial directory for manual review.

The queue shows the requested package and destination separately from the
verified version. **Cancel** requests that Guest stop the running package
manager. Check for partial changes before retrying. **Installed Software**
groups formulae, casks and Python packages by destination. Multiple installed
versions can appear as **Version unconfirmed**. Refresh after changes made
outside AgentVM.

### Choose an installation source

Choose a product in **Install Software…**. **Installer Library** uses a local
copy. Importing a renamed installer under its product keeps it associated with
that tool. The library is visible to every VM in it. Guest verifies the actual
installer before use.

**Install Online in Guest** uses macOS for Command Line Tools, the official
Homebrew installer or update, or the official Codex CLI installer. These jobs
wait for Guest networking. Other jobs without a dependency on them can proceed.
Choose **Connected** for a dedicated start or queue the job for a later boot.
Approve native prompts in Guest. If an installation is interrupted, check its
result and confirm any open installer has finished before retrying.

### Download Codex CLI

Expand **Download Codex CLI** in the Installer Library or select **Codex CLI**
and **Download on Mac** in **Install Software…** in Manager or Guest.
**Check Releases** lists recent stable
Apple silicon packages from OpenAI’s GitHub releases. It skips pages of
prereleases and shows the first page with compatible packages, searching up
to 60 releases. Use **Find Version** for a specific release or if the search
reaches its limit. Check the displayed size before choosing **Download**
or **Download & Install**. The Mac fetches and verifies the package. Guest
networking and Guest Commands stay unchanged. The VM runner can serve Guest
requests while Manager is closed.

For **Latest Compatible**, the runner resolves the release when the job
starts. A larger package waits for approval. Choose **Check Releases** and
approve the displayed size for the existing job. An exact selection and an
already resolved job keep the same release on retry. If the release list is
unavailable, use an existing local installer or import the exact file.
**Latest Compatible** in the local installer picker only searches the library.

The Mac checks the byte count, SHA-256 and package manifest before publishing
the download. A verified copy can serve multiple VMs. Canceling a request
leaves other consumers intact. For Xcode and Command Line Tools, use Apple’s
download page in a browser and sign in there if required. Import Homebrew,
other apps and custom packages manually.

### Installer storage

Choose **Library Options → Installer Library… → Manage Storage…**. Products
are ranked by combined file size. Expand a product to see versions, origin,
pins and use. Actual reclaimed space depends on shared storage.

**Keep All** is the default. **Review Cleanup…** previews the files to keep
and remove. Choose **Remove Now** or **Enable Automatic Cleanup** for that
product. Automatic cleanup runs after a new managed download. Only verified
managed downloads are eligible. Manual imports, unknown files, pins, queued
or active installers and ambiguous versions are protected. Review a new
preview if a file, pin or queue changes before confirmation.

### Installation Queue

Expand **Installation Queue** beside **Installed Software** in Manager or
in Guest’s **Install Software…** sheet. Use **Add to Queue** while a job
is in progress. Use **Requires** to wait for another job’s verified result.
Failure or cancellation blocks dependent jobs. Other ready jobs can continue.
Use **Move Earlier**, **Move Later** or **Cancel** on waiting jobs.
**Pause** lets the current job finish and keeps the queue paused across
restarts. **Resume** continues the queue.

Each VM keeps its own queue. Clones and base revisions do not inherit it.
After an interruption, Guest checks the installed result before offering a
retry. If the result is unknown, check the installation in Guest first.
**Dismiss** removes an unresolved request from active work and leaves its
dependents blocked. **Clear Completed** retains results still needed by
another job.

For a stopped VM, choose **Install Software…** and **Install on Next Startup**.
Choose **Selected Version** to keep the exact Codex package or **Latest
Compatible** to select the newest supported local Codex package when the
job begins. Guest keeps that selection for retries. If a package disappears,
refresh the library and choose again.

**Start VM and Install Now** shows networking and Guest Commands for this
boot, initially using the VM’s saved settings. Local installers work with
either network setting. **Shut Down When Finished** works with either network
setting when Guest Commands are disabled. It applies only to that boot
and job. Editing the queue, pausing, failure, interruption or an outstanding
setup step cancels automatic shutdown. If startup fails, the saved job
remains available in the queue.

Installing an Xcode archive through **Install Software…** includes accepting the [Xcode and Apple SDKs Agreement](https://www.apple.com/legal/sla/docs/xcode.pdf)
in this VM and installing required first-launch components. Review the
agreement before submitting the installation. AgentVM uses the native
administrator prompt in Guest for Xcode, even with a verified saved
administrator. AgentVM checks the signed build and verifies first-launch readiness
from the guest account. Optional platforms, UI automation and Xcode MCP access
remain separate.

The queue shows archive preparation, the native approval request, signed
verification and first-launch progress. Verification can take several minutes.
If an installation is interrupted, use **Check First Launch** on that job.
AgentVM checks the signed build and readiness in Guest without staging the
archive or running setup again. A matching ready build completes the original
job. If setup is still pending, **Finish Setup** can retry the required steps
for that build. You can also choose **Open Xcode for Setup**, finish the native
prompts and check again. If the installation stopped before AgentVM recorded
the signed build, inspect Xcode in Guest and explicitly choose an installer
to recover the job.

### VM attention and notifications

Manager marks requests in the sidebar and offers **Open Console**. The
console’s **Hide Notices** removes the overlay. Use the highlighted bell
in the toolbar to restore it. **Stop Waiting** ends AgentVM’s shutdown
tracking. macOS may still shut down. Check the VM before retrying.

Choose **Library Options → Enable VM Notifications…** to receive background
alerts for requests that need interaction. The console, sidebar and
`vm status` continue to show requests when alerts are disabled.
Guest name differences stay in Manager and the console. AgentVM sends one
alert per unresolved background request. Manager checks for obsolete alerts
when it opens and while it runs. An old alert cannot open a different boot.
Alerts from older builds without a library identity may remain visible.
Open the VM directly in Manager to check its current requests.

### Install during setup or refresh

In **Create VM**, use **Install Software…** to choose products and sources.
The setup plan tracks required jobs in the VM’s installation queue. Work
starts after Guest connects and private setup finishes. Review the queue
for native prompts and retries. Required work must finish before the setup
restart. For a refresh draft, use the same queue. After changes, restart and
finalize the draft before saving a revision or a new base. Clones start
with an empty queue.

For local Command Line Tools, approve the administrator prompt in Guest.
Online Command Line Tools uses macOS’s normal installer prompt. The saved
administrator option for installation has been removed. Saved credentials
remain available for account verification and other authorized operations.

For online installation, choose **Install Online in Guest** and use a
connected start. Apple’s Command Line Tools installer presents its
own approval. A fresh Homebrew setup may ask for administrator approval in guest
Terminal. Guest verifies the tool versions and runs `brew update` for an
existing Homebrew installation. Codex CLI sign-in happens after installation.
[Command Line Tools](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools/)
· [Homebrew installation](https://docs.brew.sh/Installation)
· [Codex CLI](https://learn.chatgpt.com/docs/codex/cli)

For local Command Line Tools or an official Homebrew `.pkg` (7.0.4 or later),
choose **Installer Library**. Both work when connected or disconnected.
Approve the native prompt in Guest. Homebrew requires developer tools.
For these local installers and Xcode, the signed Guest worker checks the live
request before showing the prompt and again after approval. If the Guest session,
installer or worker changes, review the installation again in Manager. A saved
administrator password cannot replace this approval. The VM socket identifies
the VM, so it cannot prove which Guest process requested access. A request that
has already started may still finish after a disconnect.
When connected, the Homebrew package can fetch a newer stable release.
AgentVM checks the selected package and its receipt, then reports the
installed version from `brew --version`. Use a disconnected VM to install
the packaged release.
For Xcode and Command Line Tools, **Browse Apple Downloads…** opens Apple’s
filtered download list.

For offline Codex CLI setup, select
`codex-package-aarch64-apple-darwin.tar.gz` from the [official Codex releases](https://github.com/openai/codex/releases/latest).
Guest checks the package layout and OpenAI signatures and installs it for
the signed-in guest user. In guest Terminal, run `~/.local/bin/codex --version`
even if `~/.local/bin` is missing from your PATH. Use the same picker with a
newer archive to update.
To use the Mac’s ChatGPT plan in a disconnected guest, follow
[Sign in with ChatGPT on the Mac](#sign-in-with-chatgpt-on-the-mac).

### Share additional files

Enable **Additional Files** and choose **Add Files or Folders…** to share items
for manual use. Find them under
**My Shared Files → AgentVM Installers → Additional Files** until the VM shuts
down, or choose **Open Additional Files** in AgentVM-Guest. Choose **Start VM**
when you only want to share files.

On a stopped VM, choose **Share Additional Files for Next Boot…** under
**More Actions**. In **Create VM**, select files separately from software.
The read-only share becomes available after temporary SSH retirement when
using automatic Guest setup. During guided setup, choose **Mark Files Done**
in AgentVM-Guest or **Mark Additional Files Done** in Manager while the
files are shared.
If a saved file changes or disappears, shut down and use **Retry Additional
Files…**. The file share is independent of queued software.

## Developer testing

See [AgentVM testing](TESTING.md) for Swift formatting and linting, the default
Mac test suite, and the opt-in live proofs.
