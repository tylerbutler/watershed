//// A stable, replicated mapping from the string id of a client to an integer.
//// The membership roster and the sequencing metadata use that integer.
////
//// The runtime stamps `author` and `self` on sequenced operations. It also
//// maps membership changes to integer ids for channel kernels. Each replica
//// must derive the same integer for a client.
////
//// The hash matches exact BEAM arithmetic on both targets. Older JavaScript
//// clients can derive a different hash. Upgrade all consumers of a document
//// together. Mixed old and new clients do not have compatible hash identities.
//// The sequenced OT kernels derive transform side from sequence order.

import gleam/int
import gleam/list
import gleam/string

/// Derive the integer id of a client. If the string has a numeric suffix after
/// the last `_`, use that suffix. Fluid client ids have the form
/// `<prefix>_<n>`. If there is no such suffix, use a stable hash of the whole
/// string.
///
/// The hash folds Unicode code points without normalization. It returns an
/// integer from 0 to 2_147_483_646. A parsed numeric suffix is not restricted
/// to that range. Numeric strings without an underscore also use the parsed
/// value.
pub fn to_int(client_id: String) -> Int {
  case string.split(client_id, "_") |> list.last {
    Ok(raw) ->
      case int.parse(raw) {
        Ok(parsed) -> parsed
        Error(_) -> stable_hash(client_id)
      }
    Error(_) -> stable_hash(client_id)
  }
}

fn stable_hash(client_id: String) -> Int {
  string.to_utf_codepoints(client_id)
  |> list.fold(216_613_626, fn(acc, codepoint) {
    let low = acc % 65_536
    let high = { acc / 65_536 * 16_777_619 } % 2_147_483_647
    // Reduce the high limb first to keep each intermediate below 2^48.
    {
      high * 65_536 + low * 16_777_619 + string.utf_codepoint_to_int(codepoint)
    }
    % 2_147_483_647
  })
}
