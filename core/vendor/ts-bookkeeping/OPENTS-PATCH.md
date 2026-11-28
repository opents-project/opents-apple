This is ts-bookkeeping from ReSpeak/tsclientlib revision
`ee3bc6f45a7137db7793ba5593a321df400d53e5`, licensed under MIT or Apache-2.0.
Dependencies use the same upstream revision as OpenTS. Upstream benchmarks
and documentation templates are omitted.

OpenTS changes only the generated inbound BanList IP criterion to a string.
TS3 returns a regex or an empty field on a non-IP rule. The upstream declaration
treats it as an IP address and discards the whole response when parsing fails.

Cargo must use this package for both OpenTS and tsclientlib: tsclientlib parses
the wire message before exposing it as an event. An OpenTS-only conversion
would run after the upstream parser had already dropped the message. The
override is limited to this crate and reuses the pinned upstream generation
inputs. It can be removed once the pinned dependency provides equivalent
BanList parsing and the moderation regression passes.
