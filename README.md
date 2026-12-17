# RequestPool

Schedules HTTP and JSON-RPC requests against rate-limited servers for WalletKit and Reefr Wallet.

## What it does

- **Endpoints** have request slots: 6 for anyone and 2 more for critical requests. Streams have their own limits.
- **Rate scopes** have a token bucket. One scope can span hosts, and one host can serve several scopes.
- **Period scopes** hold daily and monthly allowances and bans. They pause requests and never change a rate.
- **Critical requests go first.** Other priorities share by weight, measured in cost. They get 20% of a scope's
  cost while critical requests compete for it, as long as ordinary slots free up.
- **A throttled rate is halved,** then raised in steps of 1.25 as requests succeed, even with a full queue.
- **A cancelled request is reported as not sent** only if it never reached the transport.

Keep a policy's rate below the provider's limit: requests can bunch up on their way to the server.

## Use

```swift
let channel = RequestPool.shared.channel("account-1")
let node = JSONRPCNode(url: url)

try await channel.run("balances", priority: .weighted("balances", 8)) {
    let block: String = try await channel.call("eth_blockNumber", on: node, replay: .reads)
    let reply = try await channel.send(request, to: RequestEndpoint(url: apiURL))
}
```

- `run` names an activity for status reports. With a `pauseLimit`, its requests fail at once instead of waiting out a
  longer pause. Code that isn't told its channel uses `RequestChannel.current`.
- Nothing but GET and HEAD is sent again unless a `ReplayPolicy` says so.
- `perform` and `openStream` schedule other transports, such as gRPC and sockets.
- `AttemptLog` tells a submission whether an earlier attempt may have arrived.
- `StatusModel(channel)` or `StatusModel(pool)` shows activities, pauses and unavailable servers in SwiftUI.

`RequestPoolTestServer` is a loopback server that enforces limits, sends providers' refusals and logs every request.

## Layout

| Path | Contents |
|---|---|
| `Sources/RequestPool/Scheduler/SchedulerCore.swift` | The rules, as a value driven by explicit times |
| `Sources/RequestPool/Scheduler/RateBudget.swift` | Token bucket, cuts and recovery |
| `Sources/RequestPool/Scheduler/PeriodBudget.swift` | Allowances, credit reservations and bans |
| `Sources/RequestPool/Scheduler/RequestScheduler.swift` | The actor: clock, waiting callers, cancellation, retries |
| `Sources/RequestPool/Transport` | One HTTP attempt, JSON-RPC, recognizing quota errors |
| `Sources/RequestPool/Status` | Activities, limits and unavailable servers |
| `Sources/RequestPoolTestServer` | The test server |
| `Sources/RequestPoolSimulation` | Virtual-time workloads for the tests and the benchmark |

## Commands

```bash
make test
```

```bash
make benchmark
```

```bash
make format
```

```bash
make lint
```

The tools are pinned in `mise.toml`. CI runs the tests and both linters on pull requests.

## Release

Run the **Release** workflow on `main` with the new version. It tests, tags and publishes. The same checks locally, without
publishing:

```bash
make release VERSION=0.1.0
```
