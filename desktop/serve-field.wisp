; This machine's field store, as a boot-list service: the daemon restarts it if
; it dies, and events are in files, so nothing is lost. Since 0281 the store answers by request
; (field-request) and a door actor serves the line protocol on 127.0.0.1:7800 (field-node-serve);
; this daemon's services run with full grants, so the node may spawn its door and forwarders.
(require server "experiment/field/server.wisp")
(define STORE "desktop")
(event-buffer 64)
(define on-request (lambda (e) (field-request e)))
(define on-message (lambda (e) (field-node-message e)))
(define on-tick (lambda (name) (field-tick name)))
(field-node-serve STORE "127.0.0.1:7800" "/home/colin/work" "experiment/field")
