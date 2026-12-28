//// Text from outside, made safe for one line of a log.

import gleam/list
import gleam/string

/// The text with every line break and other control character as a space.
pub fn from(text: String) -> String {
  string.to_utf_codepoints(text)
  |> list.map(fn(character) {
    case string.utf_codepoint_to_int(character) {
      code if code < 0x20 || code >= 0x7f && code < 0xa0 -> " "
      0x2028 | 0x2029 -> " "
      _ -> string.from_utf_codepoints([character])
    }
  })
  |> string.concat
}
