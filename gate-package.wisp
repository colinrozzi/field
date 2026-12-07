; gate-package.wisp — a node's public gate as a package's start file (0308): TLS on a public port,
; then the key challenge, then the local node on loopback (gate.wisp), as server3/serve-gate.wisp
; does for server3, with everything it needs as start args instead of a file:
;   start gate-package.wisp
;   arg me <key>           the gate's own key, which signs only its nonces; made here if missing
;                          (the key handler never replaces one)
;   arg store <host:port>  the local node's door (loopback)
;   arg listen <host:port> the public address
;   arg dir <dir>          where it reads gate-keys ("<name> <public key hex>" per peer let in) and
;                          keeps its per-connection state (<dir>/gate/), relative to the filesystem
;                          root. A host installs gate-keys read-only to it: its restrict writes only
;                          <dir>/gate (package/field-gate.toml)
; A missing arg stops the start file, so a gate never runs half-configured.
; its directory first, before a module names a path as it loads
(require paths "./paths.wisp")
(match (field-dir-set! (start-arg "dir")) ((ok d) d) ((err e) (error (string-append "arg dir: " e))))
(require gate "./gate.wisp")
(event-buffer 64)
(define ME (start-arg "me"))
(define STORE (start-arg "store"))
(define LISTEN (start-arg "listen"))
(match (key-public ME)
  ((ok k) k)
  ((err e) (match (key-new ME) ((ok k) k) ((err x) (error (string-append "the gate's key " ME ": " x))))))
(define on-connection (lambda (cid) (gate-connection cid)))
(define on-data (lambda (e) (gate-data ME STORE e)))
(define on-close (lambda (e) (gate-closed e)))
(gate-serve LISTEN)
