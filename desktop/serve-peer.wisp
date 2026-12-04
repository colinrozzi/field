; This machine and server3's store, both directions, through server3's gate
; (field/gate.wisp: TLS to new.colinrozzi.com:7443, then a challenge signed
; with this daemon's "desktop" key). server3 can't reach us, so this session
; does both: "server3" pulls server3's events into our store, and
; "server3-push" pulls our events into server3's store (peer-pull with the two
; ends swapped). Ticket 0051; before it, an SSH tunnel and a peer on each side.
; Since 0281 "server3-push" follows by subscription (peer-follow): a sub on our own door sends
; each event here as it is admitted, and each goes to server3 through the gate, so there is no
; watch or pull loop for that direction. Since server3 serves sub too
; (its door, theater#272's runtime 'children' scope), "server3" follows the same way.
(require peer "experiment/field/peer.wisp")
(event-buffer 64)
(fs-mkdir "field/peers")
(define LOCAL "127.0.0.1:7800")
(define GATE "tls:new.colinrozzi.com:new.colinrozzi.com:7443:desktop")
(define IN "server3")
(define OUT "server3-push")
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
(define follow-in (lambda () (follow IN GATE LOCAL WANTS "blobs-in")))
(define follow-out (lambda () (follow OUT LOCAL GATE SENDS "blobs-out")))
; watches from before 0281, if a cursor file still names one
(peer-unwatch IN)
(peer-unwatch OUT)
; frames: each direction takes its own stream's, "other" for the rest
(define on-data (lambda (e)
  (let (r (peer-follow-data IN e)) (if (string=? r "other") (peer-follow-data OUT e) r))))
(define on-close (lambda (e)
  (let (r (peer-follow-closed IN e)) (if (string=? r "other") (peer-follow-closed OUT e) r))))
(define on-tick (lambda (name)
  (if (string=? name "blobs-in") (follow-in)
    (if (string=? name "blobs-out") (follow-out)
      (begin (follow-in) (follow-out))))))
(peer-follow IN GATE LOCAL WANTS)
(peer-follow OUT LOCAL GATE SENDS)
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
