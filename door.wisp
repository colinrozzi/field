; door.wisp — the node's TCP front door (experiment 0275 stage 2, doc/field-subscribe). Its own
; actor, started by field-node-serve (server.wisp), which writes its node and address to door.conf
; in the door's own directory first. It
; listens on addr (loopback; the gate stays the only way in from outside), frames each
; connection's bytes into whole requests in the line protocol, and passes each to the node with
; msg-request, writing back the reply. It parses nothing else: every check is the node's (lux 1).
;   sub <after> <prefixes>  asks the node for a forwarder ("forwarder ..."); once the node says it
;                           is "ready", hands it the connection (tcp-transfer) and tells the node
;                           "handed", and the node sends the forwarder its sub
;   watch                   the door subscribes itself once; each "seen <id>" goes to every
;                           watching connection as an unasked "ok 64\n<id>"
; Bounds (lux): a connection whose unanswered bytes exceed MAX-REQUEST (MAX-BLOB + 200 for a
; put-blob) is answered "request too large" and closed, never forwarded; Theater's max_connections
; in the door's manifest caps the connections. Its manifest has no runtime: it can't spawn, stop or
; kill anything.
(event-buffer 64)
(msg-register)
(tcp-set-write-timeout 10000)

(define MAX-REQUEST 20000)
(define MAX-BLOB 2097152)
; 0 the node's actor, 1 the listen address, 2 watching (0/1 subscribed)
(define D (vector "" "" 0))
; listen, and until it binds try again every second: the door from before a node restart holds the
; address until its link stops it, a moment after the new node spawns this one
(define listen (lambda ()
  (match (tcp-listen (vector-ref D 1))
    ((ok l) (begin (clear-interval "listen") "listening"))
    ((err e) (begin (set-interval "listen" 1000) e)))))
(define on-tick (lambda (name) (if (string=? name "listen") (listen) "other")))
; connection -> its unanswered bytes; HANDED: connections given to a forwarder (their bytes are
; dropped; a sentinel in BUF would mix a number into string comparisons)
(define BUF (hash-map))
(define HANDED (hash-map))
; forwarders not yet started: actor -> (list cid token after prefixes)
(define PEND (hash-map))
(define WATCH (hash-map))

(define b-nl (string-ref "\n" 0))
(define b-space (string-ref " " 0))
(define split-from (lambda (s b i acc)
  (let (j (string-index s b i))
    (let (end (if (< j 0) (string-len s) j))
      (let (acc2 (if (< i end) (list-push acc (substring s i end)) acc))
        (if (< j 0) acc2 (split-from s b (+ j 1) acc2)))))))
(define num->str (lambda (n)
  (if (< n 10) (substring "0123456789" n (+ n 1))
    (string-append (num->str (/ n 10)) (num->str (- n (* 10 (/ n 10))))))))
(define digits-from (lambda (s i acc)
  (if (= i (string-len s)) acc
    (let (d (- (s32 (string-ref s i)) 48))
      (if (or (< d 0) (< 9 d)) -1 (digits-from s (+ i 1) (+ (* acc 10) d)))))))
(define str->num (lambda (s) (if (or (= (string-len s) 0) (< 9 (string-len s))) -1 (digits-from s 0 0))))
(define has-prefix (lambda (s p)
  (if (< (string-len s) (string-len p)) 0 (string=? (substring s 0 (string-len p)) p))))
(define reply (lambda (word p) (string-append word " " (num->str (string-len p)) "\n" p)))
(define not (lambda (b) (if b 0 1)))

; one request to the node -> its reply text (an empty answer, which only a failure gives, is
; turned into an err so the client isn't left waiting)
(define ask (lambda (text)
  (match (msg-request (vector-ref D 0) text)
    ((ok b) (let (r (bytes->string b)) (if (string=? r "") (reply "err" "the node gave no answer") r)))
    ((err e) (reply "err" "the node is unreachable")))))

(define close-conn (lambda (cid) (begin (map-delete! BUF cid) (map-delete! HANDED cid) (map-delete! WATCH cid) (tcp-close cid) "closed")))

; sub on cid: ask the node for a forwarder; the connection waits for its start report
(define sub (lambda (cid w)
  (if (< (length w) 3) (begin (tcp-send cid (reply "err" "sub wants <after> <prefixes>")) "refused")
    (let (r (ask (string-append "forwarder " (list-get w 1) " " (list-get w 2) "\n")))
      (if (= (has-prefix r "ok ") 0) (begin (tcp-send cid r) "refused")
        (let (j (string-index r b-nl 0))
          (let (aw (split-from (substring r (+ j 1) (string-len r)) b-space 0 (list)))
            (if (< (length aw) 2) (begin (tcp-send cid (reply "err" "no forwarder")) "refused")
              (begin
                (map-set! HANDED cid 1)
                (map-set! PEND (list-get aw 0) (list cid (list-get aw 1) (list-get w 1) (list-get w 2)))
                "pending")))))))))

; handle every whole request in buf -> what is left ("" once the connection is closed or handed on)
(define drain (lambda (cid buf)
  (let (j (string-index buf b-nl 0))
    (if (< j 0) buf
      (let (w (split-from (substring buf 0 j) b-space 0 (list)))
        (let (rest (substring buf (+ j 1) (string-len buf)))
          (if (null? w) (drain cid rest)
            (let (verb (list-get w 0))
              (if (or (string=? verb "admit") (string=? verb "put-blob"))
                (let (n (if (< (length w) 3) -1 (str->num (list-get w 2))))
                  (if (< n 0) (begin (tcp-send cid (reply "err" (string-append verb " wants <name> <len>"))) (drain cid rest))
                    (if (< (if (string=? verb "admit") MAX-REQUEST MAX-BLOB) n)
                      (begin (tcp-send cid (reply "err" "request too large")) (close-conn cid) "")
                      (if (< (string-len rest) n) buf
                        (begin
                          (tcp-send cid (ask (string-append (substring buf 0 j) "\n" (substring rest 0 n))))
                          (drain cid (substring rest n (string-len rest))))))))
                (if (string=? verb "sub") (begin (sub cid w) "")
                  (if (string=? verb "watch")
                    (begin
                      (if (= (vector-ref D 2) 0)
                        (begin (ask (string-append "subscribe " (self) " - -\n")) (vector-set! D 2 1)) 0)
                      (map-set! WATCH cid 1)
                      (tcp-send cid (ask "head\n"))
                      (drain cid rest))
                    (begin (tcp-send cid (ask (string-append (substring buf 0 j) "\n"))) (drain cid rest)))))))))))))

(define handed? (lambda (cid) (match (map-get HANDED cid) ((some x) 1) ((none) 0))))
(define limit-for (lambda (buf) (if (= (has-prefix buf "put-blob ") 1) (+ MAX-BLOB 200) MAX-REQUEST)))

(define on-connection (lambda (cid) (begin (tcp-activate cid) (tcp-set-active cid "active") (map-set! BUF cid "") "connected")))
(define on-data (lambda (e)
  (let (cid (car e))
    (match (map-get BUF cid)
      ((none) "dropped")
      ((some old)
        (if (= (handed? cid) 1) "dropped: a forwarder's"
          (let (left (drain cid (string-append old (bytes->string (car (cdr e))))))
            (if (= (handed? cid) 1) "handed on"
              (if (< (limit-for left) (string-len left))
                (begin (tcp-send cid (reply "err" "request too large")) (close-conn cid) "too large")
                (begin (map-set! BUF cid left) "data"))))))))))
(define on-close (lambda (e) (begin (map-delete! BUF (car e)) (map-delete! WATCH (car e)) "closed")))

; a watcher whose write fails (gone, or slower than the 10 s write timeout) is dropped, so it holds
; the door up at most once (lux); watch retires once its users subscribe instead
(define tell-watchers (lambda (cs m)
  (if (null? cs) "told"
    (begin
      (match (tcp-send (car cs) m) ((ok x) 0) ((err e) (close-conn (car cs))))
      (tell-watchers (cdr cs) m)))))
(define on-message (lambda (e)
  (let (m (bytes->string (car e)))
    (let (w (split-from m b-space 0 (list)))
        (if (and (= (length w) 2) (string=? (list-get w 0) "seen"))
          (tell-watchers (map-keys WATCH) (reply "ok" (list-get w 1)))
          ; "ready <forwarder> <token>" from the node (its spawner, the only actor whose messages a
          ; door takes on server3): hand the forwarder its connection, then tell the node, which
          ; sends the forwarder its sub. The door never messages a forwarder: they are siblings,
          ; and a per-service manifest's senders lets an actor take messages only from its own
          ; spawner and children (0281)
          (if (and (= (length w) 3) (string=? (list-get w 0) "ready"))
            (match (map-get PEND (list-get w 1))
              ((none) "ignored")
              ((some p)
                (if (not (string=? (list-get w 2) (list-get p 1))) "ignored: wrong token"
                  (begin
                    (map-delete! PEND (list-get w 1))
                    (match (tcp-transfer (list-get p 0) (list-get w 1))
                      ((err x) (close-conn (list-get p 0)))
                      ((ok x)
                        (begin
                          (map-delete! BUF (list-get p 0)) (map-delete! HANDED (list-get p 0))
                          (msg-send (vector-ref D 0) (string-append "handed " (list-get w 1) " " (list-get w 2)))
                          "handed")))))))
            "ignored"))))))

; start: the node and address from door.conf in this door's own directory, written by the node
; before it spawned the door ("<node actor> <addr>"), not from a message, which any local actor
; could send first (lux); then listen
; A door started from a package (0290) has no filesystem: its node and address are start args, read
; only when there is no door.conf (start-arg exists from wisp v0.1.56; file mode never calls it)
(let (w (split-from (match (fs-read-text "door.conf") ((ok t) t)
                      ((err e) (string-append (start-arg "node") " " (start-arg "addr")))) b-space 0 (list)))
  (if (< (length w) 2) "no door.conf"
    ; linked to the node, the door ends when it does: Theater doesn't stop a parent's children, and a
    ; door left from before a node restart would hold the address its successor needs (lux, 0281).
    ; A link needs the lifecycle gate (lifecycle monitor = true in the node's manifest; a child keeps
    ; it): refused, the door doesn't start, so the node says it can't start its door (server3, 12-05)
    (begin (vector-set! D 0 (list-get w 0)) (vector-set! D 1 (list-get w 1))
      (match (link (list-get w 0))
        ((err e) (error (string-append "the door can't link to its node (" e "): its manifest needs lifecycle monitor = true")))
        ((ok v) (listen))))))
