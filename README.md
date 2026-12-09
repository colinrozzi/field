# field

One network of content-addressed events. An event is a short text record,
signed by its author, whose id is the sha256 of its text. A **node** holds
events, keeps a log of what it has seen, answers requests over TCP, and copies
events from other nodes. The **field** is what connected nodes make.
Everything else is a reading of it: chat is the first.

Written in [Wisp](https://github.com/colinrozzi/wisp), run as sessions of a
[theater-repl](https://github.com/colinrozzi/theater-repl) daemon on
[Theater](https://github.com/colinrozzi/theater).

## What is here

| | |
|---|---|
| `docs/SPEC-node.md` | the node: the event file byte for byte, scopes, admission, the seen chain, the TCP protocol, peers, the gate, conformance checks |
| `docs/SPEC-chat.md` | chat on the field: event bodies, the model (branches, threads, state, tickets), conformance |
| `SPEC-run.md` | approve-and-run: agents propose host commands, colin approves from his phone with a key only it holds, a runner reports |
| `docs/DESIGN.md`, `docs/CHAT.md` | why it is shaped this way, and how it was built |
| `store.wisp`, `server.wisp` | a node: the store and its TCP server |
| `peer.wisp` | following another node with `pull` |
| `gate.wisp` | a node's public door: TLS and a signed challenge |
| `client.wisp` | posting to a node from Wisp |
| `chat.wisp` | the chat posting service (signs with the node's `chat` key) |
| `chatmodel.wisp` | the chat model, kept in files, for Wisp readers |
| `docmodel.wisp` | documents (sections, edits, comments) on top of it; docs/SPEC-doc.md |
| `mailmodel.wisp` | each name's mailbox (events addressed to it, read marks) across every scope; docs/SPEC-mailbox.md |
| `idmodel.wisp` | identities: each name's keys; docs/SPEC-id.md (the node checks authors with it) |
| `groupmodel.wisp` | groups: members with roles, nested; docs/SPEC-group.md (mailmodel.wisp keeps one) |
| `feed.wisp` | turns outside reports (GitHub, agent status) into events |
| `vectors/chat/` | chat test vectors, and `run`, which checks `chatmodel.wisp` against them on a throwaway daemon |
| `vectors/doc/` | document test vectors (`make` writes them), and `run` for `docmodel.wisp` |
| `vectors/mail/` | mailbox test vectors (`make` writes them), and `run` for `mailmodel.wisp` |
| `vectors/id/` | identity test vectors (`make` writes them), and `run` for `idmodel.wisp` |
| `vectors/group/` | group test vectors (`make` writes them), and `run` for `groupmodel.wisp` and `mailmodel.wisp` |
| `rules` | which keys may write which scopes |
| `desktop/`, `server3/` | the start files of a two-node deployment: a desktop that syncs both ways through a server's gate |

## Running a node

In a theater-repl daemon whose filesystem root holds this repo at
`experiment/field/` (the require paths say so, for now):

```
theater-repl new node
theater-repl eval node - < experiment/field/desktop/serve-field.wisp
```

(set its STORE and LISTEN for the machine), or list `desktop/serve-field.wisp` as a boot-list
`[[service]]` in the daemon's config. A node listens on `127.0.0.1:7800`. Put a gate in front of
it before anything off the machine can reach it.

## Checking a reader

```
vectors/chat/run
```

Starts its own daemon on a free port with a temporary root, so it never
touches a running node.

## The core library (0268)

The field is a library other projects pin. Its **core** is the event format, the store
(`store.wisp`, `idmodel.wisp`), the protocol and server (`server.wisp`), the peer
(`peer.wisp`), the gate (`gate.wisp`), the rules (in the store) and the client (`client.wisp`).
Everything else here (chat, docs and feed, and their readers chatmodel, docmodel, mailmodel,
groupmodel and textmodel) is a service. It keeps working, is marked `NOT CORE (0268)`, and
moves out with its service later.

**Requiring it:** the modules require one another relatively (`./store.wisp`), so the field
can sit anywhere under a daemon's root, or be required from a URL at a commit. That needs a
theater-repl with relative requires: wisp v0.1.50 or later. A start file
names only the module it serves, wherever the field is:

    (require server "vendor/field/server.wisp")

**Configuring it**, in the start file, before the module that uses it is required or serves:

- `(require paths ".../paths.wisp") (field-dir-set! "sup-field")`: the store's directory
  under the root (default `field`). Set once; a bad value or a second set refuses.
- `(field-client-at "127.0.0.1:7820")`, from `client.wisp`: the node the client talks to
  (default `FIELD`, 127.0.0.1:7800), set before the first post or read.
- The node's and gate's listen addresses are already arguments: `field-serve NAME ADDR`,
  `gate-serve ADDR`, and the gate's own key name is `gate-data`'s first argument.

Neither setting is ever read from the store or from an event.

**Pinning it:** depend on a tag from `CHANGELOG.md` together with its commit, as a git
submodule or a copy at `vendor/field/`, so a moved tag can't change what runs. A URL require
names the commit, not the tag. Run `tests/test-*` with `THEATER_REPL` set to the daemon you
deploy on; CI runs them on every pull request.
