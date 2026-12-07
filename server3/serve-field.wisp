; server3's field store, as a boot-list service. Since 0281 the store answers by request
; (field-request) and a door actor serves the line protocol on 127.0.0.1:7800 (field-node-serve),
; which the gate (serve-gate.wisp) relays to and the desktop subscribes through. Its manifest
; (node.toml) grants message-server senders = ["children"] and the runtime 'children' scope
; (theater#272), so it may spawn its door and forwarders and stop only those.
(require server "experiment/field/server.wisp")
(define STORE "server3")
(event-buffer 64)
; twice the default step limit (12-06), margin while a pull's reply still grows by string-append
; (its cost goes with the square of a page's bytes); bounded pages are the real fix (a ticket). Kept
; modest: the limit is also the bound on how long one request holds the node, which the gate reaches
; (lux). The outage itself was v0.1.16's header checks on every read, removed in #88.
(step-limit 2000000)
(define on-request (lambda (e) (field-request e)))
(define on-message (lambda (e) (field-node-message e)))
(define on-tick (lambda (name) (field-tick name)))
(field-node-serve STORE "127.0.0.1:7800" "/var/lib/theater-repl/fs" "experiment/field")
