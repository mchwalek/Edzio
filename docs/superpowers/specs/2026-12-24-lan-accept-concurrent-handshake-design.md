# Receiver handles LAN connections concurrently (#35)

## Problem
`LanDirectListener.AcceptAsync` accepts one TCP connection, runs its TLS handshake and token check (5 s limit), and only then accepts the next. The sender races TCP connects to all advertised addresses and keeps one. If the receiver accepts a dropped racing connection first, the kept connection waits in the backlog until that handshake dies. The sender's TLS budget is 2 s, so LAN-direct fails and the transfer falls back to WebRTC. Run `lan-VmToHost` 20261224-155351-fbda showed a 4 s stall.

## Goals
- A stalled or abandoned connection never delays the one the sender kept.
- `AcceptAsync` returns the first connection that completes TLS and presents the correct token.

## Non-goals
- No wire protocol change. No public API change (`AcceptAsync` keeps its signature and meaning).
- No change to the sender's timeouts.

## Constraints
No new dependencies.

## Approaches
1. Sender closes losing connections more eagerly. It already disposes them, and it cannot help when a connection is stalled for another reason (e.g. a firewall). Not enough alone.
2. Receiver runs one handshake task per accepted connection, each with its own 5 s timeout. The accept loop never waits for a handshake. First authenticated connection wins. (Chosen.)
3. Both. Option 2 covers the failure, so option 1 adds nothing.

## Design
`AcceptAsync` keeps a loop that accepts TCP connections and starts `HandshakeAsync(client)` for each. Handshake results go to a `TaskCompletionSource<TcpTransferChannel>`. The first authenticated result completes it. A handshake that finishes after a winner exists disposes its channel. When `AcceptAsync` returns or is cancelled, the accept loop stops and pending handshakes are cancelled and disposed. Failed handshakes are logged as before and do not end the loop.

## Tests
- A raw TCP connection that never starts TLS is accepted first. A real `TryConnectAsync` with a 2 s budget must still return an authenticated channel. It fails against the current code (the receiver spends 5 s on the stalled connection).
- Existing LanDirect and negotiator tests stay green.
- `BothSides_OnSameHost_EstablishLanDirectChannel` runs 20 times before and after the fix to check whether this explains the flake.
