; node.wisp — the field node as a package's start file (experiment 0290, wisp #168): the Wisp actor
; with the field's core built into its wasm, started from one manifest. It reads nothing from the
; disk but its store; its sources are its own. The manifest's initial_state gives:
;   start <src>/node.wisp
;   report ID [TOKEN]          (optional; second if given)
;   arg store <name>           the store's name, and the key it signs seen events with
;   arg dir <dir>              where the store keeps its files, relative to the filesystem root
;                              (paths.wisp's field-dir-set!: no leading /, no . or .. parts); a
;                              host roots the node at / with a restrict to this one directory, as
;                              theater matches a policy's paths against the actor's own root
;   arg listen <host:port>     the door's address (loopback)
;   arg package <ref>          this package (a path or URL), which its door and forwarders run too
;   arg src <dir|->            the field's directory inside the package (door.wisp, forwarder.wisp);
;                              - for its root (a start path may have no '.' part); field/node.wisp's
;                              ./ requires resolve beside it from wisp v0.1.57 (#169)
; Its door and forwarders are spawned from inline manifests (no files written), each with no
; filesystem and no signing key (field-package-serve, server.wisp).
; the store's directory first: store.wisp names its paths as it loads
(require paths "./paths.wisp")
(match (field-dir-set! (start-arg "dir")) ((ok d) d) ((err e) (error (string-append "arg dir: " e))))
(require server "./server.wisp")
(event-buffer 64)
(define on-request (lambda (e) (field-request e)))
(define on-message (lambda (e) (field-node-message e)))
(define on-tick (lambda (n) (field-tick n)))
(field-package-serve (start-arg "store") (start-arg "listen") (start-arg "package") (start-arg "src"))
