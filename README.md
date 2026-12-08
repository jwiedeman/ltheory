# PR #514 conflict resolution against main @ a806b3913

Resolved files referenced from https://github.com/Limit-Theory-Redux/ltheory/pull/514

- `resolved/shape_cache.rs` -> `engine/lib/phx/src/physics/shape_cache.rs`
  302 lines, sha256 e93ac89a77194671fa5d0e0f9947b0993a21d52601bcef34a3dd26a1acd7e547
- `resolved/ShipGenerator.lua` -> `script/Modules/Constructs/Managers/Generators/ShipGenerator.lua`
  sha256 5ce49401a7d1f948a45b6721cdaf37dc846b42bd79dba4198a127d5196e4bdd1
- `resolved/obvious-resolution-vs-correct.diff` - what the naive resolution loses

Verified: `cargo check -p phx --all-targets` exit 0; `cargo test -p phx shape_cache` 4/4;
the carried-over test fails under the naive arm order and passes under this resolution.

Supersedes the earlier revision (shape_cache.rs sha256 df3af60a..., 292 lines), whose
carried-over test asserted piece count and could NOT distinguish the two paths.
