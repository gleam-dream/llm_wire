# Carry content parts in a tool result

<a id="adr-0033"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

A tool result was text only: `message.ToolResult(call_id:, content: String)`. A tool that produces media, such as a screenshot or a rendered PDF, could answer only with base64 text, which the model reads as characters, not as an image or a document. The motivating caller is a computer-use agent over a VNC client, whose tools act, wait until the screen is still, and return a PNG; a report tool that returns a PDF is the same case.

All three built-in providers now read media inside a tool result, so the media can stay where they belong: in the result of the call that produced them.

## Decision

- **`message.Message` gains `ToolResultParts(call_id:, parts: List(Content))`**, the result of one call made of content parts: text, inline images and inline files. It pairs with its call exactly as `ToolResult` does; the two forms mix freely in one batch of results. `llm_wire.tool_result_parts(call, parts)` builds it. The parts are the `Content` values a user message uses, so a caller learns one vocabulary for both.
- **Building parts from bytes takes one call.** `message.inline_image(mime_type:, bytes:)` and `message.inline_file(mime_type:, file_name:, bytes:)` base64-encode the bytes a tool produced; the `InlineImagePart` and `InlineFilePart` variants stay for a caller that already holds base64. They serve user messages as well.
- **A tool result admits the parts the provider admits in a user message, and refuses the same ones during preparation, before any I/O.** This is the one rule a caller learns; where a provider is narrower inside a result than its user messages, the provider refuses (below).
- **A result with no parts is sent as an empty text result**, which every provider takes; an OpenAI `output` array or an Anthropic `content` array with no items is never sent.
- **`ToolResult` stays.** Most tools answer with text, and every caller already builds it. A new variant is additive: `Message` is documented to gain variants and to be matched with a `_` arm (ADR 0021 added `Content` variants the same way). Text alone has two spellings, `ToolResult(id, text)` and `ToolResultParts(id, [TextPart(text)])`. They are kept distinct, not normalized: they encode differently (OpenAI takes a string or an array) and a stored value must decode to what was stored. A text tool uses `tool_result`.
- **Each provider receives the parts in its own tool-result form.**
  - **OpenAI Responses:** `function_call_output` with `output` as an array of `input_text`, `input_image` (base64 data URL) and `input_file` items, the same items a user message's parts become.
  - **Anthropic Messages:** `tool_result` with `content` as an array of `text`, `image` and `document` blocks, the same blocks a user message's parts become, with the same `application/pdf`-only refusal for documents.
  - **Google GenerateContent:** `functionResponse` whose `response` is built from the text parts, joined in order with a line break, exactly as `ToolResult` builds it from its text (a JSON object verbatim, any other text as `{"output": text}`, and `{"output": ""}` when the result has no text), and whose `parts` hold each image and file as `inlineData` with its media type and data.
  - An inline file whose media type is an image is sent as the provider's image, and a remote image URL is refused by Anthropic and Google, as in a user message (ADR 0021).
- **Where a provider cannot take a part, the request is refused, not rewritten.** Each provider has a native form, so media are never moved out of the result, and no part is silently dropped or turned into text. The refusals are the documented fallback:
  - an image URL on Anthropic or Google, and a non-PDF document on Anthropic, are refused during preparation (`InvalidRequest`), as in a user message;
  - a document in the result of Anthropic's computer-use or browser-use toolset, a media type Gemini does not take in a function response, and any media on a Gemini model before 3 are refused by the provider (`Status` 400), since LLM Wire keeps no model or toolset table;
  - an application that wants a different degradation, such as a text note in place of a part, builds that result itself; it knows its tool and its model.
  - Rejected: sending the image in a user message after the results on every provider. It would work on models without multimodal tool results, but it splits one result across two places, so with several calls in a batch the model must guess which image answers which call, and the extra content reads as the user speaking rather than as the tool's output, which Anthropic's guidance on untrusted tool content advises against.
  - Rejected: choosing the fallback per model. LLM Wire keeps no model table (as for thinking levels, ADR 0020); a model that cannot read the parts answers with its own status.
- **Gemini's multimodal function responses are documented for Gemini 3 and later.** An earlier Gemini model may refuse `functionResponse.parts`; the refusal is the provider's `Status` failure. Gemini's schema lets `response` reference a part through `{"$ref": displayName}`. LLM Wire sends no display name and no reference: the reference is optional, and inserting one would rewrite the caller's response object.
- **The message codec stores it in `llm_wire.message.v1`** as `{"role": "tool", "call_id", "parts": [...]}`, with the same part encoding as `UserParts`. A stored `ToolResult` keeps `content`, so values stored by earlier versions decode unchanged; an earlier version fails to decode a stored `ToolResultParts`, which it cannot represent.
- **Custom adapters receive the variant** in `provider.Request.messages`. An adapter that cannot carry parts refuses from its encoder, as for any part it cannot carry.

## Evidence and limits

- The wire forms follow the providers' reference documentation, read on 2026-12-20: OpenAI's Responses API reference (`function_call_output.output` is a string or an array of `input_text`, `input_image` and `input_file`), Anthropic's "Handle tool calls" guide (`tool_result` content of text, image, document and search-result blocks; a computer-use or browser-use toolset result takes only text and image) and Gemini's `FunctionResponse` reference (`parts` of `FunctionResponsePart` with `inlineData`) and its function-calling guide (multimodal function responses for Gemini 3 and later).
- `test/llm_wire_tool_result_parts_test.gleam` pins each provider's encoding of images and files, the byte helpers, the empty result, the Google response without text, the image-file conversion, the refusals, result pairing and the codec round trip. On 2026-12-21 a live tool round on each provider (`openai-tool-result-media` on `gpt-6.2-sol`, `google-tool-result-media` on `gemini-3.8-flash`, `anthropic-tool-result-media` on `claude-sonnet-5-5`) sent a result of text, a red PNG and the invoice PDF; each model named the colour and the total, and replay checks that offline. A computer-use toolset result and an image URL are not recorded.
- Request bodies stay bounded by `limit.RequestBytes`, 1 MiB by default; a caller returning screenshots raises it with `llm_wire.with_limit`.

## Consequences

- Breaking change: none for a `case` over `Message` written with a `_` arm. A `case` without one stops compiling and needs a `ToolResultParts` arm; the scripted test adapter and the public consumer gain one.
- Fabric can carry a tool's media to the model by sending `ToolResultParts` instead of `ToolResult`.
- Media in a result ride every later request of the conversation, so history size is the caller's to manage: the caller decides which old results to keep, and raises `limit.RequestBytes` for the media it sends.
