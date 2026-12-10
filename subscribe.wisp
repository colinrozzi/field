; subscribe.wisp — the node's subscribers and the forwarders it starts for its front door
; (experiment 0275 stage 2, doc/field-subscribe). Through the node's interface (server.wisp
; field-request):
;   subscribe <actor> <after|-> <prefixes|->   the node sends <actor> "seen <id>" after each admit,
;                                              one-way; a send that fails unsubscribes it (lux 4)
;   unsubscribe <actor>
;   forwarder <after|-> <prefixes|->           for the door's `sub`: the node checks the request
;                                              and the cap, spawns a forwarder (forwarder.wisp)
;                                              that reports to the door, and answers
;                                              "<actor> <token>"
; The node spawns and kills, but never requests: spawn-actor is a host call (lux 2). The door has
; no runtime handler, so a bug in its parser can't reach other actors (lux).
;
; Bounds (lux): MAX subscribers, forwarders not yet subscribed included; one that hasn't
; subscribed within PENDING-S is killed. Forwarders are ended with kill-actor (stop-actor holds its
; caller about 5 s). A forwarder's manifest grants message-server, a timer, tcp with no connect and
; only the door's listen address, and a directory holding only forwarder.wisp, whose sha256 is
; checked before every spawn; its token is random, and no randomness refuses. field/sub.log gets a
; line per forwarder that stops: "<s> sub closed at <seen id|-> : <timeout|closed|error|start>".
(module subscribe
  (provide field-after-ok? field-subscribe-enable field-subscribe-package field-subscribe-max field-sub-manifest field-sub-subscribe
           field-sub-unsubscribe field-sub-forwarder field-sub-message field-sub-notify field-sub-tick
           field-sub-count field-door-set!)
  (require paths "./paths.wisp")

  (define PENDING-S 5)
  (define MAX (vector 64))
  ; 0 enabled, 1 root, 2 the door's listen address, 3 forwarder source, 4 its sha256, 5 the
  ; forwarder's directory (absolute), 6 the manifests' directory (under the store's), 7 spawns,
  ; 8 the door's actor id
  ; 9 the package (package mode, 0290: "" in file mode), 10 the field's directory inside it
  (define EN (vector 0 "" "" "" "" "" "" 0 "" "" ""))
  ; subscribers: actor -> prefixes text; forwarders not yet subscribed: actor -> started-s;
  ; forwarders: actor -> token (for their "closed")
  (define SUBS (hash-map))
  (define PEND (hash-map))
  (define FWDS (hash-map))
  ; forwarders' subscriptions, for the sub the node sends once the door has handed it the
  ; connection: actor -> (list after prefixes)
  (define ARGS (hash-map))

  (define b-comma (string-ref "," 0))
  (define b-space (string-ref " " 0))
  (define split-from (lambda (s b i acc)
    (let (j (string-index s b i))
      (let (end (if (< j 0) (string-len s) j))
        (let (acc2 (if (< i end) (list-push acc (substring s i end)) acc))
          (if (< j 0) acc2 (split-from s b (+ j 1) acc2)))))))
  (define num->str (lambda (n)
    (if (< n 10) (substring "0123456789" n (+ n 1))
      (string-append (num->str (/ n 10)) (num->str (- n (* 10 (/ n 10))))))))
  (define has-sub (lambda (s pat i)
    (if (< (string-len s) (+ i (string-len pat))) 0
      (if (string=? (substring s i (+ i (string-len pat))) pat) 1 (has-sub s pat (+ i 1))))))
  (define not (lambda (b) (if b 0 1)))
  (define now-s (lambda () (s32 (/ (now) 1000u64))))
  (define reply (lambda (word payload) (string-append word " " (num->str (string-len payload)) "\n" payload)))
  (define ok-reply (lambda (p) (reply "ok" p)))
  (define err-reply (lambda (p) (reply "err" p)))

  (define field-subscribe-max (lambda (n) (begin (vector-set! MAX 0 n) n)))
  (define field-sub-count (lambda () (+ (length (map-keys SUBS)) (length (map-keys PEND)))))
  (define field-door-set! (lambda (id) (begin (vector-set! EN 8 id) id)))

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
  (define prefixes-text-ok? (lambda (t)
    (if (string=? t "-") 1
      (let (ps (split-from t b-comma 0 (list)))
        (if (< 16 (length ps)) 0 (prefixes-ok? ps))))))
  (define hex? (lambda (s i)
    (if (>= i (string-len s)) 1
      (let (c (s32 (string-ref s i)))
        (if (or (and (>= c 48) (<= c 57)) (and (>= c 97) (<= c 102))) (hex? s (+ i 1)) 0)))))
  ; after: - or a seen event this node holds (a typo must not mean "from the start", lux)
  (define after-ok? (lambda (a)
    (if (string=? a "-") 1
      (if (or (not (= (string-len a) 64)) (= (hex? a 0) 0)) 0
        (match (fs-read-text (fpath (string-append "events/" (substring a 0 2) "/" (substring a 2 64))))
          ; a seen event's scope is field/seen/<store> (store.wisp); one written before v0.1.30 has
          ; <dir>/seen/<store>, and stays a valid cursor (server2 holds thousands)
          ((ok t) (let (me (match (fs-read-text (fpath "node")) ((ok n) n) ((err e) "")))
                    (if (string=? me "") 0
                      (if (= (has-sub t (string-append "\nscope field/seen/" me "\n") 0) 1) 1
                        (has-sub t (string-append "\nscope " (fpath "seen/") me "\n") 0)))))
          ((err e) 0))))))
  ; the same check for pull, after and follow (server.wisp, 0293)
  (define field-after-ok? (lambda (a) (after-ok? a)))
  ; an actor id: 36 of hex and -
  (define actor-ok? (lambda (a) (if (= (string-len a) 36) (actor-chars? a 0) 0)))
  (define actor-chars? (lambda (a i)
    (if (>= i (string-len a)) 1
      (let (c (s32 (string-ref a i)))
        (if (or (= c 45) (and (>= c 48) (<= c 57)) (and (>= c 97) (<= c 102))) (actor-chars? a (+ i 1)) 0)))))

  ; (field-subscribe-enable root door-addr field-dir): where the forwarder's code comes from and
  ; goes; field-serve calls it
  ; (field-subscribe-package addr package src): package mode (0290). The forwarder's code is in the
  ; package (immutable), so nothing is written or checked; each is spawned from an inline manifest
  (define field-subscribe-package (lambda (addr pkg src)
    (begin
      (vector-set! EN 2 addr) (vector-set! EN 9 pkg) (vector-set! EN 10 src)
      (set-interval "field-sub" 1000)
      (vector-set! EN 0 1)
      (ok "subscribe enabled"))))
  (define field-subscribe-enable (lambda (root addr fdir)
    (match (fs-read-text (string-append fdir "/forwarder.wisp"))
      ((err e) (err (string-append "subscribe: can't read " fdir "/forwarder.wisp")))
      ((ok src)
        (let (fw (string-append (field-dir) "-forwarder"))
          (begin
            (fs-mkdir fw) (fs-mkdir (fpath "sub"))
            (vector-set! EN 1 root) (vector-set! EN 2 addr) (vector-set! EN 3 src) (vector-set! EN 4 (sha256 src))
            (vector-set! EN 5 (string-append root "/" fw)) (vector-set! EN 6 (fpath "sub"))
            (fs-write (string-append fw "/forwarder.wisp") src)
            (set-interval "field-sub" 1000)
            (vector-set! EN 0 1)
            (ok "subscribe enabled")))))))

  ; the forwarder's code as this field has it, rewritten whenever it differs (lux)
  (define code-ok (lambda ()
    (let (p (string-append (field-dir) "-forwarder/forwarder.wisp"))
      (match (fs-read-text p)
        ((ok t) (if (string=? (sha256 t) (vector-ref EN 4)) 1 (begin (fs-write p (vector-ref EN 3)) 1)))
        ((err e) (begin (fs-write p (vector-ref EN 3)) 1))))))

  ; a forwarder's manifest: it reports to the door, which hands it the connection. allowed_listen
  ; names the door's address because tcp-transfer checks the receiver's allowed_listen against an
  ; accepted connection; without the list it could listen anywhere
  (define manifest (lambda (token)
    (string-append
      "name = \"field-forwarder\"\nversion = \"0.1.0\"\npackage = \"built-in\"\n"
      "initial_state = \"start forwarder.wisp\\nreport " (self) " " token "\"\n"
      ; its own file policy: read its code, nothing else (the inherited list names the node's files)
      "[permission_policy.file_system]\ntype = \"restrict\"\n"
      "config = { read = true, write = false, allowed_paths = [\"/forwarder.wisp\"], write_paths = [], execute = false }\n"
      "[[handler]]\ntype = \"tcp\"\nallowed_connect = []\nallowed_listen = [\"" (vector-ref EN 2) "\"]\n"
      ; messages from the node only ("sub", "seen"; 0281)
      "[[handler]]\ntype = \"message-server\"\nsenders = [\"spawner\"]\n"
      "[[handler]]\ntype = \"timer\"\n"
      "[[handler]]\ntype = \"lifecycle\"\n"
      ; no signing key and no process: a child without a block keeps its spawner's grant, the
      ; node's (its store key; df, which the store runs before keeping a blob) (lux, 12-05)
      "[[handler]]\ntype = \"wisp-crypto\"\nkeys = []\n"
      "[[handler]]\ntype = \"process\"\nallowed_programs = []\nmax_processes = 0\n"
      ; no runtime, stated (an absent policy grants none either: a control capability; 0337)
      "[permission_policy.runtime]\ntype = \"disallow\"\n"
      "[[handler]]\ntype = \"filesystem\"\npath = \"" (vector-ref EN 5) "\"\n")))
  ; package mode: the same grants, no filesystem at all (its sources are the package's own; a policy
  ; that allows no path, every grant stated: tests/test-children-grants). keys = []
  ; through the key handler (theater:simple/keys, wisp #178), where wisp-crypto is gone: an absent
  ; block means none there too, but each child states every capability (PLAN, lux); process is still
  ; inherited, so its block says max_processes = 0 (0307)
  (define package-manifest (lambda (token)
    (string-append
      "name = \"field-forwarder\"\nversion = \"0.1.0\"\npackage = \"" (vector-ref EN 9) "\"\n"
      "initial_state = \"start " (if (string=? (vector-ref EN 10) "-") "" (string-append (vector-ref EN 10) "/")) "forwarder.wisp\\nreport " (self) " " token "\"\n"
      "[[handler]]\ntype = \"tcp\"\nallowed_connect = []\nallowed_listen = [\"" (vector-ref EN 2) "\"]\n"
      "[[handler]]\ntype = \"message-server\"\nsenders = [\"spawner\"]\n"
      "[[handler]]\ntype = \"timer\"\n"
      "[[handler]]\ntype = \"lifecycle\"\n"
      "[[handler]]\ntype = \"keys\"\nkeys = []\n"
      "[[handler]]\ntype = \"process\"\nallowed_programs = []\nmax_processes = 0\n"
      ; no filesystem and no runtime (0337): with no filesystem block a forwarder kept the node's
      ; handler and its grant (fern, field-node docs/FIELD.md); its policy allows no path
      "[permission_policy.file_system]\ntype = \"restrict\"\n"
      "config = { read = false, write = false, execute = false, allowed_paths = [], write_paths = [] }\n"
      "[permission_policy.runtime]\ntype = \"disallow\"\n")))
  (define field-sub-manifest (lambda (token) (if (string=? (vector-ref EN 9) "") (manifest token) (package-manifest token))))
  ; spawn a forwarder -> spawn-actor's result: from an inline manifest in package mode; in file mode
  ; from a manifest file, deleted once spawned, after checking the code it runs (lux)
  (define spawn-forwarder (lambda (token)
    (if (not (string=? (vector-ref EN 9) "")) (spawn-actor (string-append "inline:" (package-manifest token)))
      (begin
        (code-ok)
        (vector-set! EN 7 (+ (vector-ref EN 7) 1))
        (let (rel (string-append (vector-ref EN 6) "/f" (num->str (vector-ref EN 7)) ".toml"))
          (begin
            (fs-write rel (manifest token))
            (let (r (spawn-actor (string-append (vector-ref EN 1) "/" rel)))
              (begin (fs-delete rel) r))))))))
  (define new-token (lambda ()
    (match (random-bytes 16)
      ((ok b) (substring (hmac-sha256 b "field-sub") 0 32))
      ((err e) ""))))

  (define log-line (lambda (at why)
    (fs-append (fpath "sub.log") (string-append (num->str (now-s)) " sub closed at " at ": " why "\n"))))

  ; forwarder <after|-> <prefixes|-> -> "ok <actor> <token>" or err
  (define field-sub-forwarder (lambda (w)
    (if (= (vector-ref EN 0) 0) (err-reply "sub is not enabled on this node")
      (if (< (length w) 3) (err-reply "forwarder wants <after> <prefixes>")
        (if (= (prefixes-text-ok? (list-get w 2)) 0) (err-reply "sub takes up to 16 prefixes of a-z 0-9 / . _ -")
          (if (= (after-ok? (list-get w 1)) 0) (err-reply "unknown cursor")
            (if (<= (vector-ref MAX 0) (field-sub-count)) (err-reply "too many subscriptions")
              (let (token (new-token))
                (if (string=? token "") (err-reply "no randomness")
                  (match (spawn-forwarder token)
                    ((err e) (err-reply "can't start a forwarder"))
                    ((ok a) (begin (map-set! PEND a (now-s)) (map-set! FWDS a token)
                                   (map-set! ARGS a (list (list-get w 1) (list-get w 2)))
                                   (ok-reply (string-append a " " token))))))))))))))

  ; subscribe <actor> <after|-> <prefixes|->: a pending forwarder's subscription takes its slot
  (define field-sub-subscribe (lambda (w)
    (if (< (length w) 4) (err-reply "subscribe wants <actor> <after> <prefixes>")
      (let (a (list-get w 1))
        (if (= (actor-ok? a) 0) (err-reply "not an actor id")
          (if (= (prefixes-text-ok? (list-get w 3)) 0) (err-reply "subscribe takes up to 16 prefixes of a-z 0-9 / . _ -")
            (match (map-get SUBS a)
              ((some x) (ok-reply "subscribed"))
              ((none)
                (match (map-get PEND a)
                  ((some p) (begin (map-delete! PEND a) (map-set! SUBS a (list-get w 3)) (ok-reply "subscribed")))
                  ((none)
                    (if (<= (vector-ref MAX 0) (field-sub-count)) (err-reply "too many subscriptions")
                      (begin (map-set! SUBS a (list-get w 3)) (ok-reply "subscribed")))))))))))))
  (define field-sub-unsubscribe (lambda (w)
    (if (< (length w) 2) (err-reply "unsubscribe wants <actor>")
      (begin (map-delete! SUBS (list-get w 1)) (ok-reply "unsubscribed")))))

  ; after an admit that added seen event id: one-way notices; a failed send unsubscribes (lux 4)
  (define field-sub-notify (lambda (id) (notify (map-keys SUBS) (string-append "seen " id))))
  (define notify (lambda (as m)
    (if (null? as) "told"
      (begin
        (match (msg-send (car as) m) ((ok x) 0) ((err e) (begin (map-delete! SUBS (car as)) 0)))
        (notify (cdr as) m)))))

  ; Messages go between parent and child only: on server3 a service's message-server allows its
  ; children and nobody else (senders), and the door and forwarders are siblings (0281). So:
  ;   "start ready <fwd> <token>"  a forwarder's start report, to the node: tell the door
  ;                                "ready <fwd> <token>", and the door hands it the connection
  ;   "handed <fwd> <token>"       from the door (with the token from "ready", lux: on a daemon
  ;                                with no senders rule anyone could send it): send the forwarder
  ;                                "sub <node> <token> <after> <prefixes>"
  ;   "closed <fwd> <token> <at|-> <why>"  a forwarder that is done
  (define field-sub-message (lambda (e)
    (let (w (split-from (bytes->string (car e)) b-space 0 (list)))
      (if (and (= (length w) 4) (string=? (list-get w 0) "start") (string=? (list-get w 1) "ready"))
        (match (map-get FWDS (list-get w 2))
          ((none) "ignored: not a forwarder")
          ((some tok) (if (not (string=? tok (list-get w 3))) "ignored: wrong token"
                        (begin (msg-send (vector-ref EN 8) (string-append "ready " (list-get w 2) " " tok)) "ready"))))
      (if (and (= (length w) 3) (string=? (list-get w 0) "handed"))
        (let (a (list-get w 1))
          (match (map-get ARGS a)
            ((none) "ignored: not a forwarder")
            ((some ap) (match (map-get FWDS a)
              ((none) "ignored")
              ((some tok) (if (not (string=? tok (list-get w 2))) "ignored: wrong token" (begin (map-delete! ARGS a)
                                 (msg-send a (string-append "sub " (self) " " tok " " (list-get ap 0) " " (list-get ap 1)))
                                 "handed")))))))
      (if (and (= (length w) 5) (string=? (list-get w 0) "closed"))
        (let (a (list-get w 1))
          (match (map-get FWDS a)
            ((none) "ignored: not a forwarder")
            ((some tok)
              (if (not (string=? tok (list-get w 2))) "ignored: wrong token"
                (let (at (list-get w 3)) (let (why (list-get w 4))
                  (begin
                    (map-delete! FWDS a) (map-delete! SUBS a) (map-delete! PEND a) (map-delete! ARGS a) (kill-actor a)
                    (log-line (if (or (string=? at "-") (and (= (string-len at) 64) (= (hex? at 0) 1))) at "?")
                              (if (or (string=? why "timeout") (string=? why "closed")) why "error"))
                    "closed")))))))
        "ignored"))))))

  ; (field-sub-tick name): kill forwarders that haven't subscribed within PENDING-S
  (define field-sub-tick (lambda (name)
    (if (string=? name "field-sub") (sweep (map-keys PEND) (now-s)) "other")))
  (define sweep (lambda (as t)
    (if (null? as) "swept"
      (begin
        (match (map-get PEND (car as))
          ((some p) (if (< PENDING-S (- t p))
                      (begin (map-delete! PEND (car as)) (map-delete! FWDS (car as)) (map-delete! ARGS (car as)) (kill-actor (car as)) (log-line "-" "start") 0) 0))
          ((none) 0))
        (sweep (cdr as) t)))))
)
