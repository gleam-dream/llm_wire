# Count cached tokens as input

<a id="adr-0028"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

Providers disagree on what an input-token count means. OpenAI and Google count every input token and report the cached ones as a part of it; Anthropic counts only uncached input and reports cache reads and cache writes beside it. `Usage` passed each provider's count through and dropped the cache counts, so an Anthropic call with prompt caching reported far fewer input tokens than it processed, and no caller could see what caching saved.

> Amended by [ADR 0035](0035-let-a-step-state-what-its-event-showed.md): a usage report with a negative count is ignored for a custom adapter too.

## Decision

- `input_tokens` counts every input token the provider processed, cached ones included, on every built-in provider. The Anthropic adapter adds its cache reads and cache writes to the input it reports, and its `total_tokens` is input plus output. OpenAI and Google keep their own total: Google's `totalTokenCount` also counts tool-use prompt tokens, so there it can exceed input plus output.
- `Usage` gains `cache_read_tokens` and `cache_write_tokens`, each `Option(Int)`: parts of the input a provider may report, as `thought_tokens` is a part of the output. A usage report with any negative count, input, output, total, thought or cache, is ignored on every built-in provider, as Google already ignored one; the previous report, if any, stands. An unreported part stays `None`. OpenAI and Google report reads only, so their writes are always `None`.
- Rejected: input as uncached only, which changes OpenAI and Google instead and makes a request's size a sum; and raw per-provider counts, which leave every caller to do provider-specific arithmetic.

## Consequences

- Breaking: `Usage` has two more fields, and an Anthropic call with caching reports a larger input than before. A caller that budgets by input tokens now counts cached input.
- Input no longer tracks cost on Anthropic, where a cached read costs about a tenth of an uncached token; a caller pricing a call reads the cache parts.
- Fabric adopts the same meaning in its own ADR.
