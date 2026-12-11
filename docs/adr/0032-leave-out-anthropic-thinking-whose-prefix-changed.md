# Leave out Anthropic thinking whose prefix changed

<a id="adr-0032"></a>

> Amends [ADR 0024](0024-replay-anthropic-thinking-blocks-in-tool-rounds.md): a replayed turn's thinking and redacted thinking blocks are sent back only while the content before the turn is the content it answered.

Proposed with the change that adds it; the pull request's merge accepts it.

Anthropic binds a thinking block's signature to the content before it. A request whose earlier content changed after the turn was answered is refused:

> messages.5.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation. Remove the block, or set `thinking.block_binding.prefix_mismatch_behavior` to "drop_block". … Content before this block differs from when it was created.

Callers that own their history change earlier content on purpose. Fabric's view shortens a tool result it has read to a stub, which keeps a long run inside the context window. On 2026-12-10 its ledger run on `claude-sonnet-5-5` was refused this way: the third request differed from the second only in the first page's tool result, elided after the second turn, and the second turn's thinking was sent back unchanged. The model thinks by default, so the request had no thinking level.

## Decision

- **A turn's replay data records the prefix it answered.** The prefix is the request's system text and every message, as LLM Wire encoded them, without `cache_control` members. The data stores its SHA-256 digest beside the blocks, as `{"prefix": "sha256:…", "blocks": [...]}`.
- **On replay the encoder compares that digest with the digest of the content before the turn in the new request.** When they differ, the turn's thinking and redacted thinking blocks are left out. Its text, its calls and any block of an unknown type are sent as before and checked against the turn as before.
- **Cache marks are not part of the prefix.** Breakpoints move from one request to the next (ADR 0031), and moving one must not cost a turn its thinking. A replayed earlier turn is part of the prefix as it is sent in this request, so a turn whose thinking was left out once is left out the same way every time.
- **The prefix holds system text and messages only.** Tools and the model are not in it, as no evidence shows Anthropic binds to them; a refusal with an unchanged prefix would add them.
- **Replay data without a prefix sends its blocks as before.** Turns stored by 0.5 and earlier keep working, and the stored turn codec (`llm_wire.turn.v1`) is unchanged: replay data stays an opaque string.
- Rejected:
  - Anthropic's `thinking.block_binding.prefix_mismatch_behavior: "drop_block"`. It needs a beta header, applies only to Anthropic's own endpoint and leaves the decision to the server; the client already knows what it changed.
  - Dropping thinking from every replayed turn but the last. It loses thinking that is still valid and that the model may need in a tool loop.
  - Leaving the stub to the caller. The caller cannot see or edit the blocks (ADR 0024), so it would have to throw away the whole turn's replay data.
  - Storing the prefix's text instead of its digest. It would make every turn's replay data as large as the conversation before it.

## Evidence

- `test/llm_wire_anthropic_thinking_binding_test.gleam` prepares, offline, a two-call weather round whose first result is replaced by a stub, and the shape of Fabric's refused ledger request. Before the change the later turn kept its thinking block; the tests were committed first and failed for that reason. The same file checks that an unchanged prefix keeps thinking while cache marks move, and that replay data without a digest replays as before.
- `test/cassettes/live/anthropic-thinking-prefix-changed.json`, recorded on 2026-12-11 (UTC) on `claude-sonnet-5-5` and replayed offline by `llm_wire_live_replay_test`, holds four exchanges: the call for Paris, the call for Rome after a thinking block, the request with Paris's result replaced by a stub and Rome's thinking left out (200), and the same request with that thinking sent back as 0.5.0 sent it (400, "first at `messages.2.content.0`", the changed result). A plain "Paris, then Rome" prompt did not think before the second call, at the default or at a medium level; the recorded request sets a high level and makes the second city depend on the first result.

## Consequences

- Breaking change: none. Old replay data decodes and replays unchanged. The internal adapter seam passes an encoding's binding to the reducer; `provider.new` keeps its signature and custom adapters are unaffected.
- A turn whose thinking was left out is sent without it. Adaptive thinking does not require one (ADR 0024), and Anthropic's own error proposes removing the block.
- Every Anthropic request hashes its prefix once, and each replayed turn with a prefix compares one digest; replay data grows by about 80 bytes.
- An application-written change that leaves the encoded content byte-identical, such as rewriting a message to the same text, keeps the thinking.
