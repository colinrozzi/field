; The desktop's node-peer: this store and each peer's, both directions, through the peer's
; gate. The why (directions, subscriptions, blobs timers, the read timeout) is in
; docs/DESIGN.md, "The desktop's peer". Keep this file under 4096 bytes: a start file is
; read with no base path, and the interpreter refuses more (wisp evaluator.wisp:479; 0325).
(require peer "experiment/field/peer.wisp")
(event-buffer 64)
(fs-mkdir "field/peers")
(define LOCAL "127.0.0.1:7800")
(define PEERS (list
  (list "server3" "server3-push" "tls:new.colinrozzi.com:new.colinrozzi.com:7443:desktop")
  (list "server2" "server2-push" "tls:server2.colinrozzi.com:server2.colinrozzi.com:7443:desktop")))
(define WANTS (list))
(define SENDS (list))
(define pending? (lambda (name) (peer-blobs-fast? name)))
(define follow (lambda (name remote local wants timer)
  (let (r (peer-follow-tick name remote local wants))
    (begin (if (= (pending? name) 1) (set-interval timer 3000) (clear-interval timer)) r))))
(define follow-in (lambda (p) (follow (list-get p 0) (list-get p 2) LOCAL WANTS (string-append "blobs:" (list-get p 0)))))
(define follow-out (lambda (p) (follow (list-get p 1) LOCAL (list-get p 2) SENDS (string-append "blobs:" (list-get p 1)))))
(define each (lambda (f ps) (if (null? ps) "ok" (begin (f (car ps)) (each f (cdr ps))))))
(each (lambda (p) (begin (peer-unwatch (list-get p 0)) (peer-unwatch (list-get p 1)))) PEERS)
(define first-taker (lambda (f e ps)
  (if (null? ps) "other"
    (let (r (f (list-get (car ps) 0) e))
      (if (string=? r "other")
        (let (r2 (f (list-get (car ps) 1) e)) (if (string=? r2 "other") (first-taker f e (cdr ps)) r2))
        r)))))
(define on-data (lambda (e) (first-taker peer-follow-data e PEERS)))
(define on-close (lambda (e) (first-taker peer-follow-closed e PEERS)))
(define is (lambda (t k n) (string=? t (string-append k n))))
(define tick-one (lambda (t ps)
  (if (null? ps) "no such timer"
    (let (p (car ps))
      (if (or (is t "blobs:" (list-get p 0)) (is t "follow:" (list-get p 0))) (follow-in p)
        (if (or (is t "blobs:" (list-get p 1)) (is t "follow:" (list-get p 1))) (follow-out p)
          (tick-one t (cdr ps))))))))
(define on-tick (lambda (t) (tick-one t PEERS)))
(each (lambda (p) (begin (peer-follow (list-get p 0) (list-get p 2) LOCAL WANTS) (peer-follow (list-get p 1) LOCAL (list-get p 2) SENDS))) PEERS)
(each (lambda (p) (begin (set-interval (string-append "follow:" (list-get p 0)) 60000)
                          (set-interval (string-append "follow:" (list-get p 1)) 60000))) PEERS)
(define has-text (lambda (s p i)
  (if (< (string-len s) (+ i (string-len p))) 0
    (if (string=? (substring s i (+ i (string-len p))) p) 1 (has-text s p (+ i 1))))))
(if (= (has-text (help "tcp") "tcp-set-read-timeout" 0) 1) (tcp-set-read-timeout 20000) "no read timeout on this daemon")
