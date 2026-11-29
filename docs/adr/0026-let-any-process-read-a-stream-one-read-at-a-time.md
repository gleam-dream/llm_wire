# Let any process read a stream, one read at a time

<a id="adr-0026"></a>

This supersedes [ADR-0007](0007-leave-stream-read-authority-open.md), which left the read authority of a `Stream` open.

## Decision

- Any process that holds a `Stream` may read it with `next`, `next_within` or `collect`. A handle can be copied or sent to another process, and every copy reads the same owner and the same FIFO.
- A stream has at most one pending read. A read that arrives while another waits returns `ConcurrentRead` at once and changes nothing; the waiting read keeps its place.
- Lifetime stays with the process that started the call. The owner monitors that creator, and the creator's exit ends the call. A reader that is not the creator and exits while it waits clears only its own read, unless the owner processes a provider terminal before it handles that reader's exit. The owner then delivers the outcome to the dead reader and stops, and other holders cannot read it.
- The public `Stream` comment said only the creating process may read. The owner never enforced that, so the comment was the error. Restricting reads to the creator would add an identity check to every read and forbid handing a stream to a worker, with no resource it would protect: the creator already owns cleanup, and the single pending read already serializes delivery.

## Evidence and limits

- `owner.handle_next` accepts a read from any process and answers a second pending read with `ConcurrentReadConflict`, which the facade reports as `ConcurrentRead`.
- `owner_concurrent_read_conflict_test` reads from a process that did not create the stream while the creator's read fails with `ConcurrentReadConflict`, and the non-creator is then released with the cancellation outcome. `a_dying_reader_that_did_not_create_the_stream_keeps_it_open_test` shows a non-creator reader's exit clearing only its read. `owner_monitors_consumer_between_reads_test` covers the creator's exit ending the call.
- This records the existing behaviour; no runtime change accompanies it.
