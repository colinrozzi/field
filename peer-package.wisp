; peer-package.wisp — a peer as a package's start file (experiment 0307): follows a remote store into
; the local one and the local one into the remote, both by subscription, as field/desktop/serve-peer.wisp
; does for the desktop, with everything it needs as start args instead of a file. Its state (cursors,
; refusals, pending blobs) is under <dir>/peers/ in its own filesystem, never the node's store.
;   start peer-package.wisp
;   arg in <name>          the direction remote -> local (its cursor and refusals are named so)
;   arg out <name>         the direction local -> remote
;   arg remote <addr>      the remote node: host:port, or tls:<name>:<host>:<port>:<key> through a
;                          gate, <key> the key the gate challenges (the peer's own, single-purpose)
;   arg local <host:port>  the local node (loopback)
;   arg dir <dir>          where its state is kept (under <dir>/peers; its gate key's public half in
;                          <dir>/peer.pub), relative to the filesystem
;                          root, as node.wisp's
; A missing arg stops the start file, so a peer never runs half-configured.
; its directory first, before a module names a path as it loads
(require paths "./paths.wisp")
(match (field-dir-set! (start-arg "dir")) ((ok d) d) ((err e) (error (string-append "arg dir: " e))))
(require peer "./peer.wisp")
(event-buffer 64)
(fs-mkdir (field-dir))
(fs-mkdir (fpath "peers"))
(define IN (start-arg "in"))
(define OUT (start-arg "out"))
(define REMOTE (start-arg "remote"))
(define LOCAL (start-arg "local"))
; Through a gate (a tls: remote), its key: made here if it doesn't exist yet (the key handler never
; replaces one), and its public half logged and kept in <dir>/peer.pub, so it can go onto the remote's
; gate-keys through field-trust (colin approves) without anyone reading the key directory.
(define after-colon (lambda (s i)
  (if (< i 0) s (if (= (string-ref s i) 58) (substring s (+ i 1) (string-len s)) (after-colon s (- i 1))))))
(define GATE-KEY
  (if (and (< 4 (string-len REMOTE)) (string=? (substring REMOTE 0 4) "tls:"))
    (after-colon REMOTE (- (string-len REMOTE) 1))
    ""))
(define PEER-PUB
  (if (string=? GATE-KEY "") ""
    (match (key-public GATE-KEY)
      ((ok k) k)
      ((err e) (match (key-new GATE-KEY)
                 ((ok k) k)
                 ((err x) (begin (log (string-append "field-peer: no key " GATE-KEY ": " x)) "")))))))
(if (string=? PEER-PUB "") 0
  (begin
    (fs-write (fpath "peer.pub") (string-append GATE-KEY " " PEER-PUB "\n"))
    (log (string-append "field-peer: key " GATE-KEY " public " PEER-PUB))))
(define pending? (lambda (name) (peer-blobs-fast? name)))
; Each direction's tick result is logged when it changes, and any reason its stream stops, so a host
; with no REPL (server2 under root) shows in its journal what the peer is doing: labels and ids
; only, never an event's text (12-07: server2's follow stopped after each catch-up, silently)
(define SAID (hash-map))
(define say (lambda (name r)
  (begin
    (if (string=? (match (map-get SAID name) ((some x) x) ((none) "")) r) 0
      (begin (map-set! SAID name r)
             (log (string-append "field-peer: " name ": " (if (< 200 (string-len r)) (substring r 0 200) r)))))
    r)))
(define stopped? (lambda (r) (if (or (string=? r "following") (string=? r "other")) false true)))
(define follow (lambda (name remote local timer)
  (let (r (peer-follow-tick name remote local (list)))
    (begin (if (= (pending? name) 1) (set-interval timer 3000) (clear-interval timer)) (say name r)))))
(define follow-in (lambda () (follow IN REMOTE LOCAL "blobs-in")))
(define follow-out (lambda () (follow OUT LOCAL REMOTE "blobs-out")))
(define on-data (lambda (e)
  (let (r (peer-follow-data IN e))
    (if (string=? r "other")
      (let (o (peer-follow-data OUT e)) (if (stopped? o) (say OUT (string-append "stream stopped: " o)) o))
      (if (stopped? r) (say IN (string-append "stream stopped: " r)) r)))))
(define on-close (lambda (e)
  (let (r (peer-follow-closed IN e))
    (if (string=? r "other")
      (let (o (peer-follow-closed OUT e)) (if (stopped? o) (say OUT (string-append "stream stopped: " o)) o))
      (say IN (string-append "stream stopped: " r))))))
(define on-tick (lambda (name)
  (if (string=? name "blobs-in") (follow-in)
    (if (string=? name "blobs-out") (follow-out)
      (begin (follow-in) (follow-out))))))
; a receive that hears nothing for 20 s gives up, so a half-open connection can't hold the peer
(tcp-set-read-timeout 20000)
(peer-follow IN REMOTE LOCAL (list))
(peer-follow OUT LOCAL REMOTE (list))
(set-interval "follow" 60000)
