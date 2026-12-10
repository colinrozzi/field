; gate.wisp — a node's public door (ticket 0051). It listens on a public port
; with TLS, makes each new connection prove which node it is, and then joins it
; to the local store (server.wisp on loopback), passing bytes both ways
; untouched. The store itself stays on loopback and never sees a stranger.
;
; The handshake, after TLS (the client speaks first, so the gate never waits on
; a silent stranger: the TLS upgrade runs in the connection's read loop, active
; mode, with Theater's 10 s handshake deadline):
;   node -> "hello\n"
;   gate -> "challenge <nonce>\n"
;   node -> "auth <name> <sig>\n"   sig = (sign <its key> "field-gate <nonce>")
;   gate -> "ok\n", and from then on it is the store's protocol
; <name> must be a line "<name> <public key hex>" in field/gate-keys; anything
; else gets the connection closed. The nonce is a hash of a signature by this
; node's own key over the time and the connection id, so nobody can guess it.
;
; State is in files, one per connection, under field/gate/:
;   <cid>  "tls"         a client that has not said hello yet
;          "nonce <n>"   a client that has not proved itself yet
;          "up <local>"  a proved client, joined to store connection <local>
;          "down <cid>"  a store connection, joined back to client <cid>
(module gate
  (provide gate-connection gate-data gate-closed gate-serve)
  (require paths "./paths.wisp")   ; the store's directory (0268): fpath, field-dir
  (require str "std/str.wisp")   ; u64->string

  (define b-nl (string-ref "\n" 0))
  (define b-space (string-ref " " 0))
  (define MAX-HELLO 400)
  (define not (lambda (b) (if b 0 1)))

  (define split-from (lambda (s b i acc)
    (let (j (string-index s b i))
      (let (end (if (< j 0) (string-len s) j))
        (let (acc2 (if (< i end) (list-push acc (substring s i end)) acc))
          (if (< j 0) acc2 (split-from s b (+ j 1) acc2)))))))
  (define words (lambda (s) (split-from s b-space 0 (list))))
  (define lines (lambda (s) (split-from s b-nl 0 (list))))
  (define has-prefix (lambda (s p)
    (if (< (string-len s) (string-len p)) 0 (string=? (substring s 0 (string-len p)) p))))
  (define after-prefix (lambda (s p) (substring s (string-len p) (string-len s))))

  (define path (lambda (cid) (string-append (fpath "gate/") cid)))
  (define state (lambda (cid) (match (fs-read-text (path cid)) ((ok t) t) ((err e) ""))))
  (define forget (lambda (cid) (fs-delete (path cid))))

  ; the public key named `name` in field/gate-keys, or ""
  (define key-of (lambda (name ls)
    (if (null? ls) ""
      (let (w (words (car ls)))
        (if (and (= (length w) 2) (string=? (list-get w 0) name)) (list-get w 1) (key-of name (cdr ls)))))))
  (define known-key (lambda (name)
    (key-of name (lines (match (fs-read-text (fpath "gate-keys")) ((ok t) t) ((err e) ""))))))

  (define nonce-for (lambda (me cid)
    (match (sign me (string-append "field-gate nonce " (string-append (u64->string (now)) cid)))
      ((ok s) (sha256 s))
      ((err e) ""))))

  ; ── caps (0342, lux) ─────────────────────────────────────────────────
  ; Each client before it has proved itself holds a slot for up to Theater's 10 s TLS deadline, and a
  ; joined one holds two descriptors (it and its node connection), so a flood could fill the
  ; process's descriptors (1024 on server2) and stop the node's own listener, which shares them. So
  ; the gate counts its clients, in all and per source host (tcp-peer), and closes one over either
  ; cap at once: no TLS, no state file, nothing kept. Theater's max_connections doesn't help here:
  ; it limits connect, not accept (theater-handler-tcp lib.rs:794, 1715).
  ;   MAX-CLIENTS     clients at once: 2 x 256 descriptors, under 1024 with the node's door (128) and
  ;                   the rest of the daemon beside them
  ;   MAX-PER-SOURCE  clients at once from one host: a peer holds a few (its streams and a pull each
  ;                   way); more is a flood or a bug
  (define MAX-CLIENTS 256)
  (define MAX-PER-SOURCE 8)
  (define SRC (hash-map))       ; a counted client's cid -> its host
  (define PER (hash-map))       ; host -> its clients now
  (define TOTAL (vector 0))
  (define count-of (lambda (h) (match (map-get PER h) ((some n) n) ((none) 0))))
  ; "1.2.3.4:5678" or "[::1]:5678" -> what is before the last ":". The gates listen on IPv4 today;
  ; one listening on IPv6 should count per /64, not per address, since one host holds a whole /64
  ; and MAX-PER-SOURCE would then cap nothing (lux)
  (define host-of (lambda (a i)
    (if (< i 0) a (if (= (string-ref a i) 58) (substring a 0 i) (host-of a (- i 1))))))
  ; a counted client gone: its slot back (once; node-side connections were never counted)
  (define release (lambda (cid)
    (match (map-get SRC cid)
      ((none) 0)
      ((some h)
        (begin
          (map-delete! SRC cid)
          (vector-set! TOTAL 0 (- (vector-ref TOTAL 0) 1))
          (if (< 1 (count-of h)) (map-set! PER h (- (count-of h) 1)) (map-delete! PER h)))))))
  ; take a slot for cid -> "" or why not
  (define take (lambda (cid)
    (match (tcp-peer cid)
      ((err e) "no source address")
      ((ok a)
        (let (h (host-of a (- (string-len a) 1)))
          (if (<= MAX-CLIENTS (vector-ref TOTAL 0)) "the gate is full"
            (if (<= MAX-PER-SOURCE (count-of h)) (string-append "too many from " h)
              (begin
                (map-set! SRC cid h) (map-set! PER h (+ (count-of h) 1))
                (vector-set! TOTAL 0 (+ (vector-ref TOTAL 0) 1))
                ""))))))))

  (define drop (lambda (cid) (begin (forget cid) (release cid) (tcp-close cid) "refused")))

  ; A new client: over a cap, closed at once; else queue the TLS upgrade; the challenge follows
  ; its hello.
  (define gate-connection (lambda (cid)
    (let (why (take cid))
      (if (not (string=? why "")) (begin (tcp-close cid) (string-append "refused: " why))
    (begin
      (tcp-activate cid)
      ; push mode with the TLS upgrade queued first (Theater 0270): the read loop's first act is
      ; the handshake, under Theater's deadline, so no byte is read as plain and no handler waits
      ; on a silent client. Not "active" then tcp-tls-server (the reader can take the hello as
      ; plain bytes), nor tcp-tls-server on a passive connection (an inline handshake with no
      ; deadline: one silent client stalls every other, beck 12-03).
      (match (tcp-set-active cid "active-tls")
        ((err e) (drop cid))
        ((ok x) (begin (fs-write (path cid) "tls") "upgrading"))))))))

  (define challenge (lambda (me cid)
    (if (= (tcp-is-tls-now cid) 0) (drop cid)
      (let (n (nonce-for me cid))
        (if (string=? n "") (drop cid)
          (begin
            (fs-write (path cid) (string-append "nonce " n))
            (tcp-send cid (string-append "challenge " n "\n"))
            "challenged"))))))
  (define tcp-is-tls-now (lambda (cid)
    (match (tcp-is-tls cid) ((ok b) (if b 1 0)) ((err e) 0))))

  ; the client's hello line: check it, and on success join it to the store
  (define hello (lambda (cid nonce buf store-addr)
    (let (j (string-index buf b-nl 0))
      (if (< j 0)
        (if (< MAX-HELLO (string-len buf)) (drop cid)
          (begin (fs-write (path cid) (string-append "nonce " nonce "\n" buf)) "waiting"))
        (let (w (words (substring buf 0 j)))
          (let (key (if (= (length w) 3) (known-key (list-get w 1)) ""))
            (if (or (string=? key "") (not (string=? (list-get w 0) "auth"))) (drop cid)
              (if (not (verify key (list-get w 2) (string-append "field-gate " nonce))) (drop cid)
                (match (tcp-connect store-addr)
                  ((err e) (drop cid))
                  ((ok local)
                    (begin
                      (tcp-set-active local "active")
                      (fs-write (path cid) (string-append "up " local))
                      (fs-write (path local) (string-append "down " cid))
                      (tcp-send cid "ok\n")
                      (let (rest (substring buf (+ j 1) (string-len buf)))
                        (if (< 0 (string-len rest)) (tcp-send local rest) 0))
                      "joined")))))))))))

  ; pass bytes from cid to the other end o; if that fails, close both, so
  ; neither end waits for bytes that were never passed on (lux, 11-20)
  (define relay (lambda (cid o bytes tag)
    (match (tcp-send o bytes)
      ((ok x) tag)
      ((err why) (begin (forget cid) (forget o) (release cid) (release o) (tcp-close o) (tcp-close cid)
                        (string-append "relay failed: " why))))))

  (define gate-data (lambda (me store-addr e)
    (let (cid (car e))
      (let (bytes (bytes->string (car (cdr e))))
        (let (st (state cid))
          (if (string=? st "tls") (challenge me cid)
          (if (has-prefix st "up ") (relay cid (after-prefix st "up ") bytes "up")
            (if (has-prefix st "down ") (relay cid (after-prefix st "down ") bytes "down")
              (if (has-prefix st "nonce ")
                ; "nonce <n>" then, if a hello arrived in pieces, "\n<so far>"
                (let (rest (after-prefix st "nonce "))
                  (let (k (string-index rest b-nl 0))
                    (if (< k 0) (hello cid rest bytes store-addr)
                      (hello cid (substring rest 0 k)
                             (string-append (substring rest (+ k 1) (string-len rest)) bytes) store-addr))))
                (drop cid))))))))))

  ; Either end closing closes the other.
  (define gate-closed (lambda (e)
    (let (cid (car e))
      (let (st (state cid))
        (begin
          (forget cid)
          (release cid)
          (if (has-prefix st "up ") (let (o (after-prefix st "up ")) (begin (forget o) (tcp-close o))) 0)
          (if (has-prefix st "down ") (let (o (after-prefix st "down ")) (begin (forget o) (release o) (tcp-close o))) 0)
          "closed")))))

  (define clear (lambda (es)
    (if (null? es) "cleared"
      (begin (match (car es) ((dir-entry name dir) (fs-delete (path name)))) (clear (cdr es))))))

  ; Every send has a deadline: the gate is one actor, so a send to a client that stops reading
  ; (its window full) held every connection through it, and the bytes it held for that client ran
  ; it out of memory (server3, 12-06/07: a trap in tcp-send at 04:55, then a 3-minute stall). A send
  ; that times out fails, and relay closes that pair, never the gate. (Each stall still costs up to
  ; WRITE-MS in the shared handler; a relay per client pair is the longer fix, lux.)
  (define WRITE-MS 5000)
  (define gate-serve (lambda (addr)
    (begin
      (tcp-set-write-timeout WRITE-MS)
      (fs-mkdir (fpath "gate"))
      (match (fs-list (fpath "gate")) ((ok es) (clear es)) ((err e) "none"))
      (tcp-listen addr))))
)
