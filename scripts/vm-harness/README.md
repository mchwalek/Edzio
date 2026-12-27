# VM test harness

Scripts that run Edzio between this PC (the host) and a VirtualBox VM named `Win10` (the guest). They run real transfers, drive the real desktop app through UI Automation, and collect the logs of both machines. All scripts run in Windows PowerShell 5.1 as:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/<script>.ps1 <args>
```

Each script has comment-based help (`Get-Help`). These scripts also have a `-WhatIf` switch that prints the plan and checks the prerequisites without the VM password: `Publish-Harness`, `Start-Edzio`, `Invoke-UiSmoke`, `Invoke-RoundTrip`, `Invoke-TransferTest`, `Invoke-HeadlessTransfer`, `Get-EdzioLogs`, `Get-Screenshots` and `Set-VmNetworkMode`. `Test-HostUia.ps1` and `Invoke-GuestUia.ps1` have none.

## Prerequisites

- VirtualBox with `VBoxManage`, and the VM `Win10` running with the user `vboxuser` logged in. Guest Additions must be installed.
- The environment variable `VM_PASS` holds the guest password. Agents get it from the OpenChamber secret runner. The scripts read `$env:VM_PASS` and never print it. Child processes on the host start without it.
- The guest runs a Polish UI. The harness finds controls by AutomationId and never matches English window titles.
- The host and the guest both need internet access to the signaling server. For LAN runs the VM NIC must be bridged. The WebRTC run in `Invoke-RoundTrip.ps1` switches it to NAT and back.
- Run `Publish-Harness.ps1` first, and again after every change to the app, the CLI or the scripts. It builds the app and `tools/Edzio.TransferCli`, then copies them and the guest scripts to the host (`%LOCALAPPDATA%\EdzioHarness`) and the VM. The CLI publishes self-contained, because the VM has no .NET runtime.

## Which check to run

| Change | Run |
| ------ | --- |
| Any PR that changes `src/Edzio.Desktop/`, or user-visible Core behavior that the app calls | `Invoke-UiSmoke.ps1`. Put its `UI SMOKE: PASS` or `FAIL` line and the failed checks in the PR. |
| Acceptance of the harness itself | `Invoke-RoundTrip.ps1` |
| Fast loop on transfer logic or a Core-only change | `Invoke-HeadlessTransfer.ps1` |
| A single scenario, or a bug to reproduce | `Invoke-TransferTest.ps1` |
| The host UI alone, no VM | `Test-HostUia.ps1` |

## The UI smoke suite

`Invoke-UiSmoke.ps1` (and `Test-HostUia.ps1` for the host alone) drives the real app. It is required: every check must pass, and no switch skips one. It does three things:

1. Checks Home, Send, Receive and Settings on the host. On the Send page it adds files with the real file picker, adds a nested folder with the real folder picker (the list must show the folder row with its file count), and empties the list with Clear.
2. Checks the Receive page in the VM (the pairing code shows). The VM runs no Home, Settings or Send checks. Only the host adds files through the real pickers.
3. Starts one transfer in the UI from the host to the VM over LAN: 4 files and a nested folder with two empty subfolders. It compares the hashes of every file and checks that every folder, empty ones included, arrived.

It writes `ui-smoke-summary.json` to `-OutDir` and ends with `UI SMOKE: PASS` or `UI SMOKE: FAIL (<n> checks failed)`. Exit code 0 or 1.

The headless CLI does not replace this suite. It never opens a window.

If the picker step is unreliable, fix the script. Do not skip or remove the check.

### Crash after the picker (bug #28)

The app can exit after the file picker closes ([issue #28](https://github.com/mchwalek/Edzio/issues/28)). The suite does not retry. It copies the evidence to `host-crash\` or `vm-crash\` in `-OutDir`, prints `CRASH <machine> evidence: <path> (see #28)`, and fails. Keep that folder and report the occurrence to the owner. Do not fix the crash in unrelated work, and do not open a new issue.

## The round trip

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Invoke-RoundTrip.ps1 -OutDir C:\run\roundtrip -Redact
```

For LAN, then WebRTC, it sends new test files and a nested test folder (3 files in 3 levels, 2 empty folders) host to VM, sends what the VM received back to the host, and compares the hashes and the folder lists. The receiver is always the desktop app. The sender is the CLI, so the round trip does not exercise the Send page. For WebRTC it switches the VM NIC to NAT first and restores it in a `finally` block. It prints `RESULT: PASS` or `RESULT: FAIL (<n> of <m> scenarios failed)` and writes `summary.json`.

Why the CLI sends: a NAT'd VM can still reach the host's LAN address, so a sender with `--transport auto` can use LAN-direct. The VM-to-host WebRTC leg therefore sends with `--transport webrtc`. The app has no setting that forces a transport. The app receives in every leg, and the smoke suite covers the Send page.

With `-Redact`, `Invoke-UiSmoke.ps1`, `Invoke-RoundTrip.ps1` and `Invoke-HeadlessTransfer.ps1` mask public IP addresses in every text file (`*.txt`, `*.log`, `*.json`, `*.md`, `*.csv`, `*.xml`) under `-OutDir`, in all subfolders, after the last write. This includes `summary.json`, `result.json`, `cli-*.stdout.txt`, `cli-*.stderr.txt` and the crash-evidence text files. Images and other binary files stay as they are: screenshots can show an address, so check them by hand before you share them. Private, loopback, link-local and multicast addresses stay visible. When the masking fails, the script prints `FAIL -Redact` and exits with code 1.

## Scripts

| Script | What it does |
| ------ | ------------ |
| `Publish-Harness.ps1` | Builds the app and the CLI and copies them, with the guest scripts, to the host and the VM. |
| `Start-Edzio.ps1` | Starts the harness copy of the app on the host, the VM, or both. |
| `Invoke-UiSmoke.ps1` | The required UI smoke suite on host and VM, plus one UI transfer. |
| `Test-HostUia.ps1 -ExePath <path>` | The same page checks on the host alone. Needs no VM. `-ExePath` is mandatory: the full path of `Edzio.Desktop.exe`. The script stops the app at that path, so do not give it your own copy. The published harness copy is `%LOCALAPPDATA%\EdzioHarness\app\Edzio.Desktop.exe`. |
| `Invoke-RoundTrip.ps1` | Done-when run: both transports, both directions, hash comparison. |
| `Invoke-TransferTest.ps1` | One scenario: CLI sender (or `-UiSender`), UI receiver, log checks, `result.json`. `-SendFolder <name>` also sends a folder from `-SourceFolder` and checks its tree. |
| `Invoke-HeadlessTransfer.ps1` | One transfer with the CLI on both ends. Accepts a file or a nested folder. |
| `Get-EdzioLogs.ps1` | Copies the log folders of both machines. `-Since` cuts the run log. `-Redact` masks public IPs. |
| `Get-Screenshots.ps1` | Saves `host.png` and `vm.png`. Needs no password. |
| `Set-VmNetworkMode.ps1` | Switches VM NIC 1 to `Nat` or back to `Bridged`. Needs no password. |
| `Invoke-GuestUia.ps1` | Runs inside the VM. The host sends it requests. Do not run it by hand. |
| `*.psm1` | Shared code: `HarnessCore` (pure helpers), `EdzioUia` (UI Automation), `VmHarness` (VBoxManage, guest control), `ScenarioCore`, `ScenarioHost`. |

## Headless mode

`tools/Edzio.TransferCli` is a console front end for the Core transfer code. It has no UI and is not shipped.

```powershell
Edzio.TransferCli receive --out <dir> [--server <url>] [--code-file <path>] [--transport auto|lan|webrtc] [--timeout <s>]
Edzio.TransferCli send <path>... --code <CODE> [--server <url>] [--transport auto|lan|webrtc] [--timeout <s>]
```

`--server` sets the signaling server. The default is the app's server. The CLI prints `CODE <code>` and `DONE <channel type> <files> <bytes>`. Exit codes:

| Code | Meaning |
| ---- | ------- |
| 0 | ok |
| 1 | unexpected failure (for example the temporary database), or Ctrl+C |
| 2 | bad arguments, or the `--out` folder cannot be created |
| 3 | signaling failed |
| 4 | join failed (invalid or expired code) |
| 5 | channel failed |
| 6 | transfer failed after the channel opened |
| 7 | timeout: any failure after the `--timeout` deadline gives 7 |
 `--transport` maps to `TransferPathOptions` in Core, which the negotiator reads.

`Invoke-HeadlessTransfer.ps1` runs one CLI on each machine:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Invoke-HeadlessTransfer.ps1 -Direction HostToVm -Transport lan -Source C:\work\nested -OutDir C:\run\headless
```

Use it for quick loops and for Core-only changes. It does not switch the NIC: for `-Transport webrtc` with a NAT guest, run `Set-VmNetworkMode.ps1 -Mode Nat` first.

## Results

Every script that takes `-OutDir` writes there:

- `result.json` per scenario (`summary.json` for the round trip, `ui-smoke-summary.json` for the smoke suite).
- `host\` and `vm\` copies of the logs, and `host-run.log` and `vm-run.log` cut at the start of the run. Each scenario first moves the old guest logs to `%LOCALAPPDATA%\Edzio\archive`, so the VM clock cannot cut an earlier run into this one.
- CLI stdout and stderr.
- `host.png` and `vm.png` when a scenario fails.

Received test files and folders are deleted from both machines at the end of a run.

## Recovering the NIC

A WebRTC run switches the VM to NAT. If a run dies before it restores the NIC, the VM stays on NAT and LAN scenarios fail. Restore it with:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Set-VmNetworkMode.ps1 -Mode Bridged
```

It reads the saved adapter from `%LOCALAPPDATA%\EdzioHarness\nic-state.json`, also after a crash.

## Known limits

- The folder picker step sets the path in the folder edit (control id 1152) and clicks Select Folder (control id 1). If the dialog only opens the folder, the step clicks a second time after 3 s.
- `BothSides_OnSameHost_EstablishLanDirectChannel` fails about 10% of the time on its own. A race in the LAN connect and accept code causes it. It predates this harness. Rerun it alone before you suspect a change.
- On a host with several NICs a LAN run can fail with CLI exit code 5 (channel failed).
- The VM must stay dedicated to the harness. Stopping the guest app kills `Edzio.Desktop.exe` by name.

## Tests of the scripts

The pure logic has Pester tests (Pester 3.4):

```powershell
powershell.exe -NoProfile -Command "Invoke-Pester -Path scripts/vm-harness/tests"
```

The scripts that need the VM are checked with `-WhatIf` and by live runs.
