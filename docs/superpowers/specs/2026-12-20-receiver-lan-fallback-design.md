# Receiver stays on WebRTC when the LAN leg fails (#32)

## Problem
In `TransferChannelNegotiator.ConnectAsReceiverAsync` the receiver races a LAN accept (`tcpTask`) against a WebRTC answer (`webRtcTask`). Whichever task completes first is treated as the winner. If the sender's LAN attempt times out (2 s) and the receiver's accept task then ends without an authenticated channel, the receiver still logs "Sender connected via LAN-direct TCP", disposes the WebRTC channel and rethrows the LAN failure. The sender, now offering WebRTC, gets no answer and times out after 120 s. The VM round trip `lan-VmToHost` failed in 2 of 3 runs (logs: `host-run.log`, "failed handshake/auth ... Sender connected via LAN-direct TCP ... ObjectDisposedException").

## Goals
- A LAN leg that ends without an authenticated channel (fault or cancellation not requested by us) leaves the WebRTC leg running. The transfer completes over WebRTC.
- The LAN failure is logged with its exception, never swallowed.
- The "Receive failed" log entries include the exception stack.

## Non-goals
- No retry, no timeout change, no change to what the sender does.
- No change to `LanDirectListener` accept semantics, wire protocol or public API.
- Investigating whether 8 starting WebRTC lanes slow the server handshake. It is unproven and stays out of scope.

## Constraints
No new production dependencies. Public API stays stable: the race moves into an `internal` method.

## Approaches
1. Patch `ConnectAsReceiverAsync` in place. Hard to test: needs real sockets and WebRTC timing.
2. Extract the race into an internal method that takes the LAN leg as a delegate and the WebRTC channel plus its connect delegate. Unit-testable with a LAN leg that fails on demand. (Chosen.)
3. Make `LanDirectListener.AcceptAsync` never fail. Does not cover the failure modes we cannot name (the exact throw site is unverified).

## Design
`RaceLanAndWebRtcAsync(lanAccept, webRtcChannel, webRtcConnect, logger, ct)`:
- Start both legs on a linked token.
- LAN completes with a channel: cancel WebRTC, dispose it, return the LAN channel.
- LAN faults or is cancelled while we did not cancel it: log a warning with the exception, keep waiting for WebRTC only.
- WebRTC completes: cancel LAN, return the WebRTC channel.
- WebRTC fails: propagate that exception (the LAN failure is already logged).
- Caller cancellation propagates.

`EdzioLog.Error` writes `ex.ToString()` so every "Receive failed" entry has the stack.

## Tests
New negotiator test with a failing LAN leg: WebRTC must win and carry data. It fails against the current code. A second test covers the LAN-wins path through the same seam.
