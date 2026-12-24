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
  until the oldest of those attempts is 60 seconds old or older.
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
  client and can be forged. Any caller can send the header, so the server may use it only when the
  TCP peer is the ingress proxy. The repository does not fix the proxy addresses: the ACA environment
  in `infra/` declares no VNet, and Microsoft does not document the ingress peer range for it.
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

- The `ForwardedHeaders` configuration section lists the trusted proxies: `KnownProxies` (comma-separated
  IP addresses) and `KnownNetworks` (comma-separated CIDR networks). As environment variables:
  `ForwardedHeaders__KnownProxies` and `ForwardedHeaders__KnownNetworks`. An invalid entry stops the
  server at startup.
- When at least one entry is set, `Program.cs` runs the forwarded headers middleware for
  `X-Forwarded-For` only, with `ForwardLimit = 1` and only the configured entries trusted (the default
  loopback entries are removed). A request from a trusted peer gets the rightmost `X-Forwarded-For`
  entry as its address. A request from any other peer keeps its socket address. The middleware matches
  an IPv4-mapped IPv6 peer against IPv4 entries.
- When both are empty (the default in `appsettings.json`), the middleware does not run. The server uses
  the socket address and ignores the header, so a direct caller cannot pick its own key.
- Behind ACA ingress with nothing configured, every client has the ingress proxy's address, so all
  clients share one limit. The deployment must set the proxy range. One way to find it: set
  `KnownProxies` to `127.0.0.1` and the `Microsoft.AspNetCore.HttpOverrides` log level to `Debug`.
  The middleware then logs `Unknown proxy: <address>:<port>` for each request that has the header,
  and that address is the ingress peer.
- The hub reads `Context.GetHttpContext()?.Connection.RemoteIpAddress`. IPv4-mapped IPv6 addresses
  are converted to IPv4. A missing address uses the shared key `unknown`.

### Limiter

- `PairingRateLimitOptions`, bound from the `PairingRateLimit` configuration section:
  `MaxWrongAttempts` (default 10) and `Window` (default `00:01:00`).
- `JoinAttemptLimiter` (singleton, takes `TimeProvider` and the options):
  - `Attempt(clientKey, tryJoin)` returns `Refused`, `Wrong` or `Joined`. The caller passes the code
    check as a delegate, so it cannot forget to report the outcome.
  - Under one lock: drop entries older than the window. If `MaxWrongAttempts` or more remain, return
    `Refused` without calling `tryJoin`. Otherwise add a pending entry with the current time.
  - Call `tryJoin` outside the lock. Then, under the lock again: on `true`, remove the entry, so a
    correct code does not count against the IP. On `false`, the entry becomes a wrong code.
  - A pending entry counts against the limit, so parallel connections cannot get past it.
  - If `tryJoin` throws, the entry stays as a wrong code and the exception goes to the caller.
  - Remove keys whose list is empty. At most once per window, also sweep all keys, so IPs that never
    come back do not stay in memory. No background job.
  - Log one warning when the wrong codes of a key reach the limit. The limiter logs it after the code
    check, so an attempt that turns out correct never logs it. Refused calls do not log.

### Hub

```text
JoinAsSender(code):
  key = client IP
  outcome = limiter.Attempt(key, () => TryJoin(code))
  Refused: refuse
  Wrong:   return false
  Joined:  existing success path
```

### What the sender sees when refused

Recommended: the hub throws `HubException("Too many wrong codes. Try again later.")`. The text does
not name the window, so it gives a guesser no timing hint and stays true if the window changes.
The SignalR client passes a `HubException` message to the caller even with detailed errors off.
`SendViewModel` already catches exceptions and shows `Error: <message>`, so the user sees why the
send failed. The SignalR client adds its own prefix to the message (`An unexpected error occurred
invoking 'JoinAsSender' on the server. HubException: ...`).

The alternative is to return `false`, which shows the existing "Invalid or expired code. Please try
again." text. The project owner decides between the two. The implementation uses the recommended
option.

## Tests

- `JoinAttemptLimiterTests` (unit, `FakeTimeProvider`): 10 attempts allowed and the 11th refused;
  keys are independent; attempts expire after the window; a correct code does not count; a running
  attempt counts; a throwing check counts as wrong; the configured values are used; one warning per
  limit hit, and none when the 10th attempt is correct.
- `SignalingHubRateLimitTests` (integration, `WebApplicationFactory` with one trusted proxy address; a
  test-only startup filter sets the socket address of each request; clients send `X-Forwarded-For`):
  10 wrong codes from one IP return false and the 11th is refused; a correct code from another IP then
  joins; a correct code from the blocked IP is refused and the code still works afterwards from another
  IP; a forged left-hand `X-Forwarded-For` entry does not change the key; the header IP is the key when
  the peer is the trusted proxy (also as IPv4-mapped IPv6); a peer that is not a trusted proxy is
  limited by its socket address whatever header it sends.
- `TrustedProxiesTests` (unit): nothing configured gives no middleware; proxies and networks are
  parsed and replace the loopback defaults; invalid entries throw; an invalid entry stops startup.

## Left to the builder

- Exact type and file names inside `src/Edzio.SignalingServer/Services/`.
- How the integration test passes the header (long-polling transport with `HttpConnectionOptions.Headers`
  is the expected route over `TestServer`).
