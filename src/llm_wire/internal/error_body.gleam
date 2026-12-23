//// Reads the provider's own error code and message from an error response
//// body. The three built-in providers nest both under `error`:
////
//// - OpenAI: `{"error": {"message", "type", "param", "code"}}`; `code` can be
////   null, and `type` names the error then.
//// - Anthropic: `{"type": "error", "error": {"type", "message"}}`.
//// - Google: `{"error": {"code": 429, "message", "status"}}`, where `status`
////   is the canonical code and `code` repeats the HTTP status.
////
//// An OpenAI-compatible server or a custom provider that uses one of these
//// envelopes is read the same way. A body without one yields no code and
//// no message.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/string

/// The body as text. A body cut inside a character keeps the ones before it.
pub fn text(body: BitArray) -> String {
  whole_characters(body, 3)
}

fn whole_characters(body: BitArray, may_drop: Int) -> String {
  let kept = bit_array.byte_size(body) - 1
  case bit_array.to_string(body), body {
    Ok(text), _ -> text
    Error(Nil), <<rest:bytes-size(kept), _>> if may_drop > 0 ->
      whole_characters(rest, may_drop - 1)
    Error(Nil), _ -> "Invalid UTF-8 error response"
  }
}

/// Whether the body is a JSON object that broke off, so that a code it may
/// have carried cannot be read.
pub fn is_cut(body: String) -> Bool {
  string.starts_with(string.trim_start(body), "{")
  && json.parse(body, decode.success(Nil)) == Error(json.UnexpectedEndOfInput)
}

/// The provider's error code and message, each `None` when the body does
/// not carry it.
pub fn read(body: String) -> #(Option(String), Option(String)) {
  case json.parse(body, decode.at(["error"], envelope())) {
    Ok(found) -> found
    Error(_) -> #(None, None)
  }
}

fn envelope() -> decode.Decoder(#(Option(String), Option(String))) {
  use status <- decode.then(optional_string("status"))
  use code <- decode.then(optional_string("code"))
  use type_ <- decode.then(optional_string("type"))
  use message <- decode.then(optional_string("message"))
  let code = case status, code, type_ {
    Some(status), _, _ -> Some(status)
    None, Some(code), _ -> Some(code)
    None, None, type_ -> type_
  }
  decode.success(#(code, message))
}

/// A string member, or `None` when it is absent, null or not a string.
fn optional_string(name: String) -> decode.Decoder(Option(String)) {
  decode.one_of(decode.at([name], decode.map(decode.string, Some)), [
    decode.success(None),
  ])
}
