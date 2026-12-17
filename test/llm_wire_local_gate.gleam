//// Independent nghttpd consumer; only public LLM Wire and HTTP Gun imports.

import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import http_gun
import http_gun/config as http_config
import http_test_helpers
import llm_wire
import llm_wire/limit
import llm_wire/message
import llm_wire/provider
import simplifile

@external(erlang, "llm_wire_measure_ffi", "now")
fn now() -> Int

@external(erlang, "llm_wire_measure_ffi", "sample")
fn sample() -> #(Int, Int, Int, Int, Int, Int)

/// The bounded soak: 200 rounds of 100 simultaneous calls and one cancelled
/// long stream, 20,200 requests in all. `dev/local-http.py` counts them.
const soak_rounds = 200

const soak_callers = 100

type Sample =
  #(Int, Int, Int, Int, Int, Int)

type Sampling {
  Finish(process.Subject(Sample))
}

fn peak(a: Sample, b: Sample) -> Sample {
  #(
    int.max(a.0, b.0),
    int.max(a.1, b.1),
    int.max(a.2, b.2),
    int.max(a.3, b.3),
    int.max(a.4, b.4),
    int.max(a.5, b.5),
  )
}

fn sampling(control: process.Subject(Sampling), maximum: Sample) -> Nil {
  let maximum = peak(maximum, sample())
  case process.receive(control, 10) {
    Ok(Finish(reply)) -> process.send(reply, maximum)
    Error(Nil) -> sampling(control, maximum)
  }
}

type Reply {
  Reply(text: String, done: Bool)
}

/// A minimal custom adapter for the local files: `text` events carry the
/// answer and `done` ends it.
fn adapter(endpoint: String, path: String) -> provider.Adapter {
  provider.new(
    message.Custom("local-gate"),
    endpoint,
    fn(request, _tools, _format) {
      Ok(provider.encoded(
        path,
        json.to_string(json.object([#("model", json.string(request.model))])),
      ))
    },
    fn() {
      provider.reducer(
        Reply("", False),
        fn(state, event) {
          case event.event {
            Some("text") ->
              Ok(
                #(Reply(..state, text: state.text <> event.data), [
                  message.TextDelta("0", event.data),
                ]),
              )
            Some("done") -> Ok(#(Reply(..state, done: True), []))
            _ -> Ok(#(state, []))
          }
        },
        fn(state) {
          case state.done {
            True -> Some(provider.text(state.text, None))
            False -> None
          }
        },
      )
    },
  )
}

fn prepared(endpoint: String, path: String) -> llm_wire.Prepared(String) {
  let settings =
    adapter(endpoint, path)
    |> provider.config
    |> llm_wire.with_limit(limit.TextBytesPerBlock, 4_194_304)
    |> llm_wire.with_call_timeout(duration.seconds(120))
    |> llm_wire.with_first_token_timeout(llm_wire.After(duration.seconds(60)))
    |> llm_wire.with_idle_timeout(llm_wire.After(duration.seconds(60)))
  let assert Ok(call) =
    llm_wire.prepare(
      settings,
      llm_wire.request("synthetic-model", [llm_wire.user("hello")]),
    )
  call
}

fn hello() -> Result(llm_wire.Outcome(String), llm_wire.Failure) {
  Ok(llm_wire.Answer("hello", "hello", None))
}

fn batch(
  client: http_gun.Client,
  call: llm_wire.Prepared(String),
  n: Int,
) -> Nil {
  let ready = process.new_subject()
  let done = process.new_subject()
  // Every caller is alive and blocked on a barrier before releasing any request.
  list.each(list.repeat(Nil, n), fn(_) {
    let _ =
      process.spawn(fn() {
        let go = process.new_subject()
        process.send(ready, go)
        let assert Ok(Nil) = process.receive(go, 120_000)
        let start = now()
        let outcome = llm_wire.run(client, call)
        process.send(done, #(now() - start, outcome))
      })
    Nil
  })
  let gates =
    list.map(list.repeat(Nil, n), fn(_) {
      let assert Ok(go) = process.receive(ready, 120_000)
      go
    })
  let sampler_ready = process.new_subject()
  let _ =
    process.spawn(fn() {
      let control = process.new_subject()
      process.send(sampler_ready, control)
      sampling(control, sample())
    })
  let assert Ok(control) = process.receive(sampler_ready, 1000)
  let start = now()
  list.each(gates, fn(go) { process.send(go, Nil) })
  let outcomes =
    list.map(gates, fn(_) {
      let assert Ok(outcome) = process.receive(done, 120_000)
      outcome
    })
  let elapsed = now() - start
  let finish = process.new_subject()
  process.send(control, Finish(finish))
  let assert Ok(peak) = process.receive(finish, 1000)
  let failures = list.filter(outcomes, fn(pair) { pair.1 != hello() })
  let sorted = list.map(outcomes, fn(pair) { pair.0 }) |> list.sort(int.compare)
  let percentile = fn(p) {
    sorted
    |> list.drop(int.max(0, n * p / 100 - 1))
    |> list.first
    |> result.unwrap(0)
  }
  let assert Ok(stats) = http_gun.stats(client)
  io.println(
    json.to_string(
      json.object([
        #("scenario", json.string("simultaneous")),
        #("callers", json.int(n)),
        #("failures", json.int(list.length(failures))),
        #("elapsed_us", json.int(elapsed)),
        #("p50_us", json.int(percentile(50))),
        #("p95_us", json.int(percentile(95))),
        #("max_us", json.int(percentile(100))),
        #("connections", json.int(stats.connections)),
        #("vm_memory_peak_bytes", json.int(peak.0)),
        #("process_memory_peak_bytes", json.int(peak.1)),
        #("mailbox_total_peak", json.int(peak.2)),
        #("mailbox_single_peak", json.int(peak.3)),
        #("process_count_peak", json.int(peak.4)),
        #("ports_peak", json.int(peak.5)),
      ]),
    ),
  )
  let assert [] = failures
  Nil
}

/// Runs `n` simultaneous calls and returns how many did not answer `hello`.
fn wave(
  client: http_gun.Client,
  call: llm_wire.Prepared(String),
  n: Int,
) -> Int {
  let done = process.new_subject()
  list.each(list.repeat(Nil, n), fn(_) {
    let _ =
      process.spawn(fn() { process.send(done, llm_wire.run(client, call)) })
    Nil
  })
  list.repeat(Nil, n)
  |> list.filter(fn(_) {
    let assert Ok(outcome) = process.receive(done, 120_000)
    outcome != hello()
  })
  |> list.length
}

/// Waits up to `tries` 10 ms steps for the client to hold no open body and no
/// queued request, and returns the last observation.
fn settled(client: http_gun.Client, tries: Int) -> http_gun.Stats {
  let assert Ok(stats) = http_gun.stats(client)
  case stats.open_bodies == 0 && stats.queued_requests == 0 || tries <= 0 {
    True -> stats
    False -> {
      process.sleep(10)
      settled(client, tries - 1)
    }
  }
}

/// Samples until the process and port counts are both back at or below
/// `before`'s, or `tries` polls of 10 ms have passed, and returns the last
/// sample either way.
fn vm_settled(
  before: #(Int, Int, Int, Int, Int, Int),
  tries: Int,
) -> #(Int, Int, Int, Int, Int, Int) {
  let current = sample()
  case current.4 <= before.4 && current.5 <= before.5 || tries <= 0 {
    True -> current
    False -> {
      process.sleep(10)
      vm_settled(before, tries - 1)
    }
  }
}

/// A bounded soak: `rounds` repetitions of `callers` simultaneous calls plus
/// one long stream cancelled after its first progress, on the same client
/// and connection. Every call must answer, and after the soak the client
/// holds no body or queued request and the VM is back to its process and
/// port counts from before the soak. Memory is reported, not asserted.
fn soak(
  client: http_gun.Client,
  small: llm_wire.Prepared(String),
  long: llm_wire.Prepared(String),
  rounds: Int,
  callers: Int,
) -> Nil {
  let before = sample()
  let start = now()
  let failures =
    list.repeat(Nil, rounds)
    |> list.fold(0, fn(failures, _) {
      let assert Ok(cancelled) = llm_wire.stream(client, long)
      let assert Ok(llm_wire.Progress(_)) = llm_wire.next(cancelled)
      let failed = wave(client, small, callers)
      let assert llm_wire.Closed = llm_wire.close(cancelled)
      failures + failed
    })
  let elapsed = now() - start
  let stats = settled(client, 500)
  // Owner and worker processes exit, and their ports close,
  // asynchronously after their result.
  let after = vm_settled(before, 500)
  io.println(
    json.to_string(
      json.object([
        #("scenario", json.string("soak")),
        #("rounds", json.int(rounds)),
        #("calls", json.int(rounds * callers)),
        #("cancelled", json.int(rounds)),
        #("failures", json.int(failures)),
        #("elapsed_us", json.int(elapsed)),
        #("connections", json.int(stats.connections)),
        #("open_bodies", json.int(stats.open_bodies)),
        #("queued_requests", json.int(stats.queued_requests)),
        #("process_count_before", json.int(before.4)),
        #("process_count_after", json.int(after.4)),
        #("ports_before", json.int(before.5)),
        #("ports_after", json.int(after.5)),
        #("vm_memory_before_bytes", json.int(before.0)),
        #("vm_memory_after_bytes", json.int(after.0)),
      ]),
    ),
  )
  let assert 0 = failures
  let assert 1 = stats.connections
  let assert 0 = stats.open_bodies
  let assert 0 = stats.queued_requests
  let assert True = after.4 <= before.4
  let assert True = after.5 <= before.5
  Nil
}

pub fn main() -> Nil {
  let assert Ok(port) = simplifile.read("build/http-gun-local-port")
  let endpoint = "https://127.0.0.1:" <> string.trim(port)
  let policy =
    http_test_helpers.loopback_config()
    |> http_config.with_protocol(http_config.RequireHttp2)
    |> http_config.with_trust(http_config.CustomCa(
      "test/fixtures/llm-wire-test-ca.crt",
    ))
    |> http_config.with_max_connections(1)
    |> http_config.with_max_connections_per_origin(1)
    |> http_config.with_max_open_bodies(2048)
    |> http_config.with_max_queued_requests(2048)
    // The fixture advertises 8 streams and one remains occupied. A burst
    // of 1000 therefore needs 143 admission waves. At a 40 ms loopback ACK
    // cadence it cannot fit the ordinary 5 s pool timeout. Give this load
    // fixture an explicit bounded queue budget; production defaults and
    // timeout tests remain unchanged.
    |> http_config.with_pool_timeout(duration.seconds(30))
  let assert Ok(client) = http_gun.start(policy)
  let small = prepared(endpoint, "/small.sse")
  let long = prepared(endpoint, "/long.sse")
  let assert Ok(llm_wire.Answer(text: "hello", ..)) =
    llm_wire.run(client, small)
  let assert Ok(slow) = llm_wire.stream(client, long)
  let assert Ok(llm_wire.Progress(_)) = llm_wire.next(slow)
  let assert Ok(sibling) = llm_wire.stream(client, long)
  let assert Ok(llm_wire.Progress(_)) = llm_wire.next(sibling)
  let assert llm_wire.Closed = llm_wire.close(slow)
  let assert Ok(llm_wire.Answer(text:, ..)) = llm_wire.collect(sibling)
  let assert 2_097_152 = bit_array.byte_size(bit_array.from_string(text))
  io.println(
    "{\"scenario\":\"h2_cancel_sibling\",\"healthy_text_bytes\":2097152,\"cancelled\":true}",
  )
  let assert Ok(slow) = llm_wire.stream(client, long)
  let assert Ok(llm_wire.Progress(_)) = llm_wire.next(slow)
  list.each([1, 10, 100, 1000], fn(n) { batch(client, small, n) })
  let assert llm_wire.Closed = llm_wire.close(slow)
  let assert Ok(llm_wire.Answer(text: "hello", ..)) =
    llm_wire.run(client, small)
  soak(client, small, long, soak_rounds, soak_callers)
  http_gun.stop(client)
  Nil
}
