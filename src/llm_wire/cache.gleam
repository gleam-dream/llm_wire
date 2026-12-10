//// Prompt-cache breakpoints: where the stable prefix of a request ends.
////
//// Set them with `llm_wire.with_cache_breakpoints`. A breakpoint's prefix
//// covers the tools, the system prompt and the first `after` messages of
//// the conversation; `after: 0` ends it after the system prompt and the
//// tools.
////
//// ```gleam
//// llm_wire.request(model, conversation)
//// |> llm_wire.with_tools(tools)
//// |> llm_wire.with_cache_breakpoints([
////   cache.CacheBreakpoint(after: 0, ttl: cache.OneHour),
////   cache.CacheBreakpoint(
////     after: list.length(conversation),
////     ttl: cache.FiveMinutes,
////   ),
//// ])
//// ```
////
//// `llm_wire.prepare` refuses, on every provider, more than four
//// breakpoints, a position outside the conversation, two breakpoints that
//// cover the same messages (system messages do not count: Anthropic sends
//// them ahead of the conversation), positions that do not ascend, a
//// `OneHour` breakpoint after a `FiveMinutes` one, and a prefix with no
//// message, no system text and no tool.
////
//// Anthropic marks the last block of each prefix with `cache_control`;
//// with `after: 0` that is the system prompt, or the last tool when there
//// is no system text. OpenAI and Google cache by their own rules and leave
//// breakpoints out: their request is the same with and without them. The
//// cache reads and writes a call produced are in `message.Usage`.

/// How long the provider keeps a cached prefix after its last use.
pub type CacheTtl {
  /// Anthropic `{"type": "ephemeral"}`.
  FiveMinutes
  /// Anthropic `{"type": "ephemeral", "ttl": "1h"}`. A cache write costs
  /// more than a five-minute one.
  OneHour
}

/// The prefix of tools, system prompt and the first `after` messages is
/// stable: ask the provider to cache it for `ttl`.
pub type CacheBreakpoint {
  CacheBreakpoint(after: Int, ttl: CacheTtl)
}

/// The most breakpoints one request may carry: Anthropic's limit.
pub const max_breakpoints = 4
