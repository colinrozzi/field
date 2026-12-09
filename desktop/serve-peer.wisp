; This machine and each peer's store, both directions, through the peer's gate
; (field/gate.wisp: TLS to its address, verified by CA for its name, then a challenge signed
; with this daemon's "desktop" key). The peers can't reach us, so this session does both:
; "server3" pulls server3's events into our store, and "server3-push" pulls our events into
; server3's store (peer-pull with the two ends swapped); server2 the same, since its gate
; opened (0325: server2.colinrozzi.com:7443, its key "desktop" in its gate-keys). Ticket 0051;
; before it, an SSH tunnel and a peer on each side.
; Since 0281 "server3-push" follows by subscription (peer-follow): a sub on our own door sends
; each event here as it is admitted, and each goes to server3 through the gate, so there is no
; watch or pull loop for that direction. Since server3 serves sub too
; (its door, theater#272's runtime 'children' scope), "server3" follows the same way.
(require peer "experiment/field/peer.wisp")
(event-buffer 64)
(fs-mkdir "field/peers")
(define LOCAL "127.0.0.1:7800")
; each peer: (in out gate), "in" pulling its events here, "out" pushing ours there
(define PEERS (list
  (list "server3" "server3-push" "tls:new.colinrozzi.com:new.colinrozzi.com:7443:desktop")
  (list "server2" "server2-push" "tls:server2.colinrozzi.com:server2.colinrozzi.com:7443:desktop")))
; scope prefixes we keep of what server3 shares, and that we send it; (list) = all
(define WANTS (list))
(define SENDS (list))
; Both directions follow by subscription (peer-follow, 0281): "server3" a sub on server3's door
; through the gate, admitting here; "server3-push" a sub on our own door, admitting into server3
; through the gate. The minute tick resubscribes a closed stream, copies pending blobs and retries
; refusals. While a blob an admitted event links couldn't be copied, its direction's blobs timer
; ticks every 3 s, for a while after the pending list last changed (peer-blobs-fast?), so a
; deploy's bundle doesn't wait for the minute tick (11-24: pages v41 waited 2 minutes for its
; bundle), and a link to a blob nobody has costs nothing.
(define pending? (lambda (name) (peer-blobs-fast? name)))
(define follow (lambda (name remote local wants timer)
  (let (r (peer-follow-tick name remote local wants))
    (begin (if (= (pending? name) 1) (set-interval timer 3000) (clear-interval timer)) r))))
; a direction's fast blobs timer is "blobs:<its name>"
(define follow-in (lambda (p) (follow (list-get p 0) (list-get p 2) LOCAL WANTS (string-append "blobs:" (list-get p 0)))))
(define follow-out (lambda (p) (follow (list-get p 1) LOCAL (list-get p 2) SENDS (string-append "blobs:" (list-get p 1)))))
(define each (lambda (f ps) (if (null? ps) "ok" (begin (f (car ps)) (each f (cdr ps))))))
; watches from before 0281, if a cursor file still names one
(each (lambda (p) (begin (peer-unwatch (list-get p 0)) (peer-unwatch (list-get p 1)))) PEERS)
; frames: each direction takes its own stream's, "other" for the rest
(define first-taker (lambda (f e ps)
  (if (null? ps) "other"
    (let (r (f (list-get (car ps) 0) e))
      (if (string=? r "other")
        (let (r2 (f (list-get (car ps) 1) e)) (if (string=? r2 "other") (first-taker f e (cdr ps)) r2))
        r)))))
(define on-data (lambda (e) (first-taker peer-follow-data e PEERS)))
(define on-close (lambda (e) (first-taker peer-follow-closed e PEERS)))
; the timer's direction, or every direction on the minute
(define tick-one (lambda (name ps)
  (if (null? ps) "no such timer"
    (let (p (car ps))
      (if (string=? name (string-append "blobs:" (list-get p 0))) (follow-in p)
        (if (string=? name (string-append "blobs:" (list-get p 1))) (follow-out p)
          (tick-one name (cdr ps))))))))
(define on-tick (lambda (name)
  (if (string=? name "follow") (each (lambda (p) (begin (follow-in p) (follow-out p))) PEERS)
    (tick-one name PEERS))))
(each (lambda (p) (begin (peer-follow (list-get p 0) (list-get p 2) LOCAL WANTS) (peer-follow (list-get p 1) LOCAL (list-get p 2) SENDS))) PEERS)
(set-interval "follow" 60000)
; A receive that hears nothing for 20 s gives up (wisp #139), so a
; half-open connection can't hold this session (it held it 5 h on 2026-11-17):
; the pull says it failed and the next tick tries again from the cursor. Only
; on a daemon that has the verb (its tcp help names it). 20 s, not 2 minutes
; (2026-11-24): theater's send doesn't flush, so the tail of a big put-blob
; through the TLS gate can sit unsent until the connection closes, and the
; node's reply then only comes after this timeout; the retry finds the blob
; there. Until theater flushes, this bound is the wait. The timeout is the
; whole daemon's (theater keeps it on state every actor shares), and nothing on
; the desktop waits on a pull read anywhere near 20 s (the hub's one-line
; replies, the supervisor's checks, the field clients).
(define has-text (lambda (s p i)
  (if (< (string-len s) (+ i (string-len p))) 0
    (if (string=? (substring s i (+ i (string-len p))) p) 1 (has-text s p (+ i 1))))))
(if (= (has-text (help "tcp") "tcp-set-read-timeout" 0) 1) (tcp-set-read-timeout 20000) "no read timeout on this daemon")
