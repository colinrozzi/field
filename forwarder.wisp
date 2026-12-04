; forwarder.wisp — one subscription's forwarder (experiment 0275, doc/field-subscribe). The node
; (subscribe.wisp) spawns one per `sub` request and hands it that connection; from then on the
; node only sends it one-way messages, so a slow or dead subscriber never holds the node up.
;
; It reads the node the way any client does, with `pull` on the node's own address (no
; filesystem view of the store: its only directory holds this file), so private/ stays out by
; construction. On each wake it pulls from its cursor and writes, in order:
;   ev <id> <scope> <kind> <len>\n<event file>     one per event under its prefixes
;   at <seen id>\n                                 after each page: resume after this
; A subscriber that reconnects sends `sub <its last at>`; frames since that `at` may come again
; (admit takes a repeat as a no-op), none are skipped. The stream never skips: when a write
; fails or takes over 10 s, the forwarder tells the node and stops, and the subscriber resumes.
;
; Messages it takes (a message doesn't say who sent it; the first sub carries the node's token):
;   sub <node actor> <node addr> <token> <after|-> <prefixes|->   once, after the handoff
;   seen                                                          a wake: pull and write
; and sends the node "closed <self> <token> <at|-> <why>", why one of timeout closed error.
(event-buffer 16)
(msg-register)
(tcp-set-write-timeout 10000)
(tcp-set-read-timeout 10000)

; 0 the subscriber's connection, 1 the node's actor, 2 the node's address, 3 the token,
; 4 the cursor ("" = from the start), 5 the prefixes (a list; empty = all), 6 state:
; 0 waiting for sub, 1 running, 2 pumping, 3 done; 7 the connection to the node ("" = none)
(define S (vector "" "" "" "" "" (list) 0 ""))

(define b-nl (string-ref "\n" 0))
(define b-space (string-ref " " 0))
(define b-comma (string-ref "," 0))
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
(define has-prefix (lambda (s p)
  (if (< (string-len s) (string-len p)) 0 (string=? (substring s 0 (string-len p)) p))))
(define has-sub (lambda (s pat i)
  (if (< (string-len s) (+ i (string-len pat))) 0
    (if (string=? (substring s i (+ i (string-len pat))) pat) 1 (has-sub s pat (+ i 1))))))
(define any-prefix (lambda (scope ps)
  (if (null? ps) 0 (if (= (has-prefix scope (car ps)) 1) 1 (any-prefix scope (cdr ps))))))
(define wanted? (lambda (scope ps) (if (null? ps) 1 (any-prefix scope ps))))

; stop for good: tell the node (which stops this actor) and close both connections
(define finish (lambda (why)
  (if (= (vector-ref S 6) 3) "done"
    (begin
      (vector-set! S 6 3)
      (msg-send (vector-ref S 1) (string-append "closed " (self) " " (vector-ref S 3) " "
                                   (if (string=? (vector-ref S 4) "") "-" (vector-ref S 4)) " " why))
      (if (string=? (vector-ref S 7) "") 0 (tcp-close (vector-ref S 7)))
      (if (string=? (vector-ref S 0) "") 0 (tcp-close (vector-ref S 0)))
      why))))
; a failed write's reason, as one of the fixed words the node logs (never the peer's text)
(define why-of (lambda (e)
  (if (= (has-sub e "time" 0) 1) "timeout"
    (if (or (= (has-sub e "closed" 0) 1) (= (has-sub e "reset" 0) 1) (= (has-sub e "broken" 0) 1)) "closed" "error"))))
(define write (lambda (text)
  (match (tcp-send (vector-ref S 0) text) ((ok x) "") ((err e) (why-of e)))))

; one request to the node -> (list 1 payload) or (list 0 why)
(define recv-more (lambda (conn buf need tries)
  (if (>= (string-len buf) need) buf
    (if (= tries 0) buf
      (match (tcp-receive conn 65536)
        ((ok bs) (if (= (length bs) 0) buf (recv-more conn (string-append buf (bytes->string bs)) need (- tries 1))))
        ((err e) buf))))))
(define recv-line (lambda (conn buf tries)
  (if (>= (string-index buf b-nl 0) 0) buf
    (if (= tries 0) buf
      (match (tcp-receive conn 65536)
        ((ok bs) (if (= (length bs) 0) buf (recv-line conn (string-append buf (bytes->string bs)) (- tries 1))))
        ((err e) buf))))))
(define node-conn (lambda ()
  (if (string=? (vector-ref S 7) "")
    (match (tcp-connect (vector-ref S 2))
      ((ok c) (begin (vector-set! S 7 c) c))
      ((err e) ""))
    (vector-ref S 7))))
(define ask (lambda (text)
  (let (conn (node-conn))
    (if (string=? conn "") (list 0 "no node")
      (match (tcp-send conn text)
        ((err e) (list 0 "no node"))
        ((ok x)
          (let (buf (recv-line conn "" 64))
            (let (j (string-index buf b-nl 0))
              (if (< j 0) (list 0 "no reply")
                (let (head (split-from (substring buf 0 j) b-space 0 (list)))
                  (let (n (if (< (length head) 2) -1 (digits-from (list-get head 1) 0 0)))
                    (if (< n 0) (list 0 "bad reply")
                      (let (all (recv-more conn buf (+ (+ j 1) n) 4096))
                        (if (< (string-len all) (+ (+ j 1) n)) (list 0 "short reply")
                          (list (if (string=? (list-get head 0) "ok") 1 0)
                                (substring all (+ j 1) (+ (+ j 1) n)))))))))))))))))

; write the page's records (from i in body) that are wanted -> "" or why a write failed
(define frames (lambda (body i)
  (if (>= i (string-len body)) ""
    (let (j (string-index body b-nl i))
      (if (< j 0) "error"
        (let (w (split-from (substring body i j) b-space 0 (list)))
          (let (n (if (< (length w) 4) -1 (digits-from (list-get w 3) 0 0)))
            (if (or (< n 0) (< (string-len body) (+ (+ j 1) n))) "error"
              (let (r (if (= (wanted? (list-get w 1) (vector-ref S 5)) 1)
                        (write (string-append "ev " (substring body i j) "\n" (substring body (+ j 1) (+ (+ j 1) n))))
                        ""))
                (if (string=? r "") (frames body (+ (+ j 1) n)) r))))))))))

; pull pages from the cursor until the node has no more -> "idle", or finish's why
(define pump-pages (lambda (pages)
  (let (r (ask (string-append "pull " (if (string=? (vector-ref S 4) "") "-" (vector-ref S 4)) "\n")))
    (if (= (list-get r 0) 0) (finish "error")
      (let (p (list-get r 1))
        (let (j (string-index p b-nl 0))
          (let (head (split-from (substring p 0 (if (< j 0) (string-len p) j)) b-space 0 (list)))
            (if (< (length head) 2) (finish "error")
              (let (cursor (list-get head 0))
                (let (more (list-get head 1))
                  (let (f (frames p (+ j 1)))
                    (if (not (string=? f "")) (finish f)
                      (if (or (string=? cursor "-") (string=? cursor (vector-ref S 4))) "idle"
                        (let (a (write (string-append "at " cursor "\n")))
                          (if (not (string=? a "")) (finish a)
                            (begin
                              (vector-set! S 4 cursor)
                              (if (and (string=? more "1") (< pages 1000)) (pump-pages (+ pages 1)) "idle")))))))))))))))))
(define not (lambda (b) (if b 0 1)))
; wakes that come while a pump runs are queued behind it; each then finds little or nothing
(define pump (lambda ()
  (if (not (= (vector-ref S 6) 1)) "busy"
    (begin
      (vector-set! S 6 2)
      (let (r (pump-pages 0))
        (begin (if (= (vector-ref S 6) 2) (vector-set! S 6 1) 0) r))))))

(define start (lambda (m)
  (if (not (= (vector-ref S 6) 0)) "ignored: already started"
    (let (w (split-from m b-space 0 (list)))
      (if (or (< (length w) 6) (string=? (vector-ref S 0) "")) "ignored: bad sub"
        (begin
          (vector-set! S 1 (list-get w 1))
          (vector-set! S 2 (list-get w 2))
          (vector-set! S 3 (list-get w 3))
          (vector-set! S 4 (if (string=? (list-get w 4) "-") "" (list-get w 4)))
          (vector-set! S 5 (if (string=? (list-get w 5) "-") (list) (split-from (list-get w 5) b-comma 0 (list))))
          (vector-set! S 6 1)
          (set-interval "keep" KEEP-MS)
          (let (a (write "ok 0\n"))
            (if (not (string=? a "")) (finish a) (pump)))))))))

; every KEEP-MS, the last `at` again: a subscriber that has gone is found by the write failing,
; even when nothing is admitted (on-close doesn't come for a transferred connection, 12-03)
(define KEEP-MS 15000)
(define keep (lambda ()
  (if (not (= (vector-ref S 6) 1)) "busy"
    (let (a (write (string-append "at " (if (string=? (vector-ref S 4) "") "-" (vector-ref S 4)) "\n")))
      (if (string=? a "") "kept" (finish a))))))
(define on-tick (lambda (name) (if (string=? name "keep") (keep) "other")))
(define on-connection (lambda (cid) (begin (vector-set! S 0 cid) "connection")))
(define on-message (lambda (e)
  (let (m (bytes->string (car e)))
    (if (= (has-prefix m "sub ") 1) (start m)
      (if (string=? m "seen") (pump) "ignored")))))
; the subscriber only reads: anything it sends is ignored; its close ends the subscription
(define on-data (lambda (e) "ignored"))
(define on-close (lambda (e)
  (if (string=? (car e) (vector-ref S 0)) (finish "closed")
    (begin (if (string=? (car e) (vector-ref S 7)) (vector-set! S 7 "") 0) "node closed"))))
