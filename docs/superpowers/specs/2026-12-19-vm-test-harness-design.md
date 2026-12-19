# VM Test Harness: Real Transfers Between the Host PC and the Win10 VM

**Issue:** #13
**Date:** 2026-12-19
**Status:** Design (the headless mode has its own spec, which waits for owner approval)

## Why

Agents verify desktop changes by building and reading code. Nobody runs a real transfer until a person does it by hand, so a broken send path can reach `main` with green tests. This harness lets an agent run a real transfer between the host PC and the `Win10` VirtualBox VM, over both LAN-direct and WebRTC, and collect the logs from both machines. The agent needs no person, apart from the VM password that OpenChamber stores once.

## Done when (from the issue)

An agent can send a folder of test files from the host to the VM and back, over LAN-direct and over WebRTC, and attach both log files to the PR. The `testing-edzio` and `debugging-edzio` skills describe the harness.

## Goals

- Drive the real published `Edzio.Desktop.exe` on both machines through UI Automation (UIA). The test covers the same code path a user takes: Home, Receive, Send, file picker, pairing code.
- Prove which transport carried each transfer from the log line `Channel established: <type>`, on both machines.
- Verify every received file by SHA-256 against the source.
- Leave the VM as the harness found it: the NIC goes back to bridged after a WebRTC run, also when the run fails.
- Never write the VM password to a file, a log, the console, a commit or a PR.

## Non-goals

- Specifying the test-only headless send/receive mode. It has a separate spec (`2026-12-19-headless-transfer-mode-design.md`), which the owner approved on 2026-12-19. The harness uses it for the VM-to-host WebRTC scenario and for nested folders.
- Running in CI. The harness needs this PC and its VM.
- Instant (nearby-device) send. It needs an Accept click on the receiver. The UIA layer gets the AutomationIds for it, but the transfer scenarios use the pairing-code flow, because that flow runs `TransferChannelNegotiator` and so covers both transports.
- Nested folders. The Send page picks files only (`FilePicker.PickMultipleAsync`, `SendViewModel.cs:117`), and drag-and-drop skips folders (`SendPage.xaml.cs:33`). The harness sends a flat folder by picking every file in it.

## Anti-goals

- A harness that passes when the transfer used the wrong transport. Each scenario asserts the channel type on both sides.
- A harness that kills or changes the user's own Edzio instance on the host. If another `Edzio.Desktop` process runs from a different path, the harness stops with an error.
- Product behavior changes. The product changes are `AutomationId` attributes and the opt-in `TransferPathOptions` parameter, whose default keeps today's behavior.

## Approaches considered

1. **UI Automation against the real app (chosen).** PowerShell drives the MAUI app through `System.Windows.Automation`, which ships with Windows PowerShell 5.1 on both machines. It needs only stable `AutomationId`s in XAML. It exercises the real UI and DI wiring. Cost: UIA is slower and more brittle than a direct API call, and the VM side must run inside the logged-in user's session.
2. **Test-only headless mode that calls `Edzio.Core` directly.** Faster and steadier, and it can send nested folders. It does not cover the desktop UI, and the issue says to build it only after its spec is approved. It is specified separately as a later addition.
3. **Drive the app through simulated mouse clicks and keystrokes.** Rejected. It depends on screen coordinates and window focus, and it breaks when the VM or host window moves.

The harness combines approaches 1 and 2. In every Done-when run the sender is `Edzio.TransferCli` and the receiver is the desktop app, driven through UIA. The sender avoids the UI because of the native file picker (section 7).

## Design

### 1. AutomationIds

Every control that a test reads or clicks gets an `AutomationId`, named `<Page><Control>`:

| Page | Controls |
| ---- | -------- |
| Shell | `ConnectionStatusMessage`, `ConnectionTryAgainButton` |
| Home | `HomeSettingsButton`, `HomeReceiveButton`, `HomeSendButton`, `HomeNearbyPeersList`, `HomeNearbyPeerName`, `HomeNearbyPeerSendButton` |
| Send | `SendPickFilesButton`, `SendSelectedFilesList`, `SendPairingCodeEntry`, `SendNowButton`, `SendConnectingIndicator`, `SendStatusLabel`, `SendCompleteLabel` |
| Receive | `ReceiveConnectingIndicator`, `ReceivePairingCodeLabel`, `ReceiveCodeStatusLabel`, `ReceiveProgressStatusLabel`, `ReceiveCompleteLabel`, `ReceiveCompleteStatusLabel`, `ReceiveOpenFolderButton`, `ReceiveInitialStatusLabel` |
| Settings | `SettingsDownloadLocationEntry`, `SettingsChangeDownloadLocationButton`, `SettingsResetDownloadLocationButton`, `SettingsSignalingUrlEntry`, `SettingsResetSignalingUrlButton`, `SettingsTurnUrlEntry`, `SettingsTurnUsernameEntry`, `SettingsTurnCredentialEntry`, `SettingsBuildInfoLabel` |
| TransferProgressView | `TransferProgressBar`, `TransferSpeedLabel`, `TransferRemainingLabel`, `TransferTransferredLabel` |

`TransferProgressView` appears on Send and Receive. Only one page is visible at a time, so the shared ids do not collide in practice. Tests read the page-specific status labels.

### 2. Scripts (`scripts/vm-harness/`)

All scripts run in Windows PowerShell 5.1 or PowerShell 7 on the host. Scripts that run inside the VM target Windows PowerShell 5.1, because the VM may not have PowerShell 7.

| Script | Purpose |
| ------ | ------- |
| `VmHarness.psm1` | Shared host-side functions: find `VBoxManage.exe`, run guest commands, copy files to and from the guest, read the guest IP from `/VirtualBox/GuestInfo/Net/0/V4/IP`, start a guest program in the logged-in user's session, switch the NIC, take screenshots. |
| `EdzioUia.psm1` | UIA functions shared by host and guest: start and stop the app, wait for an element by AutomationId, click, set text, read text. It can also drive the Windows file-open dialog, but only the optional picker test uses that. |
| `Invoke-GuestUia.ps1` | Runs inside the VM. Takes one action (`Receive`, `Send`, `ReadDownloadLocation`, ...), runs it through `EdzioUia.psm1`, and writes a JSON result file. |
| `Publish-Harness.ps1` | Publishes the exe (`scripts/publish-desktop.ps1 -SkipTests`), copies it to the host harness folder and to the VM desktop. |
| `Start-Edzio.ps1` | Starts the app on the host, on the VM, or on both. Stops harness-owned instances first. |
| `Get-Screenshots.ps1` | Saves a PNG of the host screen and of the VM screen (`VBoxManage controlvm Win10 screenshotpng`). |
| `Get-EdzioLogs.ps1` | Copies `%LOCALAPPDATA%\Edzio\logs` from both machines into one folder: `host/` and `vm/`. It cuts the section that belongs to one app launch, and with `-Redact` it masks public IP addresses. |
| `Set-VmNetworkMode.ps1` | Switches NIC 1 to `nat` or back to the saved bridged adapter, then renews the guest DHCP lease and waits for a new guest IP. |
| `Invoke-TransferTest.ps1` | Runs one scenario: `-Transport Lan|WebRtc` and `-Direction HostToVm|VmToHost`. |
| `Invoke-HeadlessTransfer.ps1` | Runs one transfer with `Edzio.TransferCli` on both machines. Sends nested folders and forces a transport with `--transport`. |
| `Invoke-RoundTrip.ps1` | Runs the full acceptance test: for each transport, host to VM, then the received files from VM back to host. It compares hashes with the originals and writes `summary.json` plus logs and screenshots to one run folder. |

### 3. How the VM side runs

`VBoxManage guestcontrol run` starts processes in a hidden session, so a window it opens does not appear on the VM desktop and UIA cannot reach the app. The harness creates a scheduled task in the guest with `schtasks /Create /IT` for the logged-in user, runs it with `schtasks /Run`, and deletes it afterwards. The app and `Invoke-GuestUia.ps1` both start this way. `Invoke-GuestUia.ps1` writes its result to `C:\Users\vboxuser\EdzioHarness\results\<id>.json`. The host polls for that file with `guestcontrol`.

### 4. Password handling

Scripts read the password from `$env:VM_PASS` only. OpenChamber's secret tool injects that variable. Scripts pass it to `VBoxManage` through `--passwordfile stdin` when the `VBoxManage` build accepts it, and through `--password` otherwise. They never echo the command line, never write a transcript and never write the value to disk. A missing `VM_PASS` stops the script with an error that names the variable but not a value.

### 5. Transport selection

- **LAN-direct:** NIC 1 bridged. Both machines are on the home Wi-Fi, the receiver advertises its LAN endpoint through signaling, and the sender connects with `LanDirect.TryConnectAsync`.
- **WebRTC:** NIC 1 switched to NAT. The VM gets `10.0.2.x`, which the host cannot reach, so host-to-VM LAN-direct fails after 2 s and the negotiator falls back to `MultiWebRtcChannel`. The scenario restores bridged mode in a `finally` block.

**VM to host over WebRTC.** NAT alone does not force WebRTC in this direction. The sender races a TCP connect to every address the receiver advertises, with no subnet check (`LanDirect.cs:152-165`), and VirtualBox NAT carries guest TCP through host sockets, so the guest can reach the host's own LAN address. The only NAT fallback in the host logs is the other direction: the host as sender failed to reach `10.0.2.15` (`edzio-2026-12-13.log`, `Racing TCP connect ... 10.0.2.15`, then `No address connected within 2,0s`).

The owner approved the headless mode on 2026-12-19, including an opt-in `TransferPathOptions` on the negotiator. So in the VM-to-host WebRTC scenario the guest sends with `Edzio.TransferCli send --transport webrtc`, and the host receives through the UI. The other three scenarios send with `--transport auto`, so the negotiator makes its own choice and the channel-type assertion checks it. This needs no elevated command in the guest. A guest firewall rule that blocks TCP for a second copy of the exe was considered and dropped: it needs an elevated `guestcontrol` session, which is not guaranteed. The channel-type assertion stays as the final check.

### 6. One scenario, step by step

1. Restart the receiver app from a fresh launch.
2. On the receiver: read the download folder from `SettingsDownloadLocationEntry`, go back to Home, click `HomeReceiveButton`, and wait for `ReceivePairingCodeLabel`.
3. On the sender: run `Edzio.TransferCli send <files> --code <code> --transport <auto|webrtc>`.
4. Wait for the CLI to exit with code 0 and print `DONE <channel type> ...`, and for `ReceiveCompleteLabel` on the receiver, with a timeout. On timeout, take screenshots and fail.
5. Hash the received files on the receiver and compare them with the source manifest.
6. Collect the logs. Assert that both logs show `Channel established: TcpTransferChannel` (LAN) or `Channel established: MultiWebRtcChannel` (WebRTC).

### 7. Native file picker

During development the app crashed after the Windows file picker closed (combase.dll, 0x80004005, no line in the Edzio log). The cause is out of scope for #13, and this work does not investigate or fix it.

- Done-when runs never open the picker. Files reach the sender through `Edzio.TransferCli` arguments.
- One optional scenario, `picker-lan-HostToVm`, sends through the desktop Send page and the picker. It runs only with `Invoke-RoundTrip.ps1 -IncludePickerTest`, and its result never changes the exit code. `Test-HostUia.ps1 -IncludePicker` runs the same check on the host.
- An agent who sees the crash several times, and also outside UIA-driven picker use, reports the occurrences, conditions and evidence paths to the lead or the owner. The agent does not open an issue.

## Rulings

- Ruling: scripts live in `scripts/vm-harness/` — they sit next to `publish-desktop.ps1` and need no build step — cost if wrong: a folder move.
- Ruling: the test folder holds 4 random files (1 KB, 300 KB, 1 MB, 5 MB) whose names carry the run id — they cover a sub-chunk file, a file just over one 256 KB chunk and multi-chunk files, keep a WebRTC run short and never collide with earlier runs in Downloads — cost if wrong: change the sizes.
- Ruling: the harness deletes the files it received after it verifies them — they are its own random files and would otherwise pile up in Downloads on both machines — cost if wrong: an option to keep them.
- Ruling: the host copy of the exe lives in `%LOCALAPPDATA%\EdzioHarness\app\` and the VM copy replaces `C:\Users\vboxuser\Desktop\Edzio.Desktop.exe` — a stable path keeps Windows Firewall rules valid between runs — cost if wrong: a firewall prompt on a new path.
- Ruling: each scenario starts both apps from a fresh launch — a fresh launch makes the log section for one scenario easy to cut and avoids state left by the singleton `ReceiveViewModel` — cost if wrong: about 10 s per scenario.
- Ruling: logs attached to the PR go in a secret gist, with public IP addresses masked — the repo is public, SIPSorcery logs include the home public IP in server-reflexive candidates, and multi-MB logs do not belong in git history — cost if wrong: move the files into the repo.

## Left to the builder

- Exact UIA tree paths for the WinUI file-open dialog, for the optional picker test. Verify them on both Windows versions (host Windows 11, VM Windows 10).
- Timeouts for each wait. Start generous (LAN 60 s, WebRTC 180 s) and tighten from measured runs.
