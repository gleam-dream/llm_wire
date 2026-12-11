# Replay Anthropic thinking blocks in tool rounds

<a id="adr-0024"></a>

> Amended by [ADR 0031](0031-mark-prompt-cache-breakpoints-on-the-request.md) for cache marks on replayed text: a replayed text block may carry one appended `cache_control` member, with every kept member unchanged. Thinking, redacted thinking and unknown blocks are still sent exactly as kept.
>
> Amended by [ADR 0032](0032-leave-out-anthropic-thinking-whose-prefix-changed.md): the replay data records the digest of the prefix the turn answered, and thinking and redacted thinking blocks are left out when the content before the turn changed.

## Decision and alternatives

- Anthropic requires every thinking and redacted thinking block of a tool-requesting assistant turn to come back unchanged, signatures included, with the tool results; a modified block is a 400. The reducer read thinking as reasoning progress and dropped the signatures and redacted data, and the assistant turn had no place for them. ADR 0020 therefore refused a thinking level on Anthropic while a tool round continued, and left a pending ruling on how replay data would carry the blocks. A model that thinks by default sent its turn back without them.
- On 2026-11-25 the repository owner ruled that the blocks travel through conversation replay unchanged. A tool-requesting Anthropic turn that has thinking keeps its content blocks, in the order Anthropic sent them, as the turn's opaque `provider_data`: thinking with its text and signature, redacted thinking with its data, non-empty text, and each tool call by id and name. It uses the format already used for Google's signed parts: a JSON array of block JSON strings. A turn with neither thinking nor an unknown block keeps no data, as before.
- The encoder sends the blocks back in that order. Thinking and text blocks are sent exactly as kept; each tool call is written from the turn's own call, so arguments have one encoding. Before sending, the encoder checks that the data's text and tool calls are exactly the turn's, and refuses with `InvalidProviderData` otherwise, as it does for Google's signed parts.
- The refusal `ThinkingUnsupported(ThinkingInToolRound)` is removed: a provider turn now carries its thinking, and an application-written tool turn has none to carry. The library sends adaptive thinking, which does not require the last assistant turn to start with a thinking block.
- The owner also ruled, on the same day, that a content block of a type this version does not know is part of the turn and survives replay byte for byte. The reducer keeps it uninterpreted as the raw `content_block` JSON of its start event, exactly as received, and the encoder sends it back unchanged in its place; only text and tool calls are checked against the turn. Its deltas carry nothing the turn can replay and stay skipped, reported as `UnrecognizedEvent` under ADR 0022. A turn with such a block keeps replay data even without thinking.
- Rejected: storing only the thinking blocks and placing them before the text and calls. Adaptive thinking interleaves thinking between tool calls, and Anthropic rejects blocks that are moved.
- Rejected: public typed thinking blocks on `AssistantTurn`. The blocks are provider-owned and opaque; a typed field would invite edits that Anthropic rejects, and the turn codec already stores `provider_data` unchanged.

## Evidence and limits

- `test/llm_wire_anthropic_thinking_replay_test.gleam` runs a stream in the shape Anthropic documents for extended thinking with tools (thinking deltas, a `signature_delta` before the block stop, a redacted block that arrives whole, text, a tool call) and prepares the next request. Before the change the turn had no replay data and preparation failed with `ThinkingUnsupported(ThinkingInToolRound)`.
- The same test file adds a block of an unknown type, with members out of order, a number written `1.50` and nested values, between the thinking and the redacted block; the next request carries it byte for byte in that place. Before the change the block was dropped from the replay.
- Replay data now includes the thinking text and the turn's text, so it counts against `limit.ProviderMetadataBytes` (1 MiB by default). A response with very long thinking can exceed it and fail with `LimitExceeded(ProviderMetadataBytes)`; the caller can raise the limit.
- No live Anthropic exchange was recorded (the repository has no Anthropic cassette); the shapes follow Anthropic's extended-thinking and streaming documentation as read on 2026-11-25. Whether Anthropic accepts an adaptive-thinking request after an application-written tool turn rests on that documentation.
- An answer turn (`Answer`) still has no turn value, so thinking before a final answer is not replayed; Anthropic allows earlier turns' thinking to be omitted outside a tool round.
