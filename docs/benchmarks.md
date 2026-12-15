# Freefall — Benchmark Methodology

Purpose: compare **wall-clock task latency, model turns, tokens, and estimated dollar cost** across Freefall's backend classes so the speed/cost trade-offs are measured, not claimed.

## Backends under comparison

| Backend | Class | Expected profile |
|---|---|---|
| Direct API (Anthropic / OpenAI / Gemini via `URLSession` SSE) | Direct API | Lowest round-trip latency; exact token billing; requires API credits |
| Local Ollama / MLX | Local server | $0 marginal cost, works offline; latency and quality depend on local hardware |
| `agy acp` | CLI/ACP harness | Reuses an existing subscription ($0 extra API cost); harness prompt overhead, slightly higher per-turn latency than direct APIs |
| `claude` (headless `stream-json` with `--strict-mcp-config`) | CLI harness | Subscription cost model; warm persistent process amortizes CLI cold start; still carries harness prompt overhead |
| Hybrid S2/S1 (frontier planner + fast/local executor) | Split mode | Plans with a strong model, grounds/clicks with a cheap or local one; trades one extra routing hop for large token savings |

All backends run the **same task set** through the same orchestrator and the same `desktop_*` tool surface; only the `ModelBackend` differs.

## Metrics

- **Wall-clock latency** — time from user instruction to `desktop_done`, measured by the orchestrator (excludes app launch).
- **Turns** — number of model round-trips (prompt -> response cycles) for the task. Action chunking exists precisely to shrink this number.
- **Tokens** — input / output / cached input tokens as reported by each backend; local backends report local counts.
- **Estimated `$` cost** — computed from `FreefallCore.PricingCatalog` for API backends; `0.00` marginal for local models and subscription CLIs (subscription amortization is deliberately *not* invented — it is shown as marginal cost only).

## Running

Offline fixture mode (default; deterministic, no network, uses the mock/fixture backend and recorded task fixtures):

```bash
scripts/run-benchmarks.sh
```

Opt-in live mode (actually calls the configured backends; costs money and touches the desktop):

```bash
scripts/run-benchmarks.sh --live
```

Both require the app binary built first (`scripts/build-app.sh`; the runner looks in `.build/$CONFIG/Freefall`, `CONFIG=release` to benchmark the release build). Reports land in `build/benchmarks/` by default, or a directory of your choosing:

```bash
scripts/run-benchmarks.sh --out /tmp/freefall-bench
```

`Freefall --benchmark` prints a Markdown table of the run. If the output carries a fenced ` ```json ` block, the runner extracts it as a machine-readable `.json` report; either way a timestamped `.md` report (with date and mode) is written next to it.

## Interpretation and honest trade-offs (SPEC §5.5)

- **Direct APIs are the latency floor.** One HTTP stream per turn, no child processes, no harness preamble.
- **CLI/ACP harnesses (`agy`, `claude`) reuse existing subscriptions** — $0 extra API cost — and stay warm via persistent stdio, but they **carry harness prompt overhead and slightly higher per-turn latency** than direct APIs. The HUD and these reports surface actual round-trip latency so backends can be compared directly rather than trusted from docs.
- **Local models (Ollama/MLX) are $0 and offline** but bound by local inference speed and model quality; best as the System 1 executor in hybrid mode rather than the planner.
- **Hybrid S2/S1** spends a strong model's tokens only on planning and a cheap/local model on grounding; it wins on cost at the risk of a weaker executor mis-reading the screen — watch the turn count and completion rate, not just dollars.
- **Fixture vs live numbers are not comparable to each other.** Fixture mode exists to make the harness itself deterministic and regression-testable; only `--live` numbers say anything about real backend speed or cost.

Numbers from live runs vary with network, provider load, and the desktop state; treat a single run as anecdotal and compare medians over several runs before drawing conclusions.
