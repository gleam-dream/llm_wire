# Mark prompt-cache breakpoints on the request

<a id="adr-0031"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

Anthropic caches a request's prefix only up to a block marked with `cache_control`, and LLM Wire had no way to send that mark. An agent that sends the same tools, system prompt and growing conversation every turn paid for the whole prefix every time. Fabric runs such agents and asked to mark where the stable prefix ends, so that a turn reads the earlier turns from the cache.

For example, an agent with a 6,000-token system prompt and ten tools sends `[system, user, assistant, tool result, …]` on every round. With a breakpoint after the system prompt and one after the last message, the next round reads the system prompt and the earlier rounds from the cache at about a tenth of the input price, and writes only the newest round.

## Decision

- **A breakpoint is a value on the request, not a generation setting.** `llm_wire.with_cache_breakpoints(request, breakpoints)` replaces the request's list, and `llm_wire.cache_breakpoints(request)` reads it. Each `cache.CacheBreakpoint(after:, ttl:)` has a `cache.CacheTtl` of `FiveMinutes` or `OneHour`.
  - `generation.Settings` holds no messages and is reused across conversations ([ADR 0011](0011-reuse-generation-settings.md)). A breakpoint's position counts messages, so it means nothing apart from the conversation it marks. On the request it sits beside the messages; `with_output`, `with_generation` and `append` keep it, and appending keeps every position valid.
  - The admitted `provider.Request` carries the list as `cache_breakpoints`, so a custom adapter can send it or leave it out.
- **`after` counts messages, and a breakpoint ends the prefix at a message end.** The prefix covers the tools, the system prompt and the first `after` messages of the conversation; `after: 0` ends it after the system prompt and the tools. Positions count the conversation as admitted, where the results that answer one turn are put in call order.
  - Anthropic and Google lift system messages out of the conversation into one system prompt sent ahead of it; OpenAI keeps them in place. The checks follow Anthropic's layout, the one that caches by mark, and apply on every provider: there a system message inside the first `after` adds nothing the system prompt does not already cover, so two positions that cover the same non-system messages denote the same prefix.
- **Preparation refuses an invalid list on every provider**, before anything is sent, with `InvalidRequest(InvalidCacheBreakpoint(problem))`. It checks, in this order:
  - `TooManyBreakpoints(maximum: 4)`: more than four breakpoints, Anthropic's limit.
  - `BreakpointOutOfRange(after:, messages:)`: `after` is below 0 or above the number of messages.
  - `DuplicateBreakpoint(after:)`: the breakpoint covers the same non-system messages as an earlier one, an equal `after` included.
  - `BreakpointsNotAscending(after:)`: the breakpoint's `after` is below the one before it. The list is refused rather than sorted, so that the request says what is sent and the TTL rule below reads in the caller's order.
  - `OneHourAfterFiveMinutes(after:)`: a `OneHour` breakpoint follows a `FiveMinutes` one. Anthropic requires the longer TTLs first.
  - `NothingToCache(after:)`: the breakpoint covers no non-system message and the request has neither system text nor a tool, so its prefix is empty.
- **`after: 0` without a system prompt marks the last tool**, which ends a prefix of the tools alone, because Anthropic builds the prefix from tools, then system, then messages. Without system text and without tools it is `NothingToCache`.
- **Anthropic marks the last block of the covered prefix** with `"cache_control": {"type": "ephemeral"}` for `FiveMinutes` and `{"type": "ephemeral", "ttl": "1h"}` for `OneHour`, Anthropic's documented forms; no beta header is needed.
  - When the breakpoint covers a non-system message, the mark goes on the last content block of the last non-system message it covers. A message sent as a string becomes one text block that carries the mark.
  - When it covers none, the mark goes on the system prompt, sent as a list of one text block while it is marked, or on the last tool when there is no system text.
  - Anthropic refuses a mark on an empty text block and on a thinking block, and a replayed block of a type this version does not know is sent unchanged ([ADR 0024](0024-replay-anthropic-thinking-blocks-in-tool-rounds.md)). A breakpoint whose last block is one of these, or whose message has no block, is refused with `UnmarkableBlock(after:)`.
  - A request without breakpoints is encoded byte for byte as before.
- **OpenAI and Google ignore breakpoints.** Their request bytes are the same with and without them. This is an explicit exception to refusing unsupported features rather than dropping them, and it is limited to hints that cannot change the output: a breakpoint changes what a provider may cache and bill, never the content it reads or the answer. OpenAI caches a repeated prefix automatically, and Google caches implicitly or through `cachedContent`, which the request already carries. Refusing would make a caller that serves several providers build each request per provider. The checks above still apply, so a list that is wrong for one provider is wrong for all.
- **Usage is unchanged.** Anthropic's `cache_read_input_tokens` and `cache_creation_input_tokens` already map to `cache_read_tokens` and `cache_write_tokens` ([ADR 0028](0028-count-cached-tokens-as-input.md)), and they show whether a breakpoint paid off.
- Rejected:
  - A generation setting, which would keep positions apart from the messages they count and let one `Settings` value carry them into an unrelated conversation.
  - A mark on `message.Message`, which changes the stored message codec and every persisted conversation, while the right place to end the prefix moves with each turn.
  - Sorting the list, which hides a caller's mistake and makes the TTL order depend on a rewrite.
  - Anthropic's automatic caching, a single top-level `cache_control`, which leaves the caller no say in where the stable prefix ends.

## Consequences

- Breaking: `provider.Request` has one more field, so a custom adapter that builds it or matches it without `..` stops compiling. `error.RequestProblem` gains `InvalidCacheBreakpoint`. The release is 0.5.0.
- A prefix shorter than the model's minimum cacheable length is neither cached nor refused; Anthropic reports no cache write, and the usage shows it.
- A cache write costs more than uncached input (1.25 times for five minutes, twice for an hour), so a breakpoint pays off only when the prefix is read again within its TTL. Choosing positions is the caller's decision.
- Fabric places its breakpoints from this contract in its own ADR.
