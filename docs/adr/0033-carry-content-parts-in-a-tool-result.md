# Carry content parts in a tool result

<a id="adr-0033"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

A tool result was text only: `message.ToolResult(call_id:, content: String)`. A computer-use agent's screenshot tool could answer only with the image as base64 text, which the model reads as characters, not as an image. The motivating caller is a set of Fabric tools for a VNC client (screenshot, click, type), whose screenshot tool returns PNG bytes.

All three built-in providers now read images inside a tool result, so the image can stay where it belongs: in the result of the call that took it.

## Decision

- **`message.Message` gains `ToolResultParts(call_id:, parts: List(Content))`**, the result of one call made of content parts: text, inline images and inline files. It pairs with its call exactly as `ToolResult` does; the two forms mix freely in one batch of results. `llm_wire.tool_result_parts(call, parts)` builds it.
- **`ToolResult` stays.** Most tools answer with text, and every caller already builds it. A new variant is additive: `Message` is documented to gain variants and to be matched with a `_` arm (ADR 0021 added `Content` variants the same way).
- **Each provider receives the parts in its own tool-result form.**
  - **OpenAI Responses:** `function_call_output` with `output` as an array of `input_text`, `input_image` (base64 data URL) and `input_file` items, the same items a user message's parts become.
  - **Anthropic Messages:** `tool_result` with `content` as an array of `text`, `image` and `document` blocks, the same blocks a user message's parts become, with the same `application/pdf`-only refusal for documents.
  - **Google GenerateContent:** `functionResponse` whose `response` is built from the text parts, joined in order with a line break, exactly as `ToolResult` builds it from its text (a JSON object verbatim, any other text as `{"output": text}`), and whose `parts` hold each image and file as `inlineData` with its media type and data.
  - An inline file whose media type is an image is sent as the provider's image, and a remote image URL is refused by Anthropic and Google, as in a user message (ADR 0021).
- **No fallback message.** Each provider has a native form, so the image is never moved out of the result.
  - Rejected: sending the image in a user message after the results on every provider. It would work on models without multimodal tool results, but it splits one result across two places, so with several calls in a batch the model must guess which image answers which call, and the extra content reads as the user speaking rather than as the tool's output, which Anthropic's guidance on untrusted tool content advises against.
  - Rejected: choosing the fallback per model. LLM Wire keeps no model table (as for thinking levels, ADR 0020); a model that cannot read the parts answers with its own status.
- **Gemini's multimodal function responses are documented for Gemini 3 and later.** An earlier Gemini model may refuse `functionResponse.parts`; the refusal is the provider's `Status` failure. Gemini's schema lets `response` reference a part through `{"$ref": displayName}`. LLM Wire sends no display name and no reference: the reference is optional, and inserting one would rewrite the caller's response object.
- **The message codec stores it in `llm_wire.message.v1`** as `{"role": "tool", "call_id", "parts": [...]}`, with the same part encoding as `UserParts`. A stored `ToolResult` keeps `content`, so values stored by earlier versions decode unchanged; an earlier version fails to decode a stored `ToolResultParts`, which it cannot represent.
- **Custom adapters receive the variant** in `provider.Request.messages`. An adapter that cannot carry parts refuses from its encoder, as for any part it cannot carry.

## Evidence and limits

- The wire forms follow the providers' reference documentation, read on 2026-12-20: OpenAI's Responses API reference (`function_call_output.output` is a string or an array of `input_text`, `input_image` and `input_file`), Anthropic's "Handle tool calls" guide (`tool_result` content of text, image, document and search-result blocks; a computer-use or browser-use toolset result takes only text and image) and Gemini's `FunctionResponse` reference (`parts` of `FunctionResponsePart` with `inlineData`) and its function-calling guide (multimodal function responses for Gemini 3 and later).
- `test/llm_wire_tool_result_parts_test.gleam` pins each provider's encoding, the image-file conversion, the refusals, result pairing and the codec round trip. No live scenario records an image in a tool result: a recording spends provider tokens and needs its own authorization. Until one is recorded, the wire forms are documentation-shaped.
- Request bodies stay bounded by `limit.RequestBytes`, 1 MiB by default; a caller returning screenshots raises it with `llm_wire.with_limit`.

## Consequences

- Breaking change: none for a `case` over `Message` written with a `_` arm. A `case` without one stops compiling and needs a `ToolResultParts` arm; the scripted test adapter and the public consumer gain one.
- Fabric can carry a tool's images to the model by sending `ToolResultParts` instead of `ToolResult`.
