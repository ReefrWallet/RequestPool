# RequestPool

Schedules HTTP and JSON-RPC requests against rate-limited servers for WalletKit and Reefr Wallet.

**Status: scheduler prototype.** There are no transports, channels or status reporting yet, and nothing depends on
this package.

## What it does

- **Endpoints** have request slots: 6 for anyone and 2 more for critical requests. Streams have their own limits.
- **Rate scopes** have a token bucket. One scope can span hosts, and one host can serve several scopes.
- **Period scopes** hold daily and monthly allowances and bans. They pause requests and never change a rate.
- **Critical requests go first.** Other priorities share by weight, measured in cost, and get 20% of a scope's cost
  while critical requests compete for it.
- **A throttled rate is halved,** then raised in steps of 1.25 as requests succeed, even with a full queue.
- **A cancelled request is reported as not sent** only if it never reached the transport.

## Layout

| Path | Contents |
|---|---|
| `Sources/RequestPool/Scheduler/SchedulerCore.swift` | The rules, as a value driven by explicit times |
| `Sources/RequestPool/Scheduler/RateBudget.swift` | Token bucket, cuts and recovery |
| `Sources/RequestPool/Scheduler/PeriodBudget.swift` | Allowances, credit reservations and bans |
| `Sources/RequestPool/Scheduler/RequestScheduler.swift` | The actor: clock, waiting callers, cancellation, retries |
| `Sources/RequestPoolSimulation` | Virtual-time workloads for the tests and the benchmark |

## Commands

```bash
make test
```

```bash
make benchmark
```

```bash
make lint
```
