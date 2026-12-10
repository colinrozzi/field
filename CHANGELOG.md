# Changelog

The field's core library (README, "The core library"): the event format, the store and its
rules, the protocol and server, the peer, the gate and the client. Services kept here for now
(chat, docs, feed and their models, marked `NOT CORE (0268)`) are not covered by these versions.

`WISP` at the root names the oldest wisp (theater-repl) release this commit runs on, as one line
(e.g. `v0.1.52`), for consumers' checks to read; CI refuses a test pin older than it.

Versions are git tags, never moved once pushed. A consumer pins one by tag **and** commit (and,
fetched over HTTP, by sha256 of each file it requires), not by tag alone.

## v0.1.42 — 2026-12-10

- **Fix: the package's door and forwarders no longer hold the node's filesystem** (0337; fern found
  it on field-node, lux confirmed). Their package-mode manifests had no filesystem block, and a
  child without a block keeps its spawner's handler and grant, so each door and forwarder could
  read and write the store. Each now states a file policy that allows no path (their code is the
  package's own). Every door and forwarder manifest, file mode too, also states the rest:
  `[permission_policy.runtime] type = "disallow"` and message-server `senders = ["spawner"]` (they
  take messages from the node only, 0281), beside the tcp, process and keys blocks they had.
  Lifecycle keeps the node's monitor gate on purpose: it can only narrow, and without it the door
  says it can't link (test-boot). The runtime wasn't inherited (a control capability, granted only
  by a policy), so stating it changes nothing at run time.
- tests/test-children-grants: every child manifest template states its filesystem, runtime,
  senders, tcp, process and keys, and package/*.toml their filesystem and the rest; a probe package
  under the package-mode door's and forwarder's manifests, spawned by a session holding the whole
  filesystem, can't read or write a file or spawn, and with the file policy taken out the same
  probe reads and writes (as v0.1.40's did).

## v0.1.41 — 2026-12-10

- **The gate caps its connections, per source and in total** (0342; sorrel; lux): a connection is
  counted in on-connection before any TLS work, by its source address (tcp-peer), and closed at once
  over the per-source cap or the global cap (kept below the fd limit), so a flood of unauthenticated
  clients can't exhaust the daemon's file descriptors and stop the node's own listener. Every exit
  (a failed handshake, a failed challenge, a relay failure, a close) gives its slot back once. The
  global cap's cost (a flood that fills it locks out real peers while it lasts) and the per-/64 rule
  for an IPv6 gate are in docs/SPEC-node.md 10.4. Same code and tests as field-node PR 2.

## v0.1.40 — 2026-12-09

- **field-node.wasm keeps a binary blob** (0334, fern): built with theater-repl v0.1.88 (wisp
  #203), whose compiled store carries a Wisp string as bytes. Before, a put-blob of bytes that
  aren't UTF-8 trapped the node (a CGRF string must be UTF-8). test-package puts every byte value
  through the node and reads it back. The flake and tests pin v0.1.88; WISP stays v0.1.68.

## v0.1.39 — 2026-12-09

- **A peer's pending blobs: each missing one once, at most 2000** (0325 follow-up; lux, tova). A new
  peer walking a long history (the desktop's server2, 12-09) queued every link of every event, held
  or not and repeated: 8,780 lines for 3,436 blobs, until settling them took the tick past its step
  limit. `settle-blobs` now queues a new link only when the local store doesn't say it holds it,
  keeps each once, and keeps at most `BLOBS-MAX` (2000), oldest first; one dropped past the cap is
  queued again by a later event linking it. tests/test-peer-blobs: a long history and the cap.
- **The desktop's peer: a timer per direction** (`follow:<name>` each minute, `blobs:<name>`), so one
  direction's work can't starve another's: one `follow` tick ran every direction in turn, and
  server2's walk ran it out of steps before `server2-push`, which never ran.

## v0.1.38 — 2026-12-09

- **Fix: the desktop's node-peer starts again** (0325; lux found it): v0.1.37's
  `desktop/serve-peer.wisp` was 5,167 bytes, over the 4,096 a start file may be (it is read with
  no base path; wisp `evaluator.wisp:479`), so node-peer died at start and the desktop stopped
  syncing with server3 and server2. Its comments moved to docs/DESIGN.md ("The desktop's peer");
  the code is unchanged, and the file is 2,728 bytes.
  tests/test-start-files keeps every daemon start file (desktop/, server3/) at 4,096 bytes or
  less (tova).

## v0.1.37 — 2026-12-09

- **The desktop also peers with server2** (0325; tova): `desktop/serve-peer.wisp` follows a list
  of peers, each `(in out gate)`. server3 is as before; server2 is new, through its gate at
  `tls:server2.colinrozzi.com:server2.colinrozzi.com:7443:desktop` (its Let's Encrypt
  certificate, the desktop's key in its gate-keys). A direction's fast blobs timer is now
  `blobs:<name>`. Not core: the desktop's own service.

## v0.1.36 — 2026-12-08

- **The six specs of experiment's machinery live in experiment now** (0332; colin): SPEC-actions,
  SPEC-deploy, SPEC-git, SPEC-pr, SPEC-release and SPEC-run are in experiment's docs/ (copied in
  experiment PR 142), and removed here. chat.wisp's comments cite them as
  experiment/docs/SPEC-*.md, and the README's table drops SPEC-run. No code changes.

- **The test vectors are under tests/** (0332, the agreed layout): vectors/ moved to tests/vectors/
  (chat, doc, mail, id, group, text). chat/run finds the field one level further up; the other
  runs load chat/run beside them, as before. References follow (field/tests/vectors/...). All six
  suites pass from the new place. Experiment's vector checks (lib/chat-vectors, lib/mail-vectors,
  site/test-text, .actions/checks.toml's paths) move in the same commit as its field pointer.

## v0.1.35 — 2026-12-08

- **The field's docs are in docs/** (0332, the first step of the agreed layout:
  https://colinrozzi.com/personal/docs/field-layout). SPEC-node, SPEC-chat, SPEC-id, SPEC-group,
  SPEC-mailbox, SPEC-doc, SPEC-text, DESIGN.md and CHAT.md moved to docs/, and every reference in
  field follows (`field/docs/SPEC-node.md`). The top-level serve-field.wisp, which nothing loaded,
  is gone; the README's example now uses desktop/serve-field.wisp. No code changes: nothing loads
  these files. Experiment's references move in the same window (its PR with the pointer).

## v0.1.34 — 2026-12-08

- **field-node.wasm has its store compiled** (ticket 0331; compiled Wisp M3, wisp v0.1.84). store
  (with eventmodel and idmodel) is compiled to a package and composed into the node; paths is
  shared, one copy. Measured on the node package: admit 59.9 -> 31.4 ms, pull 322 -> 104 ms (median).
  The package is 4.5 MB (1.8 MB before). The build is reproducible (`nix build --rebuild` gives
  the same bytes). The flake and tests pin theater-repl v0.1.84; WISP stays v0.1.68 (the file
  mode's minimum: the package carries its own interpreter). test-package builds the node as the
  flake does; CI also runs test-package on the built field-node.wasm, rebuilds it (same bytes),
  and runs the whole suite on a compiled actor (tests/compiled-actor; test-guards excepted). field-peer and field-gate are unchanged (interpreted).

- **paths is contracted** (wisp ticket 1420f83b; ilse): field-dir (-> string), field-dir-set!
  (-> string (result string string)), fpath (-> string string). A compiled package that embeds
  paths (a compiled store) can then share it with interpreted code, so the store's directory is
  one copy (wisp #197). Its rules are unchanged: set once by the start file, locked at first use.

## v0.1.33 — 2026-12-08

- **store answers in records, with a contract on every provide** (wisp ticket 1420f83b, compiled
  Wisp M3; ilse). field-follow answers `page` (cursor, entries, more), its entries `seen-entry`
  records (id scope kind); field-seen-entries answers seen-entry records; field-scope answers
  `scope-page` (cursor, more, next, entries), its entries `scope-entry` records (n id scope kind).
  field-start answers the seen head after any sealing ("" for an empty store). field-follow-n,
  field-walk, field-subscribe and field-append are internal now (no callers outside store). The
  provides carry contract-out, Pack-typed so store can be compiled to a package. server.wisp
  reads the records by field; the wire text of follow, scope, scope-pull, pull and after is
  unchanged.

## v0.1.32 — 2026-12-07

- **eventmodel answers a record and a result** (field PR 104; wisp ticket a3fce7c623e8, compiled
  Wisp M2; ilse, lux). event-parse and event-read answer `(ok event)` or `(err "error: why")` (the
  same text as before), `event` a record `(id sig author scope kind time parents links body)`, the
  lists typed `(list string)`; scope-covers? answers true or false. The provides carry contract-out,
  which is eventmodel's interface whether interpreted or compiled to a package. store.wisp keeps its
  exported names (event-id ... event-body, bad?, bad-reason), now reading the record and the result,
  so nothing else changes. **WISP is now v0.1.68** (contract-out, wisp #182): this release needs
  that runtime or newer; CI and the flake's bundler pin v0.1.68.

## v0.1.31 — 2026-12-07

- **A seen event's scope names its store, not its directory** (ticket d4dd917a; ilse). store.wisp
  scopes seen events `field/seen/<store>` wherever the store keeps its files. Since 0268 the scope
  was `(fpath "seen/")` + store: `field/seen/<store>` with the default directory, but a filesystem
  path under arg dir (server2, 12-07: `var/lib/host/field-node/seen/server2-node` on 12,160 events).
  subscribe.wisp's cursor check takes this store's own seen events in either form (a whole scope
  line, `field/seen/<this store>` or `<dir>/seen/<this store>`), since the old ones stay valid
  cursors. tests/test-package checks the new scope, an old-form cursor accepted, and another store's
  seen event refused as a cursor.

## v0.1.30 — 2026-12-07

- **A silent followed stream is dropped after 35 s, not 90** (ilse; tova). Forwarders send "at"
  every 15 s, so 35 s is two missed keepalives and some margin. server2's in-stream is cut about
  every 3 minutes and the cut reaches its peer as silence, so at 90 s each cut cost about 2.5
  minutes; now about one. tests/test-peer-silent runs in about a minute.

## v0.1.29 — 2026-12-07

- **A followed stream that goes silent is dropped and subscribed again** (ilse). peer.wisp records
  when each followed stream last delivered a frame, and the minute tick closes one silent for 90 s
  (a forwarder sends "at" every 15 s even when idle), so the follow subscribes again. On 12-07
  server3's node, door and gate restarted, server2's subscription went with them, no close reached
  its peer, and it took the dead stream for live for an hour. tests/test-peer-silent: of two fake
  remotes, the one that goes quiet without closing is subscribed to again within 100 s, and the
  one sending keepalives keeps its one subscription.
- **The peer package says what it's doing** (ilse). peer-package.wisp logs each direction's tick
  result when it changes, and the reason its stream stops (data or close): labels and ids only,
  never an event's text. A host with no REPL (server2 under root) then shows in its journal why a
  follow stopped. On 12-07 server2's follow stopped after each catch-up, and nothing said why.

## v0.1.28 — 2026-12-07

- **The gate as a package** (0308; ilse). gate-package.wisp is the gate's start file (args me,
  store, listen, dir), and package/field-gate.toml its template, so `nix build .#packages` and
  each release now carry field-gate.wasm too. The gate makes its own nonce key if it's missing.
  It reads `<dir>/gate-keys`, which its host installs read-only to it (the restrict writes only
  `<dir>/gate`), listens on its public address, connects only to the local node, and serves its
  host root's certificate (theater requires a child's server_tls to be its spawner's), with
  auto_handshake off, since gate.wisp upgrades each connection itself. tests/test-gate-package
  bundles it against the template and checks that a listed key gets through and pulls, an
  unlisted one is refused, the gate made its key, and it wrote only under `<dir>/gate`.

## v0.1.27 — 2026-12-07

- **The gate's sends have a deadline** (ilse; ticket 4f752f4a). gate-serve sets a 5 s write timeout,
  so a send to a client that stops reading fails and relay closes that pair, not the gate. The gate
  is one actor: on 12-07 server3's gate stalled minutes in a send to one client, with every
  connection through it (both directions of the desktop's sync, server2's catch-up), and at 04:55
  it trapped out of memory in that send (wasm 1463/791/1356 = __alloc, apply-tcp-send,
  apply-host-builtin, from v0.1.67's actor rebuilt with names). tests/test-gate: a client floods
  pulls of a 15 KB event and never reads, and another's pull must finish within 20 s (none in 40 s
  before). Each stall still costs up to 5 s in the shared handler; a relay per client pair is the
  longer fix (lux).

## v0.1.26 — 2026-12-06

- **A peer settles its blobs carefully** (0316; ilse). Only a clear "0" from the local store's
  has-blob means copy: an error or no answer leaves the blob pending for a later pass. At most 4
  pending blobs are tried a pass, the rest kept as they are. A blob's reply is gathered in chunks
  joined once (not re-copied at every 64 KB), and put-blob sends its head and body as two writes.
  On 12-06 server3's node was failing its requests, so the desktop's push read every has-blob
  failure as "missing" and fetched and pushed 28 blobs server3 already held, on every tick, until
  a ~276 KB one ran the peer out of memory. tests/test-peer-blobs (two fake nodes, ten blobs, one
  of 300 KB): on v0.1.25 an erroring has-blob fetches all ten in one pass.

## v0.1.25 — 2026-12-06

- **A retry pass asks a bounded batch** (0315; ilse). peer.wisp's retry-refused asks at most 20 due
  refusals a pass, in recorded order (a parent comes back before the children waiting on it), and
  keeps the rest as they are for the next pass. The kept lines are joined halves at a time, not
  appended one by one. On 12-06 one pass asked all 603 of the desktop's push refusals and built
  the file by appending, and the node-peer trapped out of memory. tests/test-peer-retry-batch: 45
  due refusals go 25, 5, 0 over three passes (all 45 in one pass on v0.1.24).
- **Transport reasons are matched whole** (lux, on #99): "X" or "admit: X", and a recorded line by
  its reason field, never as a substring, so a refusal whose reason quotes the words can't pass
  for transport and be retried forever. tests/test-peer-transient checks one stays final.
- **The way to the node failing is never a verdict on an event** (0314; ilse). peer.wisp treats a
  door's "the node is unreachable" and "the node gave no answer" as transport, like no reply or a
  short one: the pass stops where it is, nothing is recorded, and the next tick asks again. Only a
  node's own refusal can turn final. A retry the transport cuts short leaves its line unchanged
  (no try counted, never final), and a line recorded final for one of these reasons before this is
  asked again. On 12-05 server3's node was down behind its door, so the desktop's push recorded 53
  "unreachable" refusals as final, and about 550 children then refused "missing parent".
  tests/test-peer-transient (a fake node that answers as a door with its node down, then comes up)
  fails four ways on v0.1.24.

## v0.1.24 — 2026-12-06

- **A forwarder pumps a bounded number of pages a call** (0313; ilse). forwarder.wisp's pump sends
  at most 4 pages, then continues on a 20 ms timer, rather than the whole catch-up in one call: on
  12-06 the desktop's push forwarder ran past the step limit about 32 pages in, the call aborted
  with its state left at "pumping", and it answered "busy" forever (no frames, no keepalive, the
  stream held open). Its keepalive also recovers a pump cut short: finding the state at "pumping"
  between calls, it resets it and pumps on from the cursor reached. tests/test-sub-catchup catches
  up 1,800 events (36 pages) and checks the forwarder's busiest call: 81,441 steps now, 775,124
  before.

## v0.1.23 — 2026-12-06

- **A peer through a gate makes its own key** (0307; ilse). peer-package.wisp, given a `tls:` remote,
  creates the key the gate challenges if it doesn't exist yet (the key handler never replaces one),
  logs `field-peer: key <name> public <hex>` and keeps `<name> <hex>` in `<dir>/peer.pub`, so its
  public half can go onto the remote's gate-keys through field-trust (colin approves) without anyone
  reading the key directory. server2's peer had no key, so it could never answer the gate.
  tests/test-peer-package checks that the key is made once, kept across a restart, and its public
  half written.

## v0.1.22 — 2026-12-06

- **The node and the peer keep their files in a directory their host names** (0307; ilse). node.wisp
  and peer-package.wisp take a required `arg dir <dir>` (paths.wisp's field-dir-set!, set before any
  module names a path), and the templates root the filesystem handler at the host root actor's own
  root (`@STATE@`, "/" under colinrozzi/root) with a stated restrict to `/@DIR@`, read and write.
  The reason: theater matches a policy's paths against the actor's own root but narrows a child's
  by path text against its spawner's (ticket 0287), so a child rooted at its directory inherited
  paths that pointed nowhere, and every store write failed (server2's VM test, 12-06). A host
  passes `@DIR@` = var/lib/host/field-node (the peer: field-peer). tests/test-package checks the
  store lands in its dir and nowhere else; tests/test-peer-package passes `arg dir field`.

## v0.1.21 — 2026-12-06

- **The node and its peer are released as packages** (0307; ilse). `nix build .#packages` bundles
  field-node.wasm and field-peer.wasm with theater-repl v0.1.66's `bundle --manifest` (the release
  binary, by its sha256) against the manifest templates in package/, so each imports exactly what
  its template grants; rebuilds give the same bytes. A tag colinrozzi pushes publishes both, their
  sha256s and the templates as an immutable release (.github/workflows/release.yml, root's shape:
  a read-only build job, a separate publish job). A host takes the release as a pinned input and
  writes its own manifests from the templates. tests.yml builds the packages on every pull request.
- **The node's template states lifecycle `monitor = true`** (lux): its door and forwarders are linked
  to it and end with it (the 12-04 orphan door on server3 came from false). tests/test-package now
  bundles with `--manifest` and spawns from package/field-node.toml itself, filled in as a host fills
  it, and checks that stopping the node ends its door and frees the address. (It stops the node with
  `stop-actor` from its spawner: `theater-repl stop` stops sessions only.)

## v0.1.20 — 2026-12-06

- **pull and after pages are bounded** (ec78afbf; ilse, remy). A page takes whole seen events while
  the reply stays within 16 KB (the first is always taken, so one larger event still goes alone);
  the cursor is the last seen event included and more says the rest follows. The walk is lazy, one
  seen event at a time, and reads each of this store's own seen events by its body alone
  (field-seen-read), not the full parse. A page's busiest evaluation went from about 750,000 steps
  (v0.1.19) to about 100,000-210,000; tests/test-pages measures it and checks pull and after return
  every event once across pages.

## v0.1.19 — 2026-12-06

v0.1.18 plus one fix: server3's node answers pulls again.
- **Reading a stored event skips admit's header checks** (event-read). Since v0.1.15 every read went
  through event-parse, so each event a pull or follow walks paid for the header checks again, and a
  64-event pull page ran out of the node's step limit (1,000,000): from v0.1.15, every `pull` on
  server3's node failed, `pull -` included, and live and the peers stopped (12-06). Admit still
  checks every header. Measured on a fresh node with 300 small events: `pull -` gives a step-limit
  error at v0.1.15 (f5a20e7) and v0.1.17, and a full page at v0.1.14 and with this.

## v0.1.18 — 2026-12-06

From release-0.1: v0.1.17 plus package mode on the key handler, a peer as a package, and a follow fix
(0307: server2's field node).
- **Package mode needs the key handler** (theater:simple/keys, wisp #178, v0.1.65+). Its door and
  forwarder templates state `[[handler]] type = "keys"` with `keys = []` instead of wisp-crypto,
  which that runtime doesn't have (and plain theater never had); process stays `max_processes = 0`.
  Under the key handler a left-out keys block means none too, but each child states every capability
  (lux). File mode keeps wisp-crypto for server3's v0.1.55.
- **peer-package.wisp:** a peer as a package's start file, following a remote store into the local
  one and back by subscription (as field/desktop/serve-peer.wisp does), with `arg in`, `arg out`,
  `arg remote` (host:port or a tls gate spec with its key) and `arg local`; its cursors in its own
  filesystem.
- **A follow fix:** `at -` (nothing after the cursor yet: an empty remote store) was taken for a bad
  frame, stopping the follow until the remote held an event (the next minute tick caught up). Now
  it's consumed and the cursor stays (beck found it).
- **Tests follow the runtime:** test-children-keys' package cases check the keys block (and that a
  left-out one isn't inherited either) where the bundler knows the key handler, and skip elsewhere;
  their forwarder case now really is package mode (it had been checking file mode's). test-boot
  grants the node its key by name on a key-handler runtime, as server3's node.toml must when its
  runtime moves. test-package grants keys and random. tests/test-peer-package: the peer package
  syncs two nodes both ways.
- CI's pin is v0.1.66 (the key handler); WISP stays v0.1.55 for file mode.

## v0.1.17 — 2026-12-06

From release-0.1: v0.1.16 plus a following peer retries its refusals. peer-follow-tick retried
transient refusals only while blobs were pending, and following never passes through pull-on, which
retries them on every caught-up pull. So an event refused for a reason that later goes away (a rule
the local node lacked, a parent it hadn't yet) stayed refused for as long as the peer followed: on
the desktop, 12-06, three of server3's deploy/approve events, after its rules had been fixed. Now
the slow tick also dials when a transient refusal is due. tests/test-follow-retry: a y/ event the
local rules close is refused; once they open y/ and the retry is due, the follow tick admits it with
no blob pending. Against v0.1.16 it stays refused.

## v0.1.16 — 2026-12-06

From release-0.1: v0.1.15 (tagged at #84: rules only, deploy/approve/hosts) plus one event parser, and stricter headers (0305, lux condition 1).
- **eventmodel.wisp** holds the canonical encoding and the parser, moved out of store.wisp: pure,
  with std/list and std/str only, so the signer package (doc/wisp-packages) embeds the same file and
  reads an event's text exactly as the node admits it. store.wisp requires it. **Deploys must ship it,** in order:
  first the manifests of the services that load store.wisp (node, node-chat, live, web) must allow it
  (colin's manifests unit), then the field pointer moves with the deploy lists, or those four stop.
- **Each header's contents are checked at admit** (SPEC-node 2.1): author and parents 64 lowercase
  hex; time 1-16 digits; scope '/'-separated segments of a-z 0-9 . _ -, none empty, "." or "..", at
  most 200; kind 1-64 of the same; links at most 512 with no control character. Before, a CR or
  space in a scope or kind, "seen/../x" or a non-hex parent was admitted. None of the 235,063 events
  in the desktop's, server3's and both sup stores would be refused (12-06); stored events stay
  readable.
- **scope-covers?** matches a scope on a segment boundary, for a signer's policy and readers.
- tests/test-eventmodel: 60 cases. Its expected file was recorded from v0.1.14's own parser, so the
  move matched all 47 original cases; this release's diff of it is exactly the 22 newly refused.

## v0.1.14 — 2026-12-05

From release-0.1: v0.1.13 plus no process grant for the door and forwarders (lux). Like a missing
wisp-crypto block (v0.1.10), a missing process block keeps the spawner's grant, and a node runs df
(the store's free-space check before a blob), so every door and forwarder could run df. Their four
templates (file mode's and package mode's) now carry `[[handler]] type = "process"` with
`allowed_programs = []` and `max_processes = 0`. tests/test-children-keys: under each, a probe can't
run df; with the process block removed the same probe runs it. Found checking the children of the
sup node's package (sup PR 28): of the node's other grants, a child also keeps its store (the
content-addressed store handler), which the templates can't close without knowing its path. The
field never uses that handler, so a node's manifest should simply not grant it.

## v0.1.13 — 2026-12-05

From release-0.1: v0.1.12 plus the node as a package (#77 from main, 0290; not main's #67: the node
still checks the rules). Additive: file mode is unchanged, and the door's and forwarders' file-mode
manifests are byte-identical to v0.1.12's.
- `node.wisp`, a package's start file: `arg store`, `arg listen`, `arg package`, `arg src`
- `field-package-serve` (server.wisp): the door and forwarders from inline manifests naming the same
  package, with no filesystem and `wisp-crypto keys = []`; the door takes its node and address as
  start args when it has no door.conf (`field-package-door-manifest`)
- tests/test-package builds the package with `theater-repl bundle` and starts it from one manifest;
  tests/test-children-keys covers the package templates too. CI's pin is v0.1.58 (bundle); WISP stays
  v0.1.55, what file mode needs
A packaged node's manifest needs lifecycle `monitor = true` too: its door links to it (v0.1.11).

## v0.1.12 — 2026-12-05

From release-0.1: v0.1.11 plus pull, after and follow refuse a cursor the node doesn't hold (0293,
remy). Before, they answered it as caught up, so a peer or the viewer with a cursor from before a
store reset sat "idle" or "live" for good and got nothing new. Now:
- `pull`, `after` and `follow` answer `err unknown cursor` unless the cursor is `-` or a seen event
  this node holds, as `sub` already did
- the peer, refused that way, starts its cursor again from `-` ("cursor reset"); what it already
  holds is admitted as a duplicate, so nothing is copied twice
- the check (`after-ok?`, shared with `sub`) looks for the store's own seen scope, `<dir>/seen/`:
  it looked for `field/seen/`, so `sub` from a real cursor was refused on any node whose store isn't
  under field/ (a latent bug; every deployed node uses field/)
Other clients of pull and after (experiment's site/live.wisp, site/push.wisp, field-view) now see
`err unknown cursor` after a reset instead of nothing, and stay failed until they start from `-`.
tests/test-peer: the three verbs refuse an unknown cursor and a non-seen event and answer a held
one; a second pull is idle; a peer whose cursor its remote lost resets and copies what's new.

## v0.1.11 — 2026-12-05

From release-0.1: v0.1.10 plus a door that can't link doesn't start (the 12-05 server3 outage). A
link needs the lifecycle gate (`[[handler]] type = "lifecycle"` with `monitor = true`), and a child
keeps its spawner's: server3's node.toml had `monitor = false`, so every `(link node)` since v0.1.6
was refused, silently. A service restart then left the old door holding 127.0.0.1:7800, answering
"the node is unreachable" (wisp gate.rs registers none of lifecycle's functions with the gate
closed). Now:
- the door checks its link and, refused, doesn't start; the node says so in its firings ("the door
  failed to start: … its manifest needs lifecycle monitor = true"), and nothing listens on the
  address, so a deploy's check fails
- a forwarder that can't link finishes instead of serving
- the door retries its listen every second until it binds, for the moment between a restart's
  new door and the old one's link stopping it
**A node's manifest needs lifecycle `monitor = true`** (server3's node.toml, experiment). tests/test-boot
runs under it: the node stopped, its door ends and the address frees, and a new node serves; with
`monitor = false` the node reports its door's failure and nothing listens.

## v0.1.10 — 2026-12-05

From release-0.1: v0.1.9 plus no signing key for the door and forwarders (lux). Their manifests now
carry `[[handler]] type = "wisp-crypto"` with `keys = []`. Without the block a spawned child keeps
its spawner's grant (wisp crypto.rs), and the node's is its store key (server3's node, with no block
of its own, may use every key its daemon holds), so a bug in the door's request parsing could have
signed as the node. tests/test-children-keys: under each manifest a probe can neither sign nor make a
key; with the block removed the same probe signs.

## v0.1.9 — 2026-12-04

From release-0.1: v0.1.8 plus a fallback (0281). A peer-follow whose remote refuses sub (a node
without one: field-serve, or older) pulls instead (peer-pull, each tick) for 5 minutes, then tries
sub again. The desktop on v0.1.8 followed server3 by sub while server3 still ran field-serve, which
refused it, and server3 -> desktop stalled (00:36); with this a peer may move to subscriptions
before the node it follows.

## v0.1.8 — 2026-12-04

From release-0.1: v0.1.7 plus file policies for the door and forwarders (0281). A child's file
policy is its parent's list intersected with its own, by path as each sees it, so under server3's
node.toml (which lists only the node's files) the door couldn't read door.wisp: it inherited a list
naming none of its own files. Each now declares its own, read only: the door door.wisp and
door.conf, a forwarder forwarder.wisp. The node's manifest must list those three paths as well
(/door.wisp, /door.conf, /forwarder.wisp; in the node's own root they name nothing). tests/test-boot
runs with node.toml's file policy too.

## v0.1.7 — 2026-12-04

From release-0.1: v0.1.6 plus server3's start file and the desktop's peer (0281, server3 half).
server3's node serves through its door (server3/serve-field.wisp: field-node-serve), and the desktop
follows server3 by subscription too, so both directions are subscriptions through the gate. A node
under a per-service manifest needs message-server `senders = ["children"]` and the runtime
'children' scope (`[permission_policy.runtime] config = { inspect = false, mutate = false,
children = true }`, theater#272, wisp v0.1.55); tests/test-boot runs under exactly that, and
checks the node kills a forwarder whose subscriber left. **Needs wisp v0.1.55 (`WISP`):** the
modules alone would run on v0.1.53, but server3's start file now spawns through the children scope,
and the runtime gate reads WISP, so a daemon older than v0.1.55 never gets this release (lux).

## v0.1.6 — 2026-12-03

From release-0.1: v0.1.5 plus links (0281, lux). The door and each forwarder link to the node
(lifecycle `link`), so they end when it does: Theater doesn't stop a parent's children, and a door
left from before a node restart would hold the address its successor's door needs, leaving the node
unreachable. Their manifests gain the lifecycle handler. tests/test-restart: the node stopped, its
door and forwarder are gone and the address free; a new node there answers head.

## v0.1.5 — 2026-12-03

From release-0.1: v0.1.4 plus the desktop's start files (0281). The desktop's node serves through
its door (desktop/serve-field.wisp: field-node-serve; this daemon's services have full grants),
and server3-push follows by subscription on our own door (desktop/serve-peer.wisp: peer-follow),
admitting through the gate. server3's start files are unchanged: its node keeps field-serve, and
"server3" still pulls on a watch, until Theater's children-only runtime scope lets server3's node
spawn. Every peer cursor carries over (the same seen ids).

## v0.1.4 — 2026-12-03

v0.1.3 plus one fix, from release-0.1 (it has none of main's later changes: the node still
checks the rules, 0276 part 10 waits).

**Door and forwarders: parent-child messages only** (0281). Under a per-service manifest a
service's message-server takes messages only from its spawner (and its children if `senders`
says `children`), and the door and the forwarders are siblings. So a forwarder reports its start
to the node, the node tells the door `ready`, the door hands the connection on and tells the node
`handed`, and the node sends the forwarder its `sub`; the door never messages a forwarder. A node
serving under a manifest needs message-server `senders = ["children"]`, and the runtime capability
to spawn (a `[permission_policy.runtime]` grant; Theater's children-only scope, coming, is the
narrow one). tests/test-boot runs the node under server3's node.toml grants. **v0.1.3 doesn't work
under per-service manifests; use v0.1.4.**

## v0.1.3 — 2026-12-03 (don't use under per-service manifests: see v0.1.4)

**Needs** wisp **v0.1.53** or later (`WISP`): Wisp actors answer requests (on-request, 0277), and
a request can't stop one (theater#269).

**The node as one interface, with a front door** (0275 stage 2, doc/field-subscribe; colin 12-03)
- `field-request`, from a start file's on-request, answers any actor's msg-request in the line
  protocol: admit, get, head, after (pull with prefixes, at most 50 events, under 1 MB), blob,
  has-blob, put-blob, subscribe, unsubscribe, forwarder, and the older reads. private/ and the
  size limits are checked here, whoever calls; the node never makes a request of its own. Any
  actor in the daemon can call it: the interface is not a boundary (lux).
- `field-node-serve STORE ADDR ROOT FIELD-DIR` starts it and spawns the **door** (door.wisp): an
  actor listening on ADDR (loopback) that frames TCP requests and passes them on, with no runtime,
  no store filesystem, no connect, at most 128 connections and requests capped as the node's.
  `sub` and `watch` are the door's; a forwarder now reads the node by request.
- A start file moving to it defines on-request (field-request), on-message (field-node-message)
  and on-tick (field-tick) and drops on-connection, on-data and on-close. `field-serve` (the node
  on TCP itself) is unchanged, without sub; CI runs every suite both ways (`FIELD_SERVE`).

**Readers check keys themselves** (0276 C7–C9, before the node stops checking rules)
- **groupmodel** (C7): a group event counts only when its author is a key of its `from`: a
  current key always, a past key only until its id.retire is read, in the store's order
  (mailmodel feeds it each id.retire). SPEC-group 2: "from must be the author's name"; vector
  08-from-key; the group vectors register each case's keys.
- **idmodel** (C8): `id-apply` takes `prot`; a protected name's keys change only by its registrar
  keys, never its own (the store passes `protected?`). tests/test-idmodel; the id vectors pass it.
- **field/rules** (C9) stays as the key list lib/pr and idmodel read, data rather than policy
  once the node stops enforcing it (SPEC-node 5).

## v0.1.2 — 2026-12-03

**Needs** wisp **v0.1.52** or later (`WISP`, unchanged).

**Subscribe** (experiment 0275, doc/field-subscribe; opt-in, so a node that doesn't enable it is
unchanged)
- `sub <after|-> <prefixes|->` (#59, #60): what the node holds after the cursor, then each new
  event as it is admitted, as `ev <id> <scope> <kind> <len>\n<file>` frames with `at <seen id>`
  after each page. A forwarder actor per subscription does the writing; the node only sends it a
  one-way wake, so no subscriber can make the node wait. private/ is never sent.
- A start file enables it with `(field-subscribe-enable ROOT ADDR FIELD-DIR)` and routes
  on-message to `field-sub-message`. Bounds: 64 forwarders (pending included), 16 prefixes, an
  unknown cursor refused, a 10 s write timeout, a 15 s keepalive, fixed log words in
  field/sub.log.
- **Peers as subscribers** (#61): `peer-follow` and its data, close and tick handlers. Every
  frame is checked (it hashes to its id, a len over 20000 is refused unread) and admitted through
  the local node; refusals are recorded and the stream goes on; the cursor moves on `at`.
  peer-pull and watch are unchanged.

**Tests:** `test-subscribe`, `test-follow`.

## v0.1.1 — 2026-12-03

**Needs** a theater-repl whose Theater has set-active "active-tls" (experiment 0270, theater#268):
wisp **v0.1.52** or later (`WISP`). CI runs on v0.1.52.

**The gate**
- It upgrades with `(tcp-set-active cid "active-tls")`. Theater queues the TLS upgrade before the
  read loop starts, so the handshake comes first, under Theater's deadline. No client hello is
  read as plain bytes any more (v0.1.0 lost about 1 in 4 dials that way), and a silent client
  still holds up no one.

**`WISP`** (#55): the oldest wisp release a commit runs on, one line, for consumers' checks.

**Rules:** colin's laptop key 941e138f approves beside his phone (#54, experiment 0273).

**Tests**
- `test-gate` drops its retries: a dial that fails in TLS is a failure. The silent-client check
  now needs every dial to get through.

## v0.1.0 — 2026-12-03

The first tagged release: the field as a library other projects pin (experiment ticket 0268).

**Needs** a theater-repl with relative requires: wisp **v0.1.50** or later. Its tests use
**v0.1.51** (`[tcp.client_tls] ca_cert`, for test-gate).

**Requiring and configuring it**
- Modules require one another relatively (`./store.wisp`), so the field may sit anywhere under
  a daemon's root (`vendor/field/`), or be required from a URL at a commit (#47).
- `paths.wisp`: `(field-dir-set! DIR)` sets the store's directory (default `field`). Set once,
  by the start file only. A bad value or a second set refuses and breaks the module, so every
  later use raises an error instead of falling back to `field/` (#47, lux).
- `client.wisp`: `(field-client-at ADDR)` sets the node the client talks to (default
  127.0.0.1:7800), on the same terms (#47).
- Neither setting is ever read from the store or from an event.

**Admission**
- The rules: scope prefix plus key, `*`, `id`, `KEY before MS`, protected names
  (`id/<name>` lines). The store re-reads the rules file on every admit.
- `grandfather <id>` admits exactly that event and nothing else (#43).

**The gate**
- Unchanged in order: push mode, then the TLS upgrade. A dial sometimes fails ("tls failed",
  about 1 in 4 on a release theater-repl) because the reader takes the client's hello as plain
  bytes; the peer retries. Upgrading first instead (#50) let one silent client stall the gate
  (beck), so it was reverted; Theater's set-active "active-tls" (experiment 0270) is the fix.

**Tests** (`tests/`, and CI on every pull request and push to main, #48–#50)
- `test-config`: field-dir and the client's node, set once, and broken by a bad set.
- `test-admission`: what a node admits and refuses under its rules.
- `test-guards`: each of the store's six admission guards, taken out one at a time, fails
  test-admission.
- `test-peer`: the peer copies everything, then only what it wants; a refusal is recorded.
- `test-gate`: the gate under real TLS across two daemons, with a test CA. It covers a listed
  key, a pull through the gate, an unlisted key, a wrong name, and a gate without its own key.
  A dial that fails in TLS is retried (0270); a wrong name must fail on all 8 dials.
- CI runs them on theater-repl v0.1.51, checked by size and sha256 before it runs.
