# Headless Transfer Mode (Test Only)

**Issue:** #13
**Date:** 2026-12-19
**Status:** Approved by the owner on 2026-12-19 as specified: approach 1, added to `Edzio.slnx`, with the opt-in negotiator option.

## Why

The VM harness (`2026-12-19-vm-test-harness-design.md`) drives the real desktop app through UI Automation. That covers the UI, but each run costs app restarts, a file-open dialog and scheduled tasks inside the VM. An agent that changed only `Edzio.Core` (chunking, the negotiator, `MultiWebRtcChannel`) wants a faster loop that runs a real transfer between two machines with no UI at all.

The UIA harness already meets the "Done when" of #13. Headless mode adds speed and coverage; nothing in #13 depends on it.

## Goals

- Send and receive a real transfer between the host and the VM by calling `Edzio.Core` directly: `SignalingConnectionManager`, `TransferChannelNegotiator`, `TransferSession`, `TransferRepository`.
- Run from `VBoxManage guestcontrol run` with no scheduled task, because nothing needs a desktop.
- Send nested folders, which the desktop Send page cannot do.
- Force a transport from the command line: `auto` (the negotiator, same as the app), `lan` or `webrtc`. This removes the open risk in the harness spec, where a NAT'd VM sender may still reach the host over LAN-direct.
- Write the same log format to `%LOCALAPPDATA%\Edzio\logs`, so the log tooling and the debugging skill work unchanged.

## Non-goals

- Shipping it to users. It is not part of the published desktop exe.
- Replacing the UIA harness. UIA still covers the desktop UI.
- Instant (nearby-device) send with mDNS.

## Approaches

1. **New console project `tools/Edzio.TransferCli` (recommended).** A `net10.0` console app that references `Edzio.Core`. It adds no packages: it uses Core's existing references and parses its few arguments by hand. It lives outside `src/`, so the desktop publish never includes it. Cost: one more project to build.
2. **`--headless` switch on `Edzio.Desktop.exe`.** One exe to copy. Rejected: it puts test-only code paths in the shipped product, and a MAUI app that starts with no window fights the framework's startup.
3. **xUnit test with `Skip`, run by hand on both machines.** Rejected: two test runners on two machines cannot coordinate a pairing code without the same orchestration a CLI needs, and the result is harder to drive from a script.

## Design (approach 1)

```
Edzio.TransferCli receive --out <dir> [--server <url>] [--transport auto|lan|webrtc] [--code-file <path>] [--timeout <s>]
Edzio.TransferCli send <path>... --code <CODE> [--server <url>] [--transport auto|lan|webrtc] [--timeout <s>]
```

- `receive` connects to signaling, registers, prints `CODE <code>` on stdout (and writes it to `--code-file` when given), waits for the sender, receives into `--out`, prints `DONE <channel type> <files> <bytes>` and exits with 0.
- `send` builds the manifest with `TransferManifestBuilder.BuildAsync` (files and folders), joins with the code, connects, sends, prints `DONE <channel type> <files> <bytes>` and exits with 0.
- `--transport auto` calls `TransferChannelNegotiator`. `lan` uses only the LAN advertisement and fails if TCP does not connect. `webrtc` skips the LAN listener and LAN attempt and opens `MultiWebRtcChannel` directly. The `webrtc` and `lan` options may need a small public seam on the negotiator: for example, an options parameter that disables one leg. That is the only possible change to `Edzio.Core`, and it keeps the app's default behavior.
- Persistence uses a SQLite file under the CLI's own temp folder, so it never touches the app's `transfers.db`.
- Non-zero exit codes: 2 bad arguments, 3 signaling failed, 4 join failed (bad code), 5 channel failed, 6 transfer failed, 7 timeout. The last error goes to stderr and to the log.
- The harness gets `Invoke-HeadlessTransfer.ps1`, which copies the CLI to the VM and runs both ends.

## Questions for the owner

1. Do you approve building it? Recommendation: yes, as approach 1.
2. May it be a project in `Edzio.slnx`, so `dotnet build Edzio.slnx` keeps it compiling? Recommendation: yes. The alternative is a separate solution filter that rots quietly.
3. May `TransferChannelNegotiator` get a public option to disable the LAN leg or the WebRTC leg (default: both on, same as today)? Recommendation: yes. Without it, `--transport` can only be `auto`, and forcing WebRTC from a NAT'd VM sender depends on network luck.
