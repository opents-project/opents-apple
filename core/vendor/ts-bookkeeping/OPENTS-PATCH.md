This is ts-bookkeeping from ReSpeak/tsclientlib revision
`ee3bc6f45a7137db7793ba5593a321df400d53e5`, licensed under MIT or Apache-2.0.
Dependencies use the same upstream revision as OpenTS. Upstream benchmarks
and documentation templates are omitted.

OpenTS changes the generated inbound BanList IP criterion to a string.
TS3 returns a regex or an empty field on a non-IP rule. The upstream declaration
treats it as an IP address and discards the whole response when parsing fails.

OpenTS accepts temporary server password notifications without a destination
channel password. The server can omit that field when no password was supplied.

OpenTS also retains the full signed wire value and its independent unlimited
flag for per-channel capacity. Notifications can update either field alone.
Finite channel creation explicitly clears the unlimited flag, which otherwise
keeps the TS3 server default even when a number is provided.

Cargo must use this package for both OpenTS and tsclientlib. The latter parses
the wire message and updates the channel state before exposing an event. The
override reuses the pinned upstream generation inputs. It can be removed once
the dependency provides equivalent behavior and the protocol regressions pass.
