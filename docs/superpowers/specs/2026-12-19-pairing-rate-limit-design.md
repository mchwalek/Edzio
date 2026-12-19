# Pairing code guess rate limit (issue #17)

## Intent

The original design (`2026-06-26-edzio-design.md`, "Code brute-force") allows at most 10 wrong
`JoinAsSender` attempts per IP per minute. The signaling server has no limit today, so a client can
try codes as fast as the hub answers. This change adds that limit on the server only.

Done when (from the issue): the 11th wrong code from one IP within a minute is refused, a correct
code from another IP still works, and server tests cover both.

## Goals

- Count wrong `JoinAsSender` attempts per client IP over a sliding window.
- Once an IP has 10 wrong attempts in the last 60 seconds, refuse every `JoinAsSender` call from it
  until the oldest of those attempts is more than 60 seconds old.
- A refused call does not look up the code, so it never consumes a receiver's code and never tells
  the caller whether the code was right.
- Read the real client IP behind the Azure Container Apps ingress.
- Keep the limit and the window in configuration.

## Non-goals

- No change to `Edzio.Core` or `Edzio.Desktop`. The client handles the refusal with the code it has
  today.
- No limit on `RegisterReceiver` or the relay methods.
- No shared state across replicas. The app runs with `maxReplicas: 1` (`infra/container-apps.bicep`).
- No new production package.

## Constraints

- Azure Container Apps ingress appends the client address to `X-Forwarded-For`. Microsoft's ingress
  docs say only the rightmost entry is set by the platform; anything to its left came from the
  client and can be forged. The proxy addresses are not fixed, so they cannot be listed as known
  proxies.
- SignalR runs up to one hub invocation at a time per connection, but a client can open many
  connections. The check and the count must be one atomic step, or parallel connections could
  get past the limit.

## Approaches

1. **Limiter service called from the hub (chosen).** A singleton `JoinAttemptLimiter` keeps a list of
   attempt times per IP. `SignalingHub.JoinAsSender` asks it before calling `TryJoin`. Small, easy to
   unit-test with a fake clock, and the hub can refuse without touching the code store.
2. **ASP.NET Core rate limiting middleware (`Microsoft.AspNetCore.RateLimiting`).** It limits HTTP
   requests. A SignalR hub call over WebSockets is a frame inside one long request, so the
   middleware cannot see individual `JoinAsSender` calls. It also cannot count only wrong attempts.
3. **Hub filter (`IHubFilter`).** Works per invocation, but needs to know whether the result was a
   wrong code, which means matching on the method name and the return value. More indirect than
   approach 1 for a single method.

## Design

### Client IP

- The Docker image sets `ASPNETCORE_FORWARDEDHEADERS_ENABLED=true`. ASP.NET Core then runs the
  forwarded headers middleware for `X-Forwarded-For` and `X-Forwarded-Proto`, with the known-proxy
  lists cleared and `ForwardLimit = 1`. It takes the rightmost `X-Forwarded-For` entry, which is the
  one ACA sets.
- A local `dotnet run` does not set the variable, so a local server uses the socket address and a
  client cannot dodge the limit with a forged header.
- The hub reads `Context.GetHttpContext()?.Connection.RemoteIpAddress`. IPv4-mapped IPv6 addresses
  are converted to IPv4. A missing address uses the shared key `unknown`.

### Limiter

- `PairingRateLimitOptions`, bound from the `PairingRateLimit` configuration section:
  `MaxWrongAttempts` (default 10) and `Window` (default `00:01:00`).
- `JoinAttemptLimiter` (singleton, takes `TimeProvider` and the options):
  - `TryBeginAttempt(clientKey)`: under one lock, drop attempt times older than the window. If
    `MaxWrongAttempts` or more remain, return false. Otherwise add the current time and return true.
    The attempt counts as wrong until the hub reports success.
  - `RecordSuccess(clientKey)`: remove one attempt time for that key, so a correct code does not
    count against the IP.
  - Remove keys whose list is empty after pruning. At most once per window, also sweep all keys, so
    IPs that never come back do not stay in memory. No background job.
  - Log one warning when a key reaches the limit, not on every refused call.

### Hub

```text
JoinAsSender(code):
  key = client IP
  if not limiter.TryBeginAttempt(key): refuse
  if not TryJoin(code): return false        (attempt stays counted)
  limiter.RecordSuccess(key)
  existing success path
```

### What the sender sees when refused

Recommended: the hub throws `HubException("Too many wrong codes. Wait a minute and try again.")`.
The SignalR client passes a `HubException` message to the caller even with detailed errors off.
`SendViewModel` already catches exceptions and shows `Error: <message>`, so the user sees why the
send failed. The SignalR client adds its own prefix to the message (`An unexpected error occurred
invoking 'JoinAsSender' on the server. HubException: ...`).

The alternative is to return `false`, which shows the existing "Invalid or expired code. Please try
again." text. The project owner decides between the two. The implementation uses the recommended
option.

## Tests

- `JoinAttemptLimiterTests` (unit, `FakeTimeProvider`): 10 attempts allowed and the 11th refused;
  keys are independent; attempts expire after the window; `RecordSuccess` frees a slot; the
  configured values are used.
- `SignalingHubRateLimitTests` (integration, `WebApplicationFactory` with forwarded headers on,
  clients send `X-Forwarded-For`): 10 wrong codes from one IP return false and the 11th is refused; a
  correct code from another IP then joins; a correct code from the blocked IP is refused and the code
  still works afterwards from another IP; a forged left-hand `X-Forwarded-For` entry does not change
  the key.

## Left to the builder

- Exact type and file names inside `src/Edzio.SignalingServer/Services/`.
- How the integration test passes the header (long-polling transport with `HttpConnectionOptions.Headers`
  is the expected route over `TestServer`).
