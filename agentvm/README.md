# AgentVM

AgentVM runs persistent macOS virtual machines on Apple silicon. Open
`AgentVM.xcodeproj` on a Mac running macOS 27 or later, then run the **AgentVM**
scheme in Xcode. The Manager opens on its local library.

Choose **Create VM…**, pick an existing macOS restore image, and review the
name and resources. Manager opens the console when the restored VM starts.
Continue through macOS Setup Assistant in the console. Closing a console
keeps the VM running. Use **Shut Down** or shut down inside macOS when done.
Each VM remembers its console’s windowed position and size between boots.
If a display is disconnected, AgentVM opens the console on an available screen.

To capture a restored VM as a base, shut down macOS normally in the guest
and choose **Save as New Base…** from the VM’s details. The base captures the
guest’s disk, including accounts and settings. The source VM stays available
with its own disk. From the CLI, use `agentctl vm base save --vm NAME --name BASE`
and `agentctl vm base list`.

In Finder in the VM, open **My Shared Files → AgentVM Setup → AgentVM-Guest**.
Choose **Install & Connect** to install the menu bar app for the guest user.
Opening at login is optional. Manager shows AgentVM-Guest’s connection
independently of the VM’s network setting.

Manager and `agentctl vm` use `~/Library/Application Support/AgentVM` by
default. Set `AGENTVM_STATE_DIR` to the same absolute path for both entry
points to use a different library. To select a path for Manager, set the
variable under Run → Arguments → Environment Variables in a local Xcode
scheme. `agentctl vm --help` lists the available operations.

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

1. Select **AgentVM Prepare Proof** and run `RestoreTests/preparesVMForAssistedRestart()`.
   Its progress window opens at the start of the restore. You can leave this
   test running while away from the Mac. The prepared VM stays stopped.
2. When ready, select **AgentVM Assisted Proof** and run
   `RestoreTests/verifiesPreparedVMAtSetupAssistant()`. On each boot, wait for
   macOS Setup Assistant, click inside the guest, press Command-Q, and choose
   **Shut Down**. The progress window shows the five-minute deadline for each boot.

Point `AGENTVM_PROOF_IPSW` at a local restore image in the scheme’s Test
environment if the proof does not find the cached macOS 27.3 installer in the
reference checkout. The verification uses the saved disk, checks clean
runner exit on both boots, and removes the disposable library on success.
An unsuccessful verification keeps the prepared disk available for retry.

To verify AgentVM-Guest on a prepared VM, select **AgentVM Guest Proof** and
run `RestoreTests/installsGuestAppAndReconnectsOffline()`. Complete Setup
Assistant, install AgentVM-Guest with **Open at login** selected, and shut
down from the guest after **AgentVM Proof Manager** reports **Connected** for
AgentVM-Guest and **Disconnected** for Network. On boot two, sign in to the same
guest account, wait for it to reconnect, and shut down again. Both boots keep
VM networking disconnected. A resumed fixture with AgentVM-Guest already
installed verifies reconnection.
