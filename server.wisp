; server.wisp — a field store on TCP (see field/docs/DESIGN.md). Only ever serves:
; nothing here blocks, so two stores can't deadlock waiting on each other.
; Following another store is peer.wisp's job, in its own session.
;
; A request is a line, plus a body for admit:
;   head                               -> the newest seen event's id ("" if none)
;   follow <after|-> <scope|-> <kind|-> -> "<cursor|-> <more>\n" then one
;                                         "<id> <scope> <kind>\n" per entry
;   get <id>                           -> "sig <hex>\n" then the canonical text
;   pull <after|->                     -> "<cursor|-> <more>\n" then, for each
;                                         event in up to PULL-PAGE seen events
;                                         that this store shares, "<id> <scope>
;                                         <kind> <len>\n" and its file (as get);
;                                         the cursor moves past unshared ones
;   admit <sig> <len>\n<text>          -> the event's id
;   blob <sha256>                      -> the blob's bytes (SPEC-node 7.1):
;                                         anyone who can reach this store and
;                                         knows the hash can read it
;   has-blob <sha256>                  -> "1" if this store has the blob, else "0"
;   scope <keys|-> <after|-> <kind|->  -> "<cursor> <more> <at|->\n" then one
;                                         "<seq> <id> <scope> <kind>\n" per seen
;                                         entry under any of keys (up to 8, comma
;                                         separated: a scope, or a prefix ending
;                                         in /; - for all), from the scope index
;                                         (store.wisp, 0159), not the seen chain;
;                                         at: when more is 0, the seen event the
;                                         read ends at, to go on with pull
;   scope-pull <keys|-> <after|-> <kind|->  -> the same head, then records as
;                                         pull's ("<id> <scope> <kind> <len>\n"
;                                         and the file), up to PULL-PAGE: a
;                                         snapshot of a few scopes (live.wisp)
;   put-blob <sha256> <len>\n<bytes>   -> the sha256, once the blob is kept: only
;                                         bytes that hash to the name, at most
;                                         MAX-BLOB, while the disk has MIN-FREE
;                                         left (ticket 0137: how a blob reaches
;                                         a store its writer can't write to)
;   watch                              -> the head now; then, unasked, one more
;                                         "ok" reply holding the new head each
;                                         time this store sees a new event
; A reply is "ok <len>\n<payload>" or "err <len>\n<reason>". Connections stay
; open for more requests. A watch is a hint, like field-subscribe: the watcher
; still follows from its own cursor, so a lost one costs nothing. Bytes so far wait in field/conn/<cid>, as a request can
; arrive in pieces.
(module server
  (provide field-connection field-data field-closed field-serve field-tick field-node-serve field-package-serve field-package-door-manifest field-request
           field-node-message field-subscribe-max field-sub-manifest field-door-manifest)
  (require paths "./paths.wisp")   ; the store's directory (0268): fpath, field-dir
  (require store "./store.wisp")
  (require subscribe "./subscribe.wisp")   ; sub: live pushes through forwarders (0275), opt-in

  (define MAX-REQUEST 20000)
  ; 2 MB: a put costs the daemon some 270x its size in memory today (each byte a
  ; boxed value across the host boundary, 2026-11-17), so 10 MB took server3's
  ; node to GB; raise it again once wisp fixes that
  (define MAX-BLOB 2097152)
  (define MIN-FREE 1024)          ; MiB: put-blob refuses with less than 1 GB free
  (define PULL-PAGE 64)
  (define SCOPE-PAGE 256)
  ; Scopes under this prefix stay on this machine: no request sends them, nor
  ; names them (follow leaves their entries out, get says no such event).
  (define PRIVATE "private/")

  (define find-byte (lambda (s b i) (string-index s b i)))
  (define b-nl (string-ref "\n" 0))
  (define b-space (string-ref " " 0))
  (define b-comma (string-ref "," 0))

  (define split-from (lambda (s b i acc)
    (let (j (find-byte s b i))
      (let (end (if (< j 0) (string-len s) j))
        (let (acc2 (if (< i end) (list-push acc (substring s i end)) acc))
          (if (< j 0) acc2 (split-from s b (+ j 1) acc2)))))))
  (define words (lambda (s) (split-from s b-space 0 (list))))

  (define num->str (lambda (n)
    (if (< n 10) (substring "0123456789" n (+ n 1))
      (string-append (num->str (/ n 10)) (num->str (- n (* 10 (/ n 10))))))))
  (define digits-from (lambda (s i acc)
    (if (= i (string-len s)) acc
      (let (d (- (s32 (string-ref s i)) 48))
        (if (< d 0) -1 (if (< 9 d) -1 (digits-from s (+ i 1) (+ (* acc 10) d))))))))
  (define str->num (lambda (s)
    (if (= (string-len s) 0) -1 (digits-from s 0 0))))

  (define has-prefix (lambda (s p)
    (if (< (string-len s) (string-len p)) 0 (string=? (substring s 0 (string-len p)) p))))

  (define conn-path (lambda (cid) (string-append (fpath "conn/") cid)))

  (define reply (lambda (word payload)
    (string-append word " " (num->str (string-len payload)) "\n" payload)))
  (define ok-reply (lambda (payload) (reply "ok" payload)))
  (define err-reply (lambda (why) (reply "err" why)))

  (define dash (lambda (s) (if (string=? s "-") "" s)))
  (define orz (lambda (s) (if (string=? s "") "-" s)))

  (define entry-lines (lambda (es i out)
    (if (>= i (length es)) out
      (let (e (list-get es i))
        (entry-lines es (+ i 1)
          (if (has-prefix (seen-entry.scope e) PRIVATE) out
            (string-append out (seen-entry.id e) " " (seen-entry.scope e) " " (seen-entry.kind e) "\n")))))))

  (define do-follow (lambda (w)
    (if (< (length w) 4) (err-reply "follow wants <after> <scope> <kind>")
      (if (= (field-after-ok? (list-get w 1)) 0) (err-reply "unknown cursor")
      (let (f (field-follow (dash (list-get w 1)) (dash (list-get w 2)) (dash (list-get w 3))))
        (ok-reply (string-append (orz (page.cursor f)) " " (if (page.more f) "1" "0") "\n"
                                 (entry-lines (page.entries f) 0 ""))))))))

  (define do-get (lambda (w)
    (if (< (length w) 2) (err-reply "get wants <id>")
      (let (e (field-get (list-get w 1)))
        (if (bad? e) (err-reply "no such event")
          (if (has-prefix (event-scope e) PRIVATE) (err-reply "no such event")
            (let (t (field-file (list-get w 1)))
              (if (string=? t "") (err-reply "no such event") (ok-reply t)))))))))

  (define do-scope (lambda (w)
    (if (< (length w) 3) (err-reply "scope wants <prefix> <after> <kind>")
      (let (keys (if (string=? (list-get w 1) "-") (list "") (split-from (list-get w 1) b-comma 0 (list))))
       (if (or (null? keys) (< 8 (length keys))) (err-reply "scope takes 1 to 8 keys")
        (let (f (field-scope keys (dash (list-get w 2)) (if (< (length w) 4) "" (dash (list-get w 3))) SCOPE-PAGE))
        (ok-reply (string-append (orz (scope-page.cursor f)) " " (if (scope-page.more f) "1" "0") " " (orz (scope-page.next f)) "\n"
                                 (scope-lines (scope-page.entries f) "")))))))))
  (define do-scope-pull (lambda (w)
    (if (< (length w) 3) (err-reply "scope-pull wants <prefix> <after> <kind>")
      (let (keys (if (string=? (list-get w 1) "-") (list "") (split-from (list-get w 1) b-comma 0 (list))))
       (if (or (null? keys) (< 8 (length keys))) (err-reply "scope-pull takes 1 to 8 keys")
        (let (f (field-scope keys (dash (list-get w 2)) (if (< (length w) 4) "" (dash (list-get w 3))) PULL-PAGE))
          (ok-reply (string-append (orz (scope-page.cursor f)) " " (if (scope-page.more f) "1" "0") " " (orz (scope-page.next f)) "\n"
                                   (scope-records (scope-page.entries f) "")))))))))
  ; scope entries (seq id scope kind) as pull records, leaving out private/ and
  ; any event this store can't read back
  (define scope-records (lambda (es out)
    (if (null? es) out
      (let (e (car es))
        (scope-records (cdr es)
          (if (has-prefix (scope-entry.scope e) PRIVATE) out
            (let (f (field-file (scope-entry.id e)))
              (if (string=? f "") out
                (string-append out (scope-entry.id e) " " (scope-entry.scope e) " " (scope-entry.kind e) " "
                               (num->str (string-len f)) "\n" f)))))))))
  (define scope-lines (lambda (es out)
    (if (null? es) out
      (let (e (car es))
        (scope-lines (cdr es)
          (if (has-prefix (scope-entry.scope e) PRIVATE) out
            (string-append out (num->str (scope-entry.n e)) " " (scope-entry.id e) " " (scope-entry.scope e) " " (scope-entry.kind e) "\n")))))))

  ; the pull records for entries es from i, skipping what isn't shared
  (define pull-records (lambda (es i out)
    (if (>= i (length es)) out
      (let (e (list-get es i))
        (pull-records es (+ i 1)
          (if (has-prefix (seen-entry.scope e) PRIVATE) out
            (let (f (field-file (seen-entry.id e)))
              (if (string=? f "") out
                (string-append out (seen-entry.id e) " " (seen-entry.scope e) " " (seen-entry.kind e) " "
                               (num->str (string-len f)) "\n" f)))))))))

  ; A page of whole seen events, stopping before the one that would take the reply past PAGE-BYTES
  ; (the first is always taken), so a reply's size, and the copying string-append does to build it,
  ; stay bounded. Steps go by events, not bytes: a 64-event page cost about 750,000 of the node's
  ; 1,000,000 whether the bodies were 300 bytes or 10 KB (12-06, after #88), most of it parsing each
  ; seen event in full. -> (list records cursor stopped), cursor the last seen event included, so a
  ; reader asks again from there and misses nothing.
  (define PAGE-BYTES 16384)
  ; The walk is lazy: one seen event at a time (field-seen-next, field-seen-read: its body only, not
  ; parsed), so a page reads no seen event it won't send, and stops after n of them.
  (define page-of (lambda (ps n out cursor)
    (if (= n 0) (list out cursor 1)
      (let (next (field-seen-next cursor))
        (if (string=? next "") (list out cursor 0)
          (let (e (field-seen-read next))
            (if (bad? e) (list out cursor 0)
              (let (piece (pull-records (keep-wanted (field-seen-entries e) ps 0 (list)) 0 ""))
                (if (and (< 0 (string-len out)) (< PAGE-BYTES (+ (string-len out) (string-len piece))))
                  (list out cursor 1)
                  (page-of ps (- n 1) (string-append out piece) next))))))))))
  ; up to n seen events after `after` for prefixes ps -> the reply's body ("<cursor> <more>\n" records)
  (define page-reply (lambda (after ps n)
    (let (p (page-of ps n "" after))
      (string-append (orz (list-get p 1)) " " (num->str (list-get p 2)) "\n" (list-get p 0)))))
  (define do-pull (lambda (w)
    (if (< (length w) 2) (err-reply "pull wants <after>")
      (if (= (field-after-ok? (list-get w 1)) 0) (err-reply "unknown cursor")
        (ok-reply (page-reply (dash (list-get w 1)) (list) PULL-PAGE))))))

  ; after <pos|-> <prefixes|-> <limit>: pull with prefixes, for the interface (0275 stage 2). The
  ; limit is capped at AFTER-MAX: 50 events of at most MAX-REQUEST each keeps a reply under 1 MB
  ; (lux) without trimming a page, which would let the cursor pass events it didn't send
  (define AFTER-MAX 50)
  (define b-comma (string-ref "," 0))
  (define any-prefix? (lambda (scope ps)
    (if (null? ps) 0 (if (= (has-prefix scope (car ps)) 1) 1 (any-prefix? scope (cdr ps))))))
  (define keep-wanted (lambda (es ps i out)
    (if (>= i (length es)) out
      (keep-wanted es ps (+ i 1)
        (if (or (null? ps) (= (any-prefix? (seen-entry.scope (list-get es i)) ps) 1)) (list-push out (list-get es i)) out)))))
  (define do-after (lambda (w)
    (if (< (length w) 4) (err-reply "after wants <pos> <prefixes> <limit>")
      (let (n (str->num (list-get w 3)))
        (if (< n 1) (err-reply "after wants a limit of 1 or more")
          (if (= (field-after-ok? (list-get w 1)) 0) (err-reply "unknown cursor")
          (let (ps (if (string=? (list-get w 2) "-") (list) (split-from (list-get w 2) b-comma 0 (list))))
            (if (< 16 (length ps)) (err-reply "after takes at most 16 prefixes")
              (ok-reply (page-reply (dash (list-get w 1)) ps (if (< AFTER-MAX n) AFTER-MAX n)))))))))))

  ; ── watchers: connections told about each new event ──────────────────
  (define WATCHERS (fpath "watchers"))
  (define watchers (lambda ()
    (split-from (match (fs-read-text WATCHERS) ((ok t) t) ((err e) "")) b-nl 0 (list))))
  ; the watcher lines without cid, as file text
  (define others (lambda (xs cid acc)
    (if (null? xs) acc
      (others (cdr xs) cid (if (string=? (car xs) cid) acc (string-append acc (string-append (car xs) "\n")))))))
  (define unwatch (lambda (cid) (fs-write WATCHERS (others (watchers) cid ""))))
  (define tell-each (lambda (ws msg)
    (if (null? ws) "told" (begin (tcp-send (car ws) msg) (tell-each (cdr ws) msg)))))
  (define tell-watchers (lambda (head) (tell-each (watchers) (ok-reply head))))

  ; ── blobs put by request (0137) ──────────────────────────────────────
  ; MiB free on the disk the daemon runs from (its working directory, on
  ; the same disk as the fs root on both nodes), by df; -1 if unknown.
  ; In MiB because wisp numbers are 32-bit
  (define last-line (lambda (ls) (if (null? (cdr ls)) (car ls) (last-line (cdr ls)))))
  (define trim-left (lambda (s i) (if (and (< i (string-len s)) (= (s32 (string-ref s i)) 32)) (trim-left s (+ i 1)) (substring s i (string-len s)))))
  (define disk-free (lambda ()
    (match (process-run "df" (list "-B1048576" "--output=avail" "."))
      ((ok o)
        (match o
          ((run-output st out errb tr)
            (let (ls (split-from (bytes->string out) b-nl 0 (list)))
              (if (< (length ls) 2) -1 (str->num (trim-left (last-line ls) 0)))))))
      ((err e) -1))))
  (define do-put-blob (lambda (w data)
    (let (h (list-get w 1))
      (if (not-hash? h) (err-reply "put-blob wants <sha256> <len>")
        (if (not (string=? (sha256 data) h)) (err-reply "the bytes don't hash to the name")
          (if (= (field-blob-exists h) 1) (ok-reply h)
            (if (< (disk-free) MIN-FREE) (err-reply "too little disk free")
              (let (r (field-blob-put data))
                (if (string=? r h) (ok-reply h) (err-reply r))))))))))
  (define not-hash? (lambda (h) (if (= (string-len h) 64) 0 1)))
  (define not (lambda (b) (if b 0 1)))
  ; the most bytes a request starting buf may need
  (define limit-for (lambda (buf)
    (if (= (has-prefix buf "put-blob ") 1) (+ MAX-BLOB 200) MAX-REQUEST)))

  (define do-admit (lambda (store w text)
    (let (before (field-seen-head))
      (let (r (field-admit store (list-get w 1) text))
        (if (= (string-len r) 64)
          (let (after (field-seen-head))
            (begin
              (if (string=? after before) "known" (begin (tell-watchers after) (field-sub-notify after)))
              (ok-reply r)))
          (err-reply r))))))

  ; Handle every complete request in buf -> what's left. A request that can
  ; never complete closes the connection.
  (define drain (lambda (store cid buf)
    (let (j (find-byte buf b-nl 0))
      (if (< j 0) buf
        (let (w (words (substring buf 0 j)))
          (let (rest (lambda () (substring buf (+ j 1) (string-len buf))))
            (if (null? w) (drain store cid (rest))
              (let (verb (list-get w 0))
                (if (string=? verb "put-blob")
                  (let (n (if (< (length w) 3) -1 (str->num (list-get w 2))))
                    (if (or (< n 0) (< MAX-BLOB n))
                      (begin (tcp-send cid (err-reply (if (< n 0) "put-blob wants <sha256> <len>" "the blob is too large")))
                             (if (< n 0) (drain store cid (rest)) (begin (tcp-close cid) "")))
                      (if (< (string-len buf) (+ (+ j 1) n)) buf
                        (begin
                          (tcp-send cid (do-put-blob w (substring buf (+ j 1) (+ (+ j 1) n))))
                          (drain store cid (substring buf (+ (+ j 1) n) (string-len buf)))))))
                (if (string=? verb "sub")
                  (begin (tcp-send cid (err-reply "sub is served by the node's door (field-node-serve)"))
                         (drain store cid (rest)))
                (if (string=? verb "admit")
                  (let (n (if (< (length w) 3) -1 (str->num (list-get w 2))))
                    (if (< n 0)
                      (begin (tcp-send cid (err-reply "admit wants <sig> <len>"))
                             (drain store cid (rest)))
                      (if (< (string-len buf) (+ (+ j 1) n)) buf
                        (begin
                          (tcp-send cid (do-admit store w (substring buf (+ j 1) (+ (+ j 1) n))))
                          (drain store cid (substring buf (+ (+ j 1) n) (string-len buf)))))))
                  (begin
                    (tcp-send cid
                      (if (string=? verb "watch")
                        (begin (fs-append WATCHERS (string-append cid "\n"))
                               (ok-reply (field-seen-head)))
                        (answer w)))
                    (drain store cid (rest))))))))))))))

  ; a request with no body -> its reply; the same answers on TCP and through the interface
  (define answer (lambda (w)
    (let (verb (list-get w 0))
      (if (string=? verb "head") (ok-reply (field-seen-head))
        (if (string=? verb "follow") (do-follow w)
        (if (string=? verb "scope") (do-scope w)
        (if (string=? verb "scope-pull") (do-scope-pull w)
        (if (string=? verb "pull") (do-pull w)
        (if (string=? verb "after") (do-after w)
          (if (string=? verb "get") (do-get w)
          (if (string=? verb "blob")
            (if (< (length w) 2) (err-reply "blob wants <sha256>")
              (match (field-blob-get (list-get w 1)) ((ok b) (ok-reply b)) ((err e) (err-reply e))))
            (if (string=? verb "has-blob")
              (if (< (length w) 2) (err-reply "has-blob wants <sha256>") (ok-reply (num->str (field-blob-exists (list-get w 1)))))
              (err-reply "unknown request")))))))))))))

  ; ── the node's interface (0275 stage 2) ──────────────────────────────
  ; (field-request e), from the start file's on-request: e is (request-id bytes), the bytes one
  ; whole request in the line protocol (a line, plus admit's or put-blob's body) -> the reply.
  ; Any actor in the daemon can call it, as anyone could reach the loopback port: the interface
  ; is not a boundary (lux 7). The node only answers and sends one-way notices; it never makes a
  ; request of its own (lux 2), so no request cycle can hold it.
  (define STORE (vector "field"))
  (define field-request (lambda (e)
    (let (text (bytes->string (car (cdr e))))
      (let (j (find-byte text b-nl 0))
        (let (w (words (substring text 0 (if (< j 0) (string-len text) j))))
          (let (body (if (< j 0) "" (substring text (+ j 1) (string-len text))))
            (if (null? w) (err-reply "empty request")
              (let (verb (list-get w 0))
                (if (string=? verb "admit")
                  (let (n (if (< (length w) 3) -1 (str->num (list-get w 2))))
                    (if (or (< n 0) (not (= n (string-len body)))) (err-reply "admit wants <sig> <len>")
                      (if (< MAX-REQUEST n) (err-reply "request too large")
                        (do-admit (vector-ref STORE 0) w body))))
                (if (string=? verb "put-blob")
                  (let (n (if (< (length w) 3) -1 (str->num (list-get w 2))))
                    (if (or (< n 0) (not (= n (string-len body)))) (err-reply "put-blob wants <sha256> <len>")
                      (if (< MAX-BLOB n) (err-reply "the blob is too large") (do-put-blob w body))))
                (if (string=? verb "subscribe") (field-sub-subscribe w)
                (if (string=? verb "unsubscribe") (field-sub-unsubscribe w)
                (if (string=? verb "forwarder") (field-sub-forwarder w)
                  (answer w))))))))))))))

  (define field-connection (lambda (cid)
    (begin (tcp-activate cid) (tcp-set-active cid "active") "connected")))

  ; Each connection's unfinished request is kept in its conn file between
  ; events, and SAVED holds the length last written, so a buffer that isn't
  ; what was saved (a failed or short write, a read that fails) is caught. Then
  ; the request can never complete: say so and close, so the client retries from
  ; its cursor instead of waiting for a reply that can't come (the 11-20 stall:
  ; a put-blob's buffer stuck at 96 KiB on server3, node-peer wedged; ilse).
  (define SAVED (hash-map))
  (define saved-len (lambda (cid) (match (map-get SAVED cid) ((some n) n) ((none) 0))))
  ; GREW: when each unfinished request last grew (seconds). One that hasn't
  ; for IDLE-S is closed the same way, so a request whose bytes never reach this
  ; handler (an event lost on the way, which SAVED can't see) doesn't hold its
  ; client either (lux, 11-20). field-tick checks every 30 s.
  (define IDLE-S 120)
  (define GREW (hash-map))
  (define now-s (lambda () (s32 (/ (now) 1000u64))))
  ; SAVED -1 marks a connection closed that way: events already queued for it
  ; are dropped, not taken as the start of a new request; on-close forgets it
  (define not-saved (lambda (cid why)
    (begin (tcp-send cid (err-reply (string-append "request not saved: " why)))
           (tcp-close cid) (fs-delete (conn-path cid)) (map-set! SAVED cid -1) (map-delete! GREW cid)
           (string-append "not saved: " why))))
  ; the saved part of cid's request, or (err why) if it isn't what was saved
  (define saved-buf (lambda (cid)
    (let (want (saved-len cid))
      (match (fs-read-text (conn-path cid))
        ((ok t) (if (= (string-len t) want) (ok t)
                  (err (string-append "the buffer is " (num->str (string-len t)) " bytes, not " (num->str want)))))
        ((err x) (if (= want 0) (ok "") (err x)))))))

  (define field-data (lambda (store e)
    (let (cid (car e))
      (if (= (saved-len cid) -1) "dropped: closed, request not saved"
      (match (saved-buf cid)
        ((err why) (not-saved cid why))
        ((ok old)
          (let (left (drain store cid (string-append old (bytes->string (car (cdr e))))))
            (if (= (saved-len cid) -1) "subscribing"
            (if (< (limit-for left) (string-len left))
              (begin (tcp-send cid (err-reply "request too large")) (tcp-close cid)
                     (fs-delete (conn-path cid)) (map-delete! SAVED cid) (map-delete! GREW cid) "too large")
              (if (string=? left "")
                (begin (fs-delete (conn-path cid)) (map-delete! SAVED cid) (map-delete! GREW cid) "data")
                (match (fs-write (conn-path cid) left)
                  ((ok x) (begin (map-set! SAVED cid (string-len left)) (map-set! GREW cid (now-s)) "data"))
                  ((err why) (not-saved cid why)))))))))))))

  (define field-closed (lambda (e)
    (begin (fs-delete (conn-path (car e))) (map-delete! SAVED (car e)) (map-delete! GREW (car e)) (unwatch (car e)) "closed")))

  ; (field-tick name), from the serving file's on-tick: close every request
  ; that hasn't grown for IDLE-S
  (define field-tick (lambda (name)
    (if (string=? name "field-idle") (sweep-idle (map-keys GREW) (now-s))
      (if (string=? name "field-sub") (field-sub-tick name) "other"))))
  (define sweep-idle (lambda (ks t)
    (if (null? ks) "swept"
      (begin
        (match (map-get GREW (car ks))
          ((some g) (if (< IDLE-S (- t g)) (not-saved (car ks) (string-append "no bytes for " (num->str (- t g)) " s")) 0))
          ((none) 0))
        (sweep-idle (cdr ks) t)))))

  (define clear-conns (lambda (es i)
    (if (>= i (length es)) "cleared"
      (begin
        (match (list-get es i)
          ((dir-entry name dir) (fs-delete (conn-path name))))
        (clear-conns es (+ i 1))))))

  ; ── the node with a front door (0275 stage 2) ─────────────────────────
  ; (field-node-serve store addr root fdir): the store answers requests (field-request, by
  ; msg-request) and a door actor listens on addr (loopback) with today's line protocol, passing
  ; each whole request to it. root: the daemon's fs root (absolute); fdir: this field's directory
  ; under it. The start file defines on-request (field-request e), on-message (field-node-message
  ; e) and on-tick (field-tick n). The door's manifest grants tcp on addr only (no connect, at most
  ; DOOR-CONNS connections), message-server, a timer and its own code directory: no runtime (lux),
  ; no process, no store.
  (define DOOR-CONNS 128)
  ; 0 the door's actor, 1 its token, 2 the listen address
  (define DOOR (vector "" "" ""))
  (define door-manifest (lambda (root token addr)
    (string-append
      "name = \"field-door\"\nversion = \"0.1.0\"\npackage = \"built-in\"\n"
      "initial_state = \"start door.wisp\\nreport " (self) " " token "\"\n"
      ; its own file policy: under a node whose manifest restricts paths, the inherited list names
      ; the node's files, none of the door's own (0281)
      "[permission_policy.file_system]\ntype = \"restrict\"\n"
      "config = { read = true, write = false, allowed_paths = [\"/door.wisp\", \"/door.conf\"], write_paths = [], execute = false }\n"
      "[[handler]]\ntype = \"tcp\"\nallowed_connect = []\nallowed_listen = [\"" addr "\"]\nmax_connections = " (num->str DOOR-CONNS) "\n"
      ; messages from the node only (it takes "ready" and "seen" from its spawner, 0281)
      "[[handler]]\ntype = \"message-server\"\nsenders = [\"spawner\"]\n"
      "[[handler]]\ntype = \"timer\"\n"
      ; lifecycle keeps the node's monitor gate (it can only narrow): the door needs it to link, and
      ; when the node lacks it the door says so (door.wisp; tests/test-boot)
      "[[handler]]\ntype = \"lifecycle\"\n"
      ; no signing key and no process: a child without a block keeps its spawner's grant, the
      ; node's (its store key; df, which the store runs before keeping a blob) (lux, 12-05)
      "[[handler]]\ntype = \"wisp-crypto\"\nkeys = []\n"
      "[[handler]]\ntype = \"process\"\nallowed_programs = []\nmax_processes = 0\n"
      ; no runtime, stated (an absent policy grants none either: a control capability; 0337)
      "[permission_policy.runtime]\ntype = \"disallow\"\n"
      "[[handler]]\ntype = \"filesystem\"\npath = \"" root "/" (field-dir) "-door\"\n")))
  (define field-door-manifest (lambda (root token addr) (door-manifest root token addr)))
  (define field-node-serve (lambda (store addr root fdir)
    (match (fs-read-text (string-append fdir "/door.wisp"))
      ((err e) (err (string-append "can't read " fdir "/door.wisp")))
      ((ok src)
        (begin
          (field-start store)
          (vector-set! STORE 0 store)
          (msg-register)
          (field-subscribe-enable root addr fdir)
          (fs-mkdir (string-append (field-dir) "-door"))
          (fs-write (string-append (field-dir) "-door/door.wisp") src)
          ; where the door's node and address come from: a file written before it is spawned, not a
          ; message, which any local actor could send first (lux)
          (fs-write (string-append (field-dir) "-door/door.conf") (string-append (self) " " addr))
          (match (random-bytes 16)
            ((err e) (err "no randomness"))
            ((ok b)
              (let (token (substring (hmac-sha256 b "field-door") 0 32))
                (let (rel (fpath "sub/door.toml"))
                  (begin
                    (fs-write rel (door-manifest root token addr))
                    (let (r (spawn-actor (string-append root "/" rel)))
                      (begin
                        (fs-delete rel)
                        (match r
                          ((err e) (err "can't start the door"))
                          ((ok a) (begin (vector-set! DOOR 0 a) (vector-set! DOOR 1 token) (vector-set! DOOR 2 addr)
                                         (field-door-set! a) (ok a))))))))))))))))
  ; ── the node as a package (0290, wisp #168) ───────────────────────────
  ; (field-package-serve store addr package src): as field-node-serve, for a node started from a
  ; package (node.wisp): its door and forwarders run the same package's door.wisp and forwarder.wisp
  ; (under src; - for the package's root), from inline manifests, with no filesystem and no signing key; the door gets its
  ; node and address as start args, not door.conf. Nothing is written but the store.
  ; the door's inline manifest in package mode: no filesystem, no signing key, no process, no runtime,
  ; messages from the node only, every one stated (tests/test-children-grants). A package
  ; runs on the key handler (theater:simple/keys, wisp #178), where wisp-crypto doesn't exist: keys = []
  ; states it (an absent block means none there too, but each child states every capability: PLAN,
  ; lux); process is still inherited, so it says max_processes = 0 (0307)
  (define field-package-door-manifest (lambda (addr pkg src token)
    (string-append
      "name = \"field-door\"\nversion = \"0.1.0\"\npackage = \"" pkg "\"\n"
      "initial_state = \"start " (if (string=? src "-") "" (string-append src "/")) "door.wisp\\nreport " (self) " " token
        "\\narg node " (self) "\\narg addr " addr "\"\n"
      "[[handler]]\ntype = \"tcp\"\nallowed_connect = []\nallowed_listen = [\"" addr "\"]\nmax_connections = " (num->str DOOR-CONNS) "\n"
      "[[handler]]\ntype = \"message-server\"\nsenders = [\"spawner\"]\n"
      "[[handler]]\ntype = \"timer\"\n"
      "[[handler]]\ntype = \"lifecycle\"\n"
      "[[handler]]\ntype = \"keys\"\nkeys = []\n"
      "[[handler]]\ntype = \"process\"\nallowed_programs = []\nmax_processes = 0\n"
      ; no filesystem and no runtime (0337): with no filesystem block the door kept the node's
      ; handler and its grant, so it could read and write the store (fern, field-node docs/FIELD.md).
      ; The package needs no file, so its policy allows no path; the runtime is disallowed
      "[permission_policy.file_system]\ntype = \"restrict\"\n"
      "config = { read = false, write = false, execute = false, allowed_paths = [], write_paths = [] }\n"
      "[permission_policy.runtime]\ntype = \"disallow\"\n")))
  (define field-package-serve (lambda (store addr pkg src)
    (begin
      (field-start store)
      (vector-set! STORE 0 store)
      (msg-register)
      (field-subscribe-package addr pkg src)
      (match (random-bytes 16)
        ((err e) (err "no randomness"))
        ((ok b)
          (let (token (substring (hmac-sha256 b "field-door") 0 32))
            (match (spawn-actor (string-append "inline:" (field-package-door-manifest addr pkg src token)))
              ((err e) (err "can't start the door"))
              ((ok a) (begin (vector-set! DOOR 0 a) (vector-set! DOOR 1 token) (vector-set! DOOR 2 addr)
                             (field-door-set! a) (ok a))))))))))

  ; messages to the node: the door's start report (then it is told where to listen), and
  ; forwarders' "closed" (subscribe.wisp)
  (define field-node-message (lambda (e)
    (let (m (bytes->string (car e)))
      (if (string=? m (string-append "start ready " (vector-ref DOOR 0) " " (vector-ref DOOR 1)))
        "door started"
        ; the door didn't start (it couldn't link, say): said in the node's firings, and nothing
        ; listens on the address, so a deploy's check of it fails
        (let (f (string-append "start failed " (vector-ref DOOR 0) " "))
          (if (and (> (string-len m) (string-len f)) (string=? (substring m 0 (string-len f)) f))
            (string-append "the door failed to start: " m)
            (field-sub-message e)))))))

  ; (field-serve store listen-addr): recover, then listen (the node on TCP itself, as before 0275
  ; stage 2; field-node-serve puts a door in front instead).
  (define field-serve (lambda (store addr)
    (begin
      (field-start store)
      (fs-mkdir (fpath "conn"))
      (match (fs-list (fpath "conn")) ((ok es) (clear-conns es 0)) ((err e) "none"))
      (fs-write WATCHERS "")
      (set-interval "field-idle" 30000)
      (tcp-listen addr))))
)
