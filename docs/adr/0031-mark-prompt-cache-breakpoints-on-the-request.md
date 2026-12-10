# Mark prompt-cache breakpoints on the request

<a id="adr-0031"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

Anthropic caches a request's prefix only up to a block marked with `cache_control`, and LLM Wire had no way to send that mark. An agent that sends the same tools, system prompt and growing conversation every turn paid for the whole prefix every time. Fabric runs such agents and asked to mark where the stable prefix ends, so that a turn reads the earlier turns from the cache.

For example, an agent with a 6,000-token system prompt and ten tools sends `[system, user, assistant, tool result, …]` on every round. With a breakpoint after the system prompt and one after the last message, the next round reads the system prompt and the earlier rounds from the cache at about a tenth of the input price, and writes only the newest round.

## Decision

The contract, covering the API, the checks and their order, and the Anthropic wire form, lives in the Cache breakpoints unit of [the generation design](../design/generation/design.typ). This record keeps the choices and why they were made.

- **Breakpoints live on the request, not in the generation settings.** `generation.Settings` holds no messages and is reused across conversations ([ADR 0011](0011-reuse-generation-settings.md)). A breakpoint's position counts messages, so it means nothing apart from the conversation it marks.
- **A position is a message count (`after`), and the prefix ends at a message end.** Callers already hold the conversation as a list, and a count survives appending. A mark on a content block would need the caller to know each provider's block layout.
- **The checks follow Anthropic's layout and apply on every provider.** Anthropic is the provider that caches by mark, and its limits (four marks, longer TTLs first) and its layout (tools, then system, then messages, with system messages lifted out) decide what a list may say. Applying the checks everywhere makes a list that is wrong for one provider wrong for all, so a caller cannot ship a request that only fails once it is routed to Anthropic. The same layout makes two positions that differ only by system messages duplicates.
- **An out-of-order list is refused, not sorted,** so that the request states what is sent and the TTL rule reads in the caller's order.
- **`after: 0` without system text marks the last tool,** because Anthropic's prefix starts with the tools. With nothing to mark, the request is refused rather than sent without a mark.
- **OpenAI and Google leave breakpoints out.** This is an explicit exception to refusing what a provider cannot carry, and it is limited to output-neutral hints: a breakpoint changes what a provider may cache and bill, never what it reads or answers. OpenAI caches a repeated prefix automatically, and Google caches implicitly or through `cachedContent`. Refusing would make a caller that serves several providers build each request per provider.
- **A replayed Anthropic text block may carry the mark. This narrowly amends [ADR 0024](0024-replay-anthropic-thinking-blocks-in-tool-rounds.md).** A turn often ends with text, and refusing a mark there would leave the end of a tool round uncacheable. The mark is one extra `cache_control` member appended to the block's kept JSON, and every kept member stays byte-identical, unknown members included. `cache_control` is request metadata that neither the model nor the replay check reads. Thinking, redacted thinking and blocks of unknown type stay exactly as kept, and a breakpoint ending on one is refused (`UnmarkableBlock`): Anthropic takes no mark on thinking, and the library cannot know what an unknown block admits.
- **Usage is unchanged.** [ADR 0028](0028-count-cached-tokens-as-input.md) already reports cache reads and writes, which show whether a breakpoint paid off.
- Rejected:
  - A generation setting, which would keep positions apart from the messages they count and let one `Settings` value carry them into an unrelated conversation.
  - A mark on `message.Message`, which changes the stored message codec and every persisted conversation, while the right place to end the prefix moves with each turn.
  - Sorting the list, which hides a caller's mistake and makes the TTL order depend on a rewrite.
  - Anthropic's automatic caching, a single top-level `cache_control`, which leaves the caller no say in where the stable prefix ends.
  - Refusing a mark on any replayed block, which keeps ADR 0024's wording but makes a tool round's final text uncacheable.

## Consequences

- Breaking: `provider.Request` has one more field, so a custom adapter that builds it or matches it without `..` stops compiling. `error.RequestProblem` gains `InvalidCacheBreakpoint`. The release is 0.5.0.
- A prefix shorter than the model's minimum cacheable length is neither cached nor refused; Anthropic reports no cache write, and the usage shows it.
- A cache write costs more than uncached input (1.25 times for five minutes, twice for an hour), so a breakpoint pays off only when the prefix is read again within its TTL. Choosing positions is the caller's decision.
- Fabric places its breakpoints from this contract in its own ADR.
