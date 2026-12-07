; forwarder.wisp — one subscription's forwarder (experiment 0275, doc/field-subscribe). The node
; (subscribe.wisp) spawns one when its door asks ("forwarder ..."). It reports its start to the
; node, which tells the door; the door hands it the subscriber's connection, and the node sends it
; its sub, then one-way "seen <id>" notices, so a slow or dead subscriber never holds the node up.
; Every message is between parent and child (0281).
;
; It subscribes itself and reads the node through its interface, `after` by msg-request (no
; filesystem view of the store: its only directory holds this file; its tcp grant has no
; connect), and after never returns private/. On each wake it reads from its cursor and writes:
;   ev <id> <scope> <kind> <len>\n<event file>     one per event under its prefixes
;   at <seen id>\n                                 after each page: resume after this
; A subscriber that reconnects sends `sub <its last at>`; frames since that `at` may come again
; (admit takes a repeat as a no-op), none are skipped. The stream never skips: when a write
; fails or takes over 10 s, the forwarder tells the node and stops, and the subscriber resumes.
;
; Messages it takes (a message doesn't say who sent it; the first sub carries its token):
;   sub <node actor> <token> <after|-> <prefixes|->   once, from the node after the door hands it on
;   seen <id>                                         a wake: read and write
; and sends the node "closed <self> <token> <at|-> <why>", why one of timeout closed error.
(event-buffer 16)
(msg-register)
(tcp-set-write-timeout 10000)
(tcp-set-read-timeout 10000)

; 0 the subscriber's connection, 1 the node's actor, 2 the node's address, 3 the token,
; 4 the cursor ("" = from the start), 5 the prefixes (a list; empty = all), 6 state:
; 0 waiting for sub, 1 running, 2 pumping, 3 done; 7 the connection to the node ("" = none)
(define S (vector "" "" "" "" "" (list) 0 "" ""))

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
      (if (string=? (vector-ref S 0) "") 0 (tcp-close (vector-ref S 0)))
      why))))
; a failed write's reason, as one of the fixed words the node logs (never the peer's text)
(define why-of (lambda (e)
  (if (= (has-sub e "time" 0) 1) "timeout"
    (if (or (= (has-sub e "closed" 0) 1) (= (has-sub e "reset" 0) 1) (= (has-sub e "broken" 0) 1)) "closed" "error"))))
(define write (lambda (text)
  (match (tcp-send (vector-ref S 0) text) ((ok x) "") ((err e) (why-of e)))))

; one request to the node -> (list 1 payload) or (list 0 why): by msg-request (0275 stage 2;
; it no longer dials the node, so its tcp grant has no connect)
(define ask (lambda (text)
  (match (msg-request (vector-ref S 1) text)
    ((err e) (list 0 "no node"))
    ((ok b)
      (let (r (bytes->string b))
        (let (j (string-index r b-nl 0))
          (if (< j 0) (list 0 "no reply")
            (let (head (split-from (substring r 0 j) b-space 0 (list)))
              (if (< (length head) 2) (list 0 "bad reply")
                (list (if (string=? (list-get head 0) "ok") 1 0) (substring r (+ j 1) (string-len r))))))))))))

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
  (let (r (ask (string-append "after " (if (string=? (vector-ref S 4) "") "-" (vector-ref S 4)) " "
                               (if (null? (vector-ref S 5)) "-" (vector-ref S 8)) " 50\n")))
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
                              ; at most PAGES pages a call, then the rest on the next tick (0313):
                              ; a long catch-up in one call ran past the step limit, which aborts
                              ; the call and left the state at 2 (12-06, the desktop's push)
                              (if (string=? more "1")
                                (if (< (+ pages 1) PAGES) (pump-pages (+ pages 1)) (begin (set-interval "more" 20) "more"))
                                "idle")))))))))))))))))
(define not (lambda (b) (if b 0 1)))
(define PAGES 4)   ; pages a call: about 20,000 steps a page (tests/test-sub-catchup: 81,441 at most)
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
      (if (or (< (length w) 5) (string=? (vector-ref S 0) "")) "ignored: bad sub"
        (begin
          (vector-set! S 1 (list-get w 1))
          (vector-set! S 3 (list-get w 2))
          (vector-set! S 4 (if (string=? (list-get w 3) "-") "" (list-get w 3)))
          (vector-set! S 5 (if (string=? (list-get w 4) "-") (list) (split-from (list-get w 4) b-comma 0 (list))))
          (vector-set! S 8 (list-get w 4))
          (vector-set! S 6 1)
          (ask (string-append "subscribe " (self) " " (list-get w 3) " " (list-get w 4) "\n"))
          ; ends with the node (Theater doesn't stop a parent's children; lux, 0281); a link needs the
          ; lifecycle gate, and a forwarder that can't have one doesn't serve (server3, 12-05)
          (match (link (list-get w 1))
            ((err e) (finish "can't link to the node"))
            ((ok v)
              (begin
                (set-interval "keep" KEEP-MS)
                (let (a (write "ok 0\n"))
                  (if (not (string=? a "")) (finish a) (pump))))))))))))

; every KEEP-MS, the last `at` again: a subscriber that has gone is found by the write failing,
; even when nothing is admitted (on-close doesn't come for a transferred connection, 12-03)
(define KEEP-MS 15000)
; A call runs alone, so a keep that finds the state at 2 (pumping) means a pump was cut short (the
; step limit aborts a call where it stands): back to 1, and pump on from the cursor it reached
(define keep (lambda ()
  (if (= (vector-ref S 6) 2) (begin (vector-set! S 6 1) (pump) "recovered")
  (if (not (= (vector-ref S 6) 1)) "busy"
    (let (a (write (string-append "at " (if (string=? (vector-ref S 4) "") "-" (vector-ref S 4)) "\n")))
      (if (string=? a "") "kept" (finish a)))))))
(define on-tick (lambda (name)
  (if (string=? name "keep") (keep)
    (if (string=? name "more") (begin (clear-interval "more") (pump)) "other"))))
(define on-connection (lambda (cid) (begin (vector-set! S 0 cid) "connection")))
(define on-message (lambda (e)
  (let (m (bytes->string (car e)))
    (if (= (has-prefix m "sub ") 1) (start m)
      (if (= (has-prefix m "seen") 1) (pump) "ignored")))))
; the subscriber only reads: anything it sends is ignored; its close ends the subscription
(define on-data (lambda (e) "ignored"))
(define on-close (lambda (e) (if (string=? (car e) (vector-ref S 0)) (finish "closed") "other")))
