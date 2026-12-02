# Changelog

## [0.4.0] - Unreleased

### Added

- OpenTelemetry (OTLP) support in the core gem, in both directions.
- `ActiveAgents::Telemetry::OTLP.decode(body, content_type:, content_encoding:)`
  reads an OTLP/HTTP trace export, protobuf or JSON, gzipped or not, and
  returns traces in the native wire format. It is what lets a dashboard's
  ingest endpoint accept traces from any OpenTelemetry SDK. Spans are read by
  the OpenTelemetry GenAI semantic conventions (`gen_ai.*`); the attribute
  names older instrumentations and OpenInference use are accepted too. Each
  span keeps the attributes it arrived with and gains the ones the dashboard
  reads (`llm.model`, `tool.name`, ...). Spans that are not GenAI spans are
  dropped unless `gen_ai_only: false` is passed.
- `ActiveAgents::Telemetry::OTLP::Assembler.merge(trace, spans)` adds spans
  that arrived in a later request to a stored trace. An OpenTelemetry
  exporter sends spans as they end, so one trace arrives over several
  requests, children first.
- `config.protocol = :otlp` delivers traces as OTLP/HTTP JSON instead of the
  native envelope, so an app can report to any OpenTelemetry collector or
  vendor. `config.headers` adds request headers for collectors that
  authenticate with something other than a Bearer token. With this protocol
  an `api_key` is only required for the hosted platform's endpoint.
- The protobuf reader is written in Ruby against the (stable) OTLP trace
  proto, so the gem still has no dependencies. The decoder is tested against
  request bodies captured from the OpenTelemetry Python SDK.

Not covered: OTLP over gRPC, and OTLP metrics and logs.

The RubyLLM adapter is republished at 0.4.0 with no changes, so the two gems
stay on one version.

## [0.3.2] - 2026-09-22

### Added

- `RubyLLM.with_agent` scopes compose. Inside an enclosing scope, a nested
  call merges its `attributes` onto the enclosing ones (a nested key wins on
  collision) and inherits `on_trace` and `synchronous` unless it passes its
  own. `synchronous:` now defaults to `nil`, meaning "inherit, else false",
  so an explicit `synchronous: false` still overrides an inherited `true`.
  Without `pin`, a nested scope replaces `name` and `action` as before.
- `RubyLLM.with_agent` takes `pin: true`. A pinned scope owns the turn's
  identity: while it is active a nested `with_agent` may only add
  attributes, and the pinned scope's `name`, `action`, `on_trace` and
  `synchronous` stay in force whatever the nested call passes. The previous
  scope is still restored exactly on exit, including when the block raises.
- `RubyLLM.correlation_tracer(synchronous: true, pin: true)` returns the
  `tracer:` lambda `ActiveAgent::Evals::Correlation` (activeagent >= 1.6.3)
  expects, `->(name, action:, attributes:, on_trace:, &block)`, opening a
  pinned, synchronous `with_agent` scope with those arguments. activeagent
  is not a dependency; only the lambda's signature is shared.

### Fixed

- A `with_agent` scope opened inside another one replaced it outright, so
  when an evaluation replay wrapped the code under test in a scope carrying
  `eval.*` attributes, an `on_trace` callback and `synchronous: true`, and
  that code opened its own scope around the actual `chat.ask`, the trace
  lost the evaluation attributes, the callback never received the trace id
  and delivery went back to the background thread. Nested scopes now
  compose as described above, and an evaluation pins its scope so the inner
  one cannot detach the trace from it.

The core gem is republished at 0.3.2 with no changes, so the two gems stay on
one version.


## [0.3.1] - 2026-09-20

### Fixed

- The RubyLLM adapter reads token counts from a RubyLLM 2.x turn. 2.0 moved
  the per-message readers (`input_tokens`, `output_tokens`, `thinking_tokens`)
  to `message.tokens` and puts the round's `Tokens` on the `chat.ruby_llm`
  payload; the adapter only knew the 1.x readers, so every 2.x trace reported
  0 tokens while its spans, timings and errors were correct. The payload's
  `tokens` is read first, then the round's messages with either generation's
  readers, so 1.x traces are unchanged.

The core gem is republished at 0.3.1 with no changes, so the two gems stay on
one version.


## [0.3.0] - 2026-09-12

### Added

- `RubyLLM.with_agent` takes `attributes:`, `on_trace:` and `synchronous:`.
  `attributes` are merged onto the root span of every trace recorded in the
  block, with the `agent.*` identity keys taking precedence, so an evaluation
  can stamp its run and result identifiers on the traces it causes. `on_trace`
  receives each trace the reporter accepted for delivery, so the caller can
  keep the `trace_id` of that delivery attempt; a trace dropped by
  `sample_rate` or a disabled configuration is never announced. Acceptance is
  not ingestion: a delivery that fails afterwards is logged by the reporter,
  not surfaced to the callback. `synchronous: true` delivers in
  the calling thread for that scope only, through the same sampling and
  configuration checks as ordinary delivery; the shared asynchronous
  configuration is untouched, and a delivery failure follows the reporter's
  existing logging policy rather than raising. A turn keeps the scope it
  started under, so a turn left open by a pending tool call and closed later
  by `flush!` still reports with that scope's agent, attributes and callback,
  and a turn that started outside any scope never adopts a later one.
  Nested scopes restore the previous context, including when the block
  raises. A callback that raises is logged by exception class and the trace
  is still delivered. (#5)
- `Reporter#report` takes `sync: true` to deliver in the calling thread for
  that call only, keeping the enabled, configured and sampling checks that
  `report_now` skips, and returns whether the traces were accepted.
  `BatchingReporter#report` delivers that call's traces in the calling
  thread when asked the same, leaving its buffer on its own schedule. The
  RubyLLM adapter now requires core `~> 0.3` for it.

### Fixed

- `Configuration::LOCAL_ENDPOINT_PATH`, the class docs and the README's
  self-hosting example pointed at `/active_agent/api/traces`, a path no
  current dashboard mount serves. The actionagent engine ingests at
  `<mount>/api/traces` and is mounted at `/activeagents` by default, so the
  constant and the docs now say `/activeagents/api/traces` and note that a
  custom mount changes the prefix. (#3)

## [0.2.0] - 2026-08-14

### Added

- The RubyLLM adapter captures conversation content when the configuration's
  `capture_bodies` is enabled: `llm.prompt`, `llm.instructions` and
  `llm.completion` on the root span, and `tool.arguments` / `tool.result` on
  each tool span. Each value is truncated to 4,000 characters
  (`RubyLLM::CONTENT_LIMIT`). `llm.instructions` joins every system message,
  since RubyLLM's `with_instructions` appends by default and reporting only
  the last one would hide a layered base prompt. A tool span records a result
  only when the call succeeded; a raised tool reports its truncated error
  message instead.

  Capture stays **off** by default. Prompts and tool results carry whatever
  the application sends the model, so enabling this is a data-handling
  decision — the truncation is a cap on trace size, not a redaction boundary.

## [0.1.0] - 2026-08-10

First public release of both gems: `activeagents-telemetry` (the shared
core) and `activeagents-telemetry-ruby_llm` (the RubyLLM adapter).

### Added

- Feature parity with the ActiveAgent framework's built-in telemetry, so the
  framework can adopt this gem as a dependency: an `enabled` kill-switch,
  `load_from_hash` for YAML-driven config, child spans (`Span#add_span`,
  flattened by `Trace#to_h`), `Span#set_status`/`status_message`/`measure`,
  `BatchingReporter` (buffered delivery with `batch_size`/`flush_interval`),
  and a pluggable `local_store` for in-process persistence without HTTP.
- Attribute redaction is now actually applied at delivery: span attribute
  keys matching `redact_attributes` (by dot-separated segment) are scrubbed.
  The framework's previous implementation declared the option but never
  enforced it.

- `activeagents-telemetry` — shared core extracted from the ActiveAgent gem's
  telemetry and the RubyLLM adapter: `Configuration`, `Span`, `Trace`, and
  `Reporter`, which together own the `POST /v1/traces` wire format.
- `activeagents-telemetry-ruby_llm` — the RubyLLM adapter, moved out of the
  activeagents monorepo (`ruby_llm_telemetry/`) and ported onto the shared core.

### Changed

- The adapter's namespace moved from `ActiveAgents::RubyLLMTelemetry` to
  `ActiveAgents::Telemetry::RubyLLM`, and the gem name from
  `active_agents-ruby_llm_telemetry` to `activeagents-telemetry-ruby_llm`. The
  predecessor was never published to RubyGems, so there is no upgrade path to
  maintain.
- `subscribe!` now inherits its destination from
  `ActiveAgents::Telemetry.configuration` when arguments are omitted, so an app
  configures the endpoint once for every adapter.
- Errors are reported through `Span#record_error`, which truncates the message
  and never transmits a backtrace.
