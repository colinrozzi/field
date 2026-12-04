; subscribe.wisp — the node's side of `sub` (experiment 0275, doc/field-subscribe): live pushes
; that never hold the node up. Opt-in: a start file that wants it calls, after field-serve,
;   (require subscribe ".../subscribe.wisp")
;   (field-subscribe-enable ROOT ADDR FIELD)   ; the daemon's fs root (absolute), the node's
;                                              ; listen address, the field's directory under ROOT
;   (define on-message (lambda (e) (field-sub-message e)))
; and routes on-tick through field-tick (server.wisp) as before. Without it, sub gets err.
;
;   sub <after|-> <prefixes|->   after: a seen id this node holds, or - for the start;
;                                prefixes: up to 16 comma-joined, each [a-z0-9/._-]{1,128}
; The node checks the request, spawns a forwarder (forwarder.wisp), and once it reports
; "start ready" hands it the connection (tcp-transfer); from then on it only sends that
; forwarder "seen" after each admit, a one-way message. The forwarder pulls from this node and
; writes to its subscriber (forwarder.wisp says what), so nothing a subscriber does can make the
; node wait. private/ never goes out: the forwarder reads only what pull serves.
;
; Forwarders are ended with kill-actor: stop-actor holds its caller about 5 s (a graceful stop
; timing out), which held the node up each time a subscriber left; kill-actor returns at once.
; Bounds (lux): at most 64 forwarders ((field-subscribe-max n) to change it), pending ones included; a pending one that hasn't
; reported in PENDING-S is stopped and its connection closed; one sub per connection (bytes after
; it are dropped). The forwarder's manifest grants only tcp (the node's address alone), messages,
; a timer, and a directory holding only forwarder.wisp (each manifest is deleted once spawned), whose sha256 is checked against this
; field's before every spawn. Each forwarder that stops leaves one line in field/sub.log:
;   <s> sub <peer> closed at <seen id|-> : <timeout|closed|error|start>
(module subscribe
  (provide field-subscribe-enable field-subscribe-max field-sub-manifest field-sub-request field-sub-message field-sub-notify field-sub-tick field-sub-count)
  (require paths "./paths.wisp")

  (define MAX (vector 64))   ; forwarders, pending ones included (lux); field-subscribe-max sets it
  (define MAX-PREFIXES 16)
  (define PENDING-S 5)

  ; 0 enabled (0/1), 1 root, 2 node address, 3 forwarder source, 4 its sha256, 5 the forwarder's
  ; directory (absolute), 6 the manifests' directory (under the store's, node only), 7 spawns
  (define EN (vector 0 "" "" "" "" "" "" 0))
  ; live forwarders: actor -> token; pending: actor -> (list cid token started-s after prefixes peer)
  (define LIVE (hash-map))
  (define PEND (hash-map))

  (define b-comma (string-ref "," 0))
  (define split-from (lambda (s b i acc)
    (let (j (string-index s b i))
      (let (end (if (< j 0) (string-len s) j))
        (let (acc2 (if (< i end) (list-push acc (substring s i end)) acc))
          (if (< j 0) acc2 (split-from s b (+ j 1) acc2)))))))
  (define num->str (lambda (n)
    (if (< n 10) (substring "0123456789" n (+ n 1))
      (string-append (num->str (/ n 10)) (num->str (- n (* 10 (/ n 10))))))))
  (define has-prefix (lambda (s p)
    (if (< (string-len s) (string-len p)) 0 (string=? (substring s 0 (string-len p)) p))))
  (define now-s (lambda () (s32 (/ (now) 1000u64))))
  (define now-ms (lambda () (num->str (now-s))))   ; seconds: u64->string isn't bound in a module

  (define field-subscribe-max (lambda (n) (begin (vector-set! MAX 0 n) n)))
  (define field-sub-count (lambda () (+ (length (map-keys LIVE)) (length (map-keys PEND)))))

  ; a prefix: 1 to 128 of a-z 0-9 / . _ -
  (define prefix-char? (lambda (c)
    (if (and (>= c 97) (<= c 122)) 1
      (if (and (>= c 48) (<= c 57)) 1
        (if (or (= c 47) (= c 46) (= c 95) (= c 45)) 1 0)))))
  (define prefix-chars? (lambda (s i)
    (if (>= i (string-len s)) 1 (if (= (prefix-char? (s32 (string-ref s i))) 0) 0 (prefix-chars? s (+ i 1))))))
  (define prefixes-ok? (lambda (ps)
    (if (null? ps) 1
      (let (p (car ps))
        (if (or (< (string-len p) 1) (< 128 (string-len p)) (= (prefix-chars? p 0) 0)) 0 (prefixes-ok? (cdr ps)))))))
  (define hex? (lambda (s i)
    (if (>= i (string-len s)) 1
      (let (c (s32 (string-ref s i)))
        (if (or (and (>= c 48) (<= c 57)) (and (>= c 97) (<= c 102))) (hex? s (+ i 1)) 0)))))
  ; after: - or a seen event this node holds (a typo must not mean "from the start", lux)
  (define after-ok? (lambda (a)
    (if (string=? a "-") 1
      (if (or (not (= (string-len a) 64)) (= (hex? a 0) 0)) 0
        (match (fs-read-text (fpath (string-append "events/" (substring a 0 2) "/" (substring a 2 64))))
          ((ok t) (if (= (has-sub t "\nscope field/seen/" 0) 1) 1 0))
          ((err e) 0))))))
  (define not (lambda (b) (if b 0 1)))
  (define has-sub (lambda (s pat i)
    (if (< (string-len s) (+ i (string-len pat))) 0
      (if (string=? (substring s i (+ i (string-len pat))) pat) 1 (has-sub s pat (+ i 1))))))

  ; (field-subscribe-enable root addr field-dir): where the forwarder's code comes from and goes
  (define field-subscribe-enable (lambda (root addr fdir)
    (match (fs-read-text (string-append fdir "/forwarder.wisp"))
      ((err e) (err (string-append "subscribe: can't read " fdir "/forwarder.wisp")))
      ((ok src)
        (let (fw (string-append (field-dir) "-forwarder"))
          (begin
            (fs-mkdir fw) (fs-mkdir (fpath "sub"))
            (vector-set! EN 1 root) (vector-set! EN 2 addr) (vector-set! EN 3 src)
            (vector-set! EN 4 (sha256 src))
            (vector-set! EN 5 (string-append root "/" fw))
            (vector-set! EN 6 (fpath "sub"))
            (fs-write (string-append fw "/forwarder.wisp") src)
            (msg-register)
            (set-interval "field-sub" 1000)
            (vector-set! EN 0 1)
            (ok "subscribe enabled")))))))

  ; the forwarder's code, as this field has it: rewritten whenever it differs (lux), since every
  ; forwarder can write the directory it runs from
  (define code-ok (lambda ()
    (let (p (string-append (field-dir) "-forwarder/forwarder.wisp"))
      (match (fs-read-text p)
        ((ok t) (if (string=? (sha256 t) (vector-ref EN 4)) 1 (begin (fs-write p (vector-ref EN 3)) 1)))
        ((err e) (begin (fs-write p (vector-ref EN 3)) 1))))))

  ; the manifest a forwarder gets, for a test to check what it grants
  (define field-sub-manifest (lambda (token) (manifest token)))
  (define manifest (lambda (token)
    (string-append
      "name = \"field-forwarder\"\nversion = \"0.1.0\"\npackage = \"built-in\"\n"
      "initial_state = \"start forwarder.wisp\\nreport " (self) " " token "\"\n"
      "[[handler]]\ntype = \"tcp\"\n"
      ; allowed_listen too: tcp-transfer checks the receiver's allowed_listen against an accepted
      ; connection, and without the list the forwarder could listen anywhere (lux asked, 12-03)
      "allowed_connect = [\"" (vector-ref EN 2) "\"]\nallowed_listen = [\"" (vector-ref EN 2) "\"]\n"
      "[[handler]]\ntype = \"message-server\"\n"
      "[[handler]]\ntype = \"timer\"\n"
      "[[handler]]\ntype = \"filesystem\"\npath = \"" (vector-ref EN 5) "\"\n")))

  (define log-line (lambda (peer at why)
    (fs-append (fpath "sub.log") (string-append (now-ms) " sub " peer " closed at " at ": " why "\n"))))

  ; (field-sub-request cid words) -> (ok "pending") once a forwarder is spawned for cid, or (err why)
  (define field-sub-request (lambda (cid w)
    (if (= (vector-ref EN 0) 0) (err "sub is not enabled on this node")
      (if (< (length w) 3) (err "sub wants <after> <prefixes>")
        (let (ps (if (string=? (list-get w 2) "-") (list) (split-from (list-get w 2) b-comma 0 (list))))
          (if (< MAX-PREFIXES (length ps)) (err "sub takes at most 16 prefixes")
            (if (= (prefixes-ok? ps) 0) (err "a prefix is 1 to 128 of a-z 0-9 / . _ -")
              (if (= (after-ok? (list-get w 1)) 0) (err "unknown cursor")
                (if (<= (vector-ref MAX 0) (field-sub-count)) (err "too many subscriptions")
                  (begin
                    (code-ok)
                    (vector-set! EN 7 (+ (vector-ref EN 7) 1))
                    (let (token (new-token cid))
                     (if (string=? token "") (err "no randomness")
                      (let (mp (string-append (vector-ref EN 1) "/" (vector-ref EN 6) "/f" (num->str (vector-ref EN 7)) ".toml"))
                        (begin
                          (fs-write (string-append (vector-ref EN 6) "/f" (num->str (vector-ref EN 7)) ".toml") (manifest token))
                          (match (let (r (spawn-actor mp)) (begin (fs-delete (string-append (vector-ref EN 6) "/f" (num->str (vector-ref EN 7)) ".toml")) r))
                            ((err e) (err "can't start a forwarder"))
                            ((ok a)
                              (begin
                                (map-set! PEND a (list cid token (now-s) (list-get w 1) (list-get w 2)
                                                       (match (tcp-peer cid) ((ok p) p) ((err e) "?"))))
                                (ok "pending"))))))))))))))))))

  ; a forwarder's token: from random-bytes (lux), so no other local process can guess it; "" if
  ; there is no randomness
  (define new-token (lambda (cid)
    (match (random-bytes 16)
      ((ok b) (substring (hmac-sha256 b (string-append "field-sub " cid)) 0 32))
      ((err e) ""))))   ; no randomness: the sub is refused, never a guessable token (lux)

  (define drop-pending (lambda (a why)
    (match (map-get PEND a)
      ((some p) (begin (map-delete! PEND a) (tcp-close (list-get p 0)) (kill-actor a)
                       (log-line (list-get p 5) "-" why) why))
      ((none) "none"))))

  ; messages from forwarders: start reports, then each one's closing
  (define field-sub-message (lambda (e)
    (let (w (split-from (bytes->string (car e)) (string-ref " " 0) 0 (list)))
      (if (< (length w) 3) "ignored"
        (let (a (list-get w 2))
          (if (and (string=? (list-get w 0) "start") (string=? (list-get w 1) "ready"))
            (match (map-get PEND a)
              ((none) "ignored: not pending")
              ((some p)
                (if (or (< (length w) 4) (not (string=? (list-get w 3) (list-get p 1)))) "ignored: wrong token"
                  (begin
                    (map-delete! PEND a)
                    (match (tcp-transfer (list-get p 0) a)
                      ((err x) (begin (tcp-close (list-get p 0)) (kill-actor a) (log-line (list-get p 5) "-" "start") "transfer failed"))
                      ((ok x)
                        (begin
                          (map-set! LIVE a (list (list-get p 1) (list-get p 5)))
                          (msg-send a (string-append "sub " (self) " " (vector-ref EN 2) " " (list-get p 1) " "
                                                     (list-get p 3) " " (list-get p 4)))
                          "subscribed")))))))
            (if (and (string=? (list-get w 0) "start") (string=? (list-get w 1) "failed"))
              (match (map-get PEND a)
                ((some p) (if (and (< 3 (length w)) (string=? (list-get w 3) (list-get p 1))) (drop-pending a "start") "ignored: wrong token"))
                ((none) "ignored"))
              ; closed <actor> <token> <at|-> <why>
              (if (and (string=? (list-get w 0) "closed") (< 4 (length w)))
                (let (a (list-get w 1))
                  (match (map-get LIVE a)
                    ((none) "ignored: not live")
                    ((some l)
                      (if (not (string=? (list-get w 2) (list-get l 0))) "ignored: wrong token"
                        (let (at (list-get w 3)) (let (why (list-get w 4))
                          (begin
                            (map-delete! LIVE a) (kill-actor a)
                            (log-line (list-get l 1)
                                      (if (or (string=? at "-") (and (= (string-len at) 64) (= (hex? at 0) 1))) at "?")
                                      (if (or (string=? why "timeout") (string=? why "closed")) why "error"))
                            "closed")))))))
                "ignored"))))))))

  ; after an admit that added a seen event: wake every live forwarder (one-way; never waits)
  (define field-sub-notify (lambda ()
    (if (= (vector-ref EN 0) 0) "off" (wake (map-keys LIVE)))))
  (define wake (lambda (as) (if (null? as) "woken" (begin (msg-send (car as) "seen") (wake (cdr as))))))

  ; (field-sub-tick name): stop forwarders that haven't reported within PENDING-S
  (define field-sub-tick (lambda (name)
    (if (string=? name "field-sub") (sweep (map-keys PEND) (now-s)) "other")))
  (define sweep (lambda (as t)
    (if (null? as) "swept"
      (begin
        (match (map-get PEND (car as))
          ((some p) (if (< PENDING-S (- t (list-get p 2))) (drop-pending (car as) "start") 0))
          ((none) 0))
        (sweep (cdr as) t)))))
)
