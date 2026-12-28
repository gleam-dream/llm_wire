# Report MaybeSent only after a provider-hosted tool started

<a id="adr-0030"></a>

> Amended by [ADR 0035](0035-let-a-step-state-what-its-event-showed.md): every failure after a recognised hosted tool started is `MaybeSent`, also one that LLM Wire raises after the provider finished, such as an answer that does not decode. Which tools are recognised is unchanged.

## Decision

- A failure the provider reports in the stream has `sent: MaybeSent` only when a provider-hosted tool had started before it: Anthropic `server_tool_use`, or an OpenAI output item of a hosted tool (`web_search_call`, `file_search_call`, `code_interpreter_call`, `image_generation_call` or `mcp_call`). The provider runs such a tool itself, so its effect may already have happened. Any other provider-reported failure is `Completed`.
- Application function calls never make a failure `MaybeSent`. The application runs them, and only after a successful call, so a failure after one leaves nothing of the application's done.
- Every failure path of a wire agrees. OpenAI's error event, `response.failed`, and a `response.completed` or `response.incomplete` whose status or reason ends the call in failure all read the same hosted-tool observation.
- The Gemini reducer recognises no provider-hosted tool, so a Gemini failure the provider reports is always `Completed`. Code execution and grounding parts are kept for replay but not interpreted.
- HTTP failures keep the transport's classification, and timer and limit failures the owner raises keep `RequestMayHaveReachedProvider`.
- An earlier unreleased revision also made a failure `MaybeSent` after OpenAI or Gemini application function calls. That reading treated work the application had not yet started as a possible effect, and it disagreed between OpenAI's failure paths; it was rejected.

## Evidence and limits

- `test/llm_wire_hosted_effect_failure_test.gleam` runs each wire's failure events through the public facade: after an application tool call every one is `Completed`; after an Anthropic server tool or an OpenAI `web_search_call` it is `MaybeSent`.
- `test/llm_wire_owner_test.gleam` pins which failure decides the internal classification after a hosted tool started.
- The hosted item list follows OpenAI's Responses item types for tools OpenAI runs. Computer use and local shell items are run by the application and are not in it. A hosted item type OpenAI adds later is skipped as unknown and does not make a failure `MaybeSent` until it is added here.
