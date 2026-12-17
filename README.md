# LLM Wire

> **LLM Wire 0.5.1 fixes Anthropic tool rounds after earlier content changed.** A tool turn's thinking is left out when the content before it changed, which Anthropic otherwise refuses with 400. It has no breaking changes; see the [changelog](https://github.com/gleam-dream/llm_wire/blob/main/CHANGELOG.md).
>
> **0.5.0 was a breaking release.** Read the [migration guide](https://github.com/gleam-dream/llm_wire/blob/main/docs/MIGRATION.md) before you upgrade from 0.4.
>
> - A request can carry prompt-cache breakpoints (`llm_wire.with_cache_breakpoints`), each a five-minute or one-hour `cache.CacheBreakpoint`. Anthropic marks them with `cache_control`; OpenAI and Google leave them out, and their requests are unchanged.
> - `provider.Request` gains `cache_breakpoints`, so a custom adapter that builds or fully matches it must add the field.
> - `error.RequestProblem` gains `InvalidCacheBreakpoint`, which preparation returns for an invalid list on every provider.
> - The `http_gun >= 0.4.0 and < 0.5.0`, `sinal >= 0.2.0 and < 0.4.0` and `json_blueprint >= 3.0.0 and < 4.0.0` ranges are unchanged.

[![CI](https://github.com/gleam-dream/llm_wire/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/llm_wire/actions/workflows/ci.yml)
[![llm_wire on Hex](https://img.shields.io/hexpm/v/llm_wire?label=Hex%3A%20llm_wire)](https://hex.pm/packages/llm_wire)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

Typed, bounded LLM calls for Gleam on Erlang/OTP, with typed results and application-owned conversation history, tool effects, and retry policy. Requires Gleam 1.18 or newer.

## What it provides

- Built-in generation adapters for OpenAI Responses, Anthropic Messages, and Google GenerateContent, plus a custom adapter interface.
- Reusable generation settings for output-token limits, temperature, top-p, stop sequences, and provider-specific cache references, and prompt-cache breakpoints on a request.
- Codec-backed structured answers decoded into Gleam values, with unsupported provider schema profiles rejected during preparation.
- Typed tool declarations and admitted tool calls. The caller decides whether to authorize and execute each call.
- Semantic streaming progress or a collected outcome, including text, tool arguments, refusal, reasoning, and usage updates.
- Finite request, response, queue, text, and tool-argument bounds, with whole-call, first-progress, and idle-gap timeouts.
- Normalized outcomes and failures with send evidence, plus retry advice that can include the provider's `Retry-After` delay.
- Typed classification questions with a built-in TypeSafe wire, custom pure wires, and durable evidence receipts.
- Bounded inline Google audio transcription that returns completed text.
- Offline scripted-provider testing and correlated Sinal lifecycle observations.

## When to use it

Use LLM Wire for typed extraction or generation in a backend or interactive application; for an agent that needs an explicit tool loop; or for typed classification and short inline-audio transcription. Its core lifecycle is `Request -> prepare -> Prepared -> run/stream -> Outcome or Failure`:

```mermaid
flowchart LR
  app["Application: request, history, policy"] --> prepare["prepare<br/>validate and encode"]
  prepare --> prepared["Prepared"]
  prepared --> execute["run or stream"]
  client["Application-owned HTTP Gun client"] --> execute
  execute --> provider["Provider protocol"]
  provider --> execute
  execute --> result["Outcome, Failure, or stream progress"]
  result --> app
```

The application owns the shared HTTP Gun client and can supervise it under its OTP supervisor. A generation stream has a per-call owner process that coordinates its HTTP work; the caller's process owns the stream lifetime. Classification and transcription use separate buffered request lifecycles.

LLM Wire is a wire and execution library, not an agent framework. The caller owns the conversation loop, history and storage, authorization, tool execution, retries, round budgets, and durable recovery. The built-in classification wire is TypeSafe; other protocols need a custom wire. Transcription handles one bounded inline audio request, not real-time audio or remote file management.

## Install

Add LLM Wire and HTTP Gun from Hex to an Erlang-targeted Gleam application.
Declare HTTP Gun directly when passing its client to LLM Wire:

```sh
gleam add llm_wire http_gun
```

Commit `gleam.toml` and `manifest.toml` to retain the resolved versions.

## Make a call

The application starts and owns its HTTP Gun client. Pass that client and a
provider configuration to this function. Import `http_gun`, `llm_wire`,
`llm_wire/error` and `llm_wire/openai`; the [complete consumer](examples/consumer/src/llm_wire_consumer.gleam)
supplies the imports and exercises the same function with scripted responses.
For a real provider, supply your own API key and select an available model.

<!-- prettier-ignore-start -->

<!-- snips: examples/consumer/src/llm_wire_consumer.gleam#common-call -->
```gleam
/// OpenAI with the default limits and timeouts.
pub fn openai_config(api_key: String) -> llm_wire.Config {
  openai.new(api_key) |> openai.config
}

pub fn question(text: String) -> llm_wire.Request(String) {
  llm_wire.request("gpt-5", [llm_wire.user(text)])
}

/// Prepare, run, and read the answer or a one-line failure.
pub fn ask(
  client: http_gun.Client,
  config: llm_wire.Config,
  text: String,
) -> Result(String, String) {
  case llm_wire.prepare(config, question(text)) {
    Error(problem) -> Error(error.describe_prepare_error(problem))
    Ok(prepared) ->
      case llm_wire.run(client, prepared) {
        Ok(llm_wire.Answer(text:, ..)) -> Ok(text)
        Ok(_) -> Error("no final answer")
        Error(failure) -> Error(llm_wire.describe_failure(failure))
      }
  }
}

```

<!-- prettier-ignore-end -->

`prepare` validates and encodes without I/O. `run` performs one call and returns a typed outcome or failure. For generation, the default whole-call timeout is 600 seconds, first semantic progress is 180 seconds, and the idle gap is 60 seconds. See [all generation bounds](src/llm_wire/limit.gleam) and [generation settings](src/llm_wire/generation.gleam).

## Outcomes as done, failed or uncertain

A durable runtime, or any caller that records attempts at an outside effect, needs to know whether each call's effect is done (performed, with a result), failed (certainly not performed, so trying again cannot duplicate it) or uncertain (not known whether it was performed). LLM Wire keeps its own types; `run`, `collect`, classification and transcription results map to these three:

| Call result                           | Effect outcome | Why                                                                                                     |
| ------------------------------------- | -------------- | ------------------------------------------------------------------------------------------------------- |
| `Ok(_)`                               | done           | Every `Outcome` variant, `NeedsTools` and `OutputLimited` included, is an answer the provider finished. |
| `Error(Failure(sent: NotSent, ..))`   | failed         | Nothing reached the network.                                                                            |
| `Error(Failure(sent: Completed, ..))` | failed         | The provider finished with an error and no provider-hosted tool started; only tokens were spent.        |
| `Error(Failure(sent: MaybeSent, ..))` | uncertain      | The provider may have received the request, or a provider-hosted tool started.                          |

Whether to try again is a separate question: `llm_wire.advise` answers it.

## Operational notes

- `llm_wire.advise` reports whether another attempt may help; it never schedules a retry. A `MaybeSent` failure may already have cost tokens. Cap a provider delay against the caller's remaining budget before sleeping.
- A stop reason that this version does not know, such as one a provider added after the release, ends the call with `UnrecognizedStop`. It carries the provider's reason and what arrived before it; the application decides whether that text is an answer.
- `llm_wire.with_cache_breakpoints` marks where a request's stable prefix ends, so Anthropic reads it from its cache; OpenAI and Google leave the marks out and send the same request. Preparation refuses more than four breakpoints, positions that do not ascend or repeat, and a one-hour mark after a five-minute one. A cache write costs more than uncached input, so mark only a prefix the next call reuses.
- Closing a stream ends local work. It does not prove that the provider rolled back or stopped processing the request.
- Request JSON and prompts can contain sensitive data; transcription request JSON contains the encoded audio. Do not log them by default.
- Structured-output codecs must fit the selected provider's admitted schema profile. Preparation reports unsupported schemas before execution. On OpenAI and Anthropic an optional field is sent as required and nullable. A `null` for an optional field whose own codec does not accept `null` is removed from the answer before decoding; a codec that accepts `null` keeps it.
- Send a PDF as `message.InlineFilePart`, and raise `limit.RequestBytes` (1 MiB by default) for large files. `openai.with_store(False)` asks OpenAI not to store responses; LLM Wire does not carry OpenAI's encrypted reasoning, so a tool round then replays without the model's earlier reasoning.
- Keep transport trust and destination policy on the application-owned HTTP Gun client; use HTTPS for remote endpoints.

## Codecs and process copies

LLM Wire requires `json_blueprint` 4.0.0 or later, below 5.0.0. Which codec shape to use, and why, is in the
[JSON Blueprint codec practice guide](https://github.com/gleam-dream/json_blueprint/blob/main/docs/CODEC-PRACTICE.md); this section states only what LLM Wire copies.

Each call starts an owner process, and the owner starts an HTTP worker. The BEAM copies what a process start or a message carries, without keeping shared terms shared. A call copies its tool list about five times: three times into the owner and twice into the worker. It also copies the prepared request, which holds the conversation messages, twice (once into the owner, once into the worker). A tool built with `tool.new` holds its schema, its contract and a decode function that holds the whole input codec, so every copy includes that codec. Tools built with `tool.from_contract` or `tool.from_json_schema` hold no codec and copy only schema data. The output codec of `with_output` is not copied to the owner or the worker: only its schema enters the call they receive. The codec itself stays in the `Request`, the `Prepared` and the `Stream`, whose decode functions hold it, and `run` and `next` decode the answer in the calling process. Sending a `Request`, a `Prepared` or a `Stream` to another process therefore copies the codec: a 2,899-word output codec raised a `Request` from 32 to 3,303 words, a `Prepared` from 234 to 3,315 and a `Stream` to 3,103, and left the call the owner receives at 147.

Measured on json_blueprint 2.1.1 with `erts_debug:flat_size`, ten `tool.new` tools of 783 words each (7,830 words for the list) cost about 39,900 words per call, 5.1 times the list: 23,900 words into the owner and 15,900 into the worker. With no tools the same call copies about 700 words. Per tool, that is about 31 KB per call for a 6 KB tool.

- Keep each `tool.new` codec small: a generated codec for a fixed shape, with child codecs built inside their fields instead of bound with `let` and captured. One `let`-bound child captured by all four fields of a record raised a `Tool` from 781 to 3,253 words; a contract-only tool of the same shape is 383 words.
- Check a tool with `erts_debug:flat_size` of the `Tool` and multiply by five for the per-call copy. As a starting bound, keep one tool at or below 1,000 words (8 KB, about 40 KB per call), and bound it in a test as the guide shows.
- When a tool's input is known only at run time, or you already hold its JSON Schema, declare it with `tool.from_json_schema` or `tool.from_contract` and decode arguments in your own code.
- Do not send a built codec, a `Tool`, a `Request`, a `Prepared` or a `Stream` to other processes per operation; build them where they are used. Prepare and run a call in the process that uses the answer.

## Examples and references

The [public consumer examples](examples/consumer/README.md) are compiled offline programs covering structured output, tool rounds, streaming, retry advice, classification, transcription, client ownership, testing, and observation. The [design overview](docs/design/design-layer.pdf) describes behavior and ownership. [Benchmark notes](docs/BENCHMARKS.md) retain a dated local HTTP measurement and its limits; they make no provider-latency claim.

For local validation, see [AGENTS.md](AGENTS.md). Provider recording is opt-in and contacts external services.
