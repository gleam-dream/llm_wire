//// The one parser of a configured endpoint address. A call type states only
//// what it needs beyond a well-formed address: `base` for an address the
//// provider's path is added to, `complete` for one that is sent as it is.

import gleam/http
import gleam/http/request.{type Request}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import llm_wire/error.{type PrepareError}

pub type Endpoint {
  Endpoint(scheme: http.Scheme, host: String, port: Int, path: String)
}

/// An address a path is added to, on any host. The caller checks the joined
/// path. Whether plaintext may reach a resolved address is decided by HTTP
/// Gun's destination policy at execution, never by matching host names here.
pub fn base(raw: String) -> Result(Endpoint, PrepareError) {
  parse(string.trim(raw))
}

/// A complete address: it has a path, and it is plaintext only on one of
/// `plaintext_hosts`.
pub fn complete(
  raw: String,
  plaintext_hosts plaintext_hosts: List(String),
) -> Result(Request(String), PrepareError) {
  let address = string.trim(raw)
  use _ <- result.try(parse(address))
  use request <- result.try(
    request.to(address)
    |> result.replace_error(invalid("the endpoint is not a valid URL")),
  )
  use Nil <- result.try(case request.path {
    "" -> Error(invalid("the endpoint needs a path"))
    _ -> Ok(Nil)
  })
  case
    request.scheme == http.Https || list.contains(plaintext_hosts, request.host)
  {
    True -> Ok(request)
    False -> Error(invalid("the endpoint must use https:// on this host"))
  }
}

fn parse(address: String) -> Result(Endpoint, PrepareError) {
  let unknown_scheme =
    invalid("the endpoint must start with http:// or https://")
  use #(scheme, after_scheme) <- result.try(
    string.split_once(address, "://") |> result.replace_error(unknown_scheme),
  )
  use #(scheme, default_port) <- result.try(case string.lowercase(scheme) {
    "https" -> Ok(#(http.Https, 443))
    "http" -> Ok(#(http.Http, 80))
    _ -> Error(unknown_scheme)
  })
  let #(authority, path) = case string.split_once(after_scheme, "/") {
    Ok(#(authority, path)) -> #(authority, "/" <> path)
    Error(Nil) -> #(after_scheme, "")
  }
  use Nil <- result.try(
    case
      string.contains(authority, "@")
      || string.contains(path, "?")
      || string.contains(path, "#")
    {
      True -> Error(invalid("the endpoint authority or path is invalid"))
      False -> Ok(Nil)
    },
  )
  use #(host, port) <- result.try(split_authority(authority))
  use port <- result.try(case port {
    None | Some("") -> Ok(default_port)
    Some(text) ->
      case int.parse(text) {
        Ok(port) if port >= 1 && port <= 65_535 -> Ok(port)
        _ -> Error(invalid("the endpoint port is invalid"))
      }
  })
  case
    host == ""
    || list.any(["/", " ", "\r", "\n"], fn(char) { string.contains(host, char) })
  {
    True -> Error(invalid("the endpoint host is invalid"))
    False -> Ok(Endpoint(scheme:, host:, port:, path:))
  }
}

/// Splits `host`, `host:port`, `[v6]` and `[v6]:port`.
fn split_authority(
  authority: String,
) -> Result(#(String, Option(String)), PrepareError) {
  let malformed = invalid("the endpoint authority is invalid")
  case authority {
    "[" <> rest ->
      case string.split_once(rest, "]") {
        Ok(#(host, "")) -> Ok(#(host, None))
        Ok(#(host, ":" <> port)) -> Ok(#(host, Some(port)))
        _ -> Error(malformed)
      }
    _ ->
      case string.split_once(authority, ":") {
        Ok(#(host, port)) -> Ok(#(host, Some(port)))
        Error(Nil) -> Ok(#(authority, None))
      }
  }
}

fn invalid(reason: String) -> PrepareError {
  error.InvalidSetting(error.Endpoint, reason)
}
