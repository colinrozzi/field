; peer.wisp — one store following another (see field/docs/DESIGN.md). Runs in its own
; session, so blocking on the network holds up nothing but this follower.
;
; Each pull: ask the remote store for the page after our cursor, admit the
; events into the local store, then move the cursor. Admission is a
; no-op for events already held, so a crash repeats work and loses nothing, and
; events that came from the other side stop after one hop.
;
; Pulling: (peer-pull ...) asks for "pull <cursor>", which brings up to a page
; of seen events with the events themselves inline (no get per event), admits
; the ones this machine wants, and pulls again at once while there is more, up
; to PULLS a call; "more" tells the caller to call again soon. There is no
; follow + get fallback: only pull leaves private/ scopes out (ticket 0063).
;
; Addresses: "host:port" is plain TCP (loopback, or the SSH tunnel). A gate
; (field/gate.wisp, ticket 0051) is "tls:<server name>:<host:port>:<key>":
; TLS checked against <server name>, then the gate's challenge signed with this
; daemon's key <key>. Either way the result is a connection to a store.
;
; Deadlines: the session that runs this sets (tcp-set-read-timeout ms) (wisp
; #139; desktop/serve-peer.wisp, 2 minutes), so a request whose answer never
; comes (a half-open connection) gives up as "no reply" instead of holding the
; session; the pull fails, and the next tick tries again from the cursor.
;
; Woken, not polled: (peer-watch name remote) keeps a connection open on which
; the remote store says "new head" each time it sees an event, and the session
; steps on each one (on-data). A slow tick steps too, and re-opens the watch
; when it has closed, so a dropped tunnel only costs latency.
;
;   field/peers/<name>         the cursor: the last remote seen event we finished
;   field/peers/<name>.watch   the open watch connection's id, or nothing
;   field/peers/<name>.blobs   blobs (sha256 lines) an admitted event links that
;                              could not be fetched yet; tried again each pull
;   field/peers/<name>.blobs-why  the newest failure to copy one: "<ms> <sha256>
;                              <step>: <reason>"
;   field/peers/<name>.refused events the local node refused (the 11-17 stall,
;                              SPEC-node 9.5): "<id> <transient|final> <tries>
;                              <next> <first> <reason>" lines, times in seconds.
;                              A refusal no longer stops the direction: the event
;                              is recorded, the cursor moves past it, and the
;                              label says "refused N" while any is final, for
;                              field-watch. A transient one (a parent or an
;                              author key not here yet) is asked for again (get)
;                              when its time comes, backing off from a minute to
;                              an hour, and turns final a day after it was first
;                              refused. (peer-retry-refused name) makes the
;                              final ones transient again. At REFUSED-MAX lines
;                              a new refusal is only counted (.refused-more, "N
;                              more, not listed" in the label) and the pull goes
;                              on, so no flood can stop the sync or fill the disk;
;                              to retry those, clear the list and pull from the
;                              start again (every admit is idempotent). Admission
;                              is as strict as before.
;
; Blobs (SPEC-node 7.1): after admitting an event, the blobs it links (link
; blob <sha256> ...) that the local store lacks ("has-blob") are fetched from
; the remote with "blob <sha256>", checked against that name, and handed to
; the local store with "put-blob", which checks again. Both ends are
; reached by request, never this session's own disk, so a pull with the ends
; swapped (the desktop's server3-push) carries blobs too (ticket 0137).
(module peer
  (provide peer-request peer-pull peer-follow peer-follow-data peer-follow-closed peer-follow-tick peer-dial peer-state peer-watch peer-watching peer-unwatch peer-retry-refused peer-blobs-fast?)
  (require paths "./paths.wisp")   ; the store's directory (0268): fpath, field-dir
  (require str "std/str.wisp")   ; u64->string

  (define PULLS 8)   ; pages per peer-pull call
  (define REFUSED-FINAL 86400)   ; seconds after the first refusal that a transient one turns final
  (define REFUSED-MAX 1000)      ; lines in .refused before the direction stops

  (define find-byte (lambda (s b i) (string-index s b i)))
  (define b-nl (string-ref "\n" 0))
  (define b-space (string-ref " " 0))

  (define split-from (lambda (s b i acc)
    (let (j (find-byte s b i))
      (let (end (if (< j 0) (string-len s) j))
        (let (acc2 (if (< i end) (list-push acc (substring s i end)) acc))
          (if (< j 0) acc2 (split-from s b (+ j 1) acc2)))))))

  (define num->str (lambda (n)
    (if (< n 10) (substring "0123456789" n (+ n 1))
      (string-append (num->str (/ n 10)) (num->str (- n (* 10 (/ n 10))))))))
  (define digits-from (lambda (s i acc)
    (if (= i (string-len s)) acc
      (digits-from s (+ i 1) (+ (* acc 10) (- (s32 (string-ref s i)) 48))))))

  ; until buf holds need bytes: the chunks gathered in a list and joined once, not appended one by
  ; one (a 276 KB blob copied its growing buffer at every 64 KB chunk, 12-06, 0316)
  (define recv-until (lambda (conn buf need tries)
    (if (>= (string-len buf) need) buf (recv-parts conn (list buf) (string-len buf) need tries))))
  (define recv-parts (lambda (conn parts have need tries)
    (if (or (>= have need) (= tries 0)) (join-all parts)
      (match (tcp-receive conn 65536)
        ((ok bs) (if (= (length bs) 0) (join-all parts)
                   (let (c (bytes->string bs))
                     (recv-parts conn (list-push parts c) (+ have (string-len c)) need (- tries 1)))))
        ((err e) (join-all parts))))))

  ; the reply's header: read until there is a newline
  (define recv-line (lambda (conn buf tries)
    (if (>= (find-byte buf b-nl 0) 0) buf
      (if (= tries 0) buf
        (match (tcp-receive conn 65536)
          ((ok bs) (if (= (length bs) 0) buf
                     (recv-line conn (string-append buf (bytes->string bs)) (- tries 1))))
          ((err e) buf))))))

  ; send one request on an open connection -> (list leftover-ok? payload):
  ; (list 1 payload) for ok, (list 0 reason) otherwise
  (define peer-request (lambda (conn text) (peer-request-parts conn text "")))
  ; the same, the request sent as a head and a body, so a large body isn't copied into one string
  (define peer-request-parts (lambda (conn head-text body)
    (begin
      (tcp-send conn head-text)
      (if (string=? body "") 0 (tcp-send conn body))
      (let (buf (recv-line conn "" 64))
        (let (j (find-byte buf b-nl 0))
          (if (< j 0) (list 0 "no reply")
            (let (head (split-from (substring buf 0 j) b-space 0 (list)))
              (let (n (digits-from (list-get head 1) 0 0))
                (let (all (recv-until conn buf (+ (+ j 1) n) 4096))
                  (if (< (string-len all) (+ (+ j 1) n)) (list 0 "short reply")
                    (list (if (string=? (list-get head 0) "ok") 1 0)
                          (substring all (+ j 1) (+ (+ j 1) n)))))))))))))

  ; an event file ("sig <hex>\n<text>") into the local store -> "" or the error
  (define admit-file (lambda (local file)
    (let (j (find-byte file b-nl 0))
      (let (sig (substring file 4 j))
        (let (text (substring file (+ j 1) (string-len file)))
          (let (a (peer-request local
                    (string-append "admit " sig " " (num->str (string-len text)) "\n" text)))
            (if (= (list-get a 0) 0) (string-append "admit: " (list-get a 1)) "")))))))

  (define cursor-path (lambda (name) (string-append (fpath "peers/") name)))
  (define peer-state (lambda (name)
    (match (fs-read-text (cursor-path name)) ((ok t) t) ((err e) ""))))

  ; ── the watch ─────────────────────────────────────────────────────────
  (define watch-path (lambda (name) (string-append (fpath "peers/") name ".watch")))
  (define peer-watching (lambda (name)
    (match (fs-read-text (watch-path name)) ((ok t) t) ((err e) ""))))
  (define peer-unwatch (lambda (name) (begin (fs-write (watch-path name) "") "unwatched")))

  ; open a watch on the remote store unless one is open -> a label. Its replies
  ; arrive as on-data (the only active connection in the session).
  (define peer-watch (lambda (name remote-addr)
    (if (string=? (peer-watching name) "")
      (match (peer-dial remote-addr)
        ((err e) "remote unreachable")
        ((ok c)
          (begin
            (tcp-set-active c "active")
            (tcp-send c "watch\n")
            (fs-write (watch-path name) c)
            "watching")))
      "already watching")))

  ; ── dialing ───────────────────────────────────────────────────────────
  ; "tls:<name>:<host:port>:<key>" -> (list name host:port key), else (list)
  (define tls-parts (lambda (addr)
    (if (= (has-prefix addr "tls:") 0) (list)
      (let (w (split-from (substring addr 4 (string-len addr)) (string-ref ":" 0) 0 (list)))
        (if (= (length w) 4)
          (list (list-get w 0) (string-append (list-get w 1) ":" (list-get w 2)) (list-get w 3))
          (list))))))

  ; the gate's handshake on conn -> "" or what went wrong
  (define gate-hello (lambda (conn name key)
    (match (tcp-tls-client conn name)
      ((err e) "tls failed")
      ((ok x)
        (let (line (begin (tcp-send conn "hello\n") (recv-line conn "" 64)))
          (let (j (find-byte line b-nl 0))
            (if (or (< j 0) (= (has-prefix line "challenge ") 0)) "no challenge"
              (match (sign key (string-append "field-gate " (substring line 10 j)))
                ((err e) "cannot sign")
                ((ok sig)
                  (begin
                    (tcp-send conn (string-append "auth " key " " sig "\n"))
                    (let (ok (recv-line conn "" 64))
                      (if (has-prefix ok "ok\n") "" "refused"))))))))))))

  ; addr (see the top) -> (ok conn) or (err why)
  (define peer-dial (lambda (addr)
    (let (t (tls-parts addr))
      (if (null? t) (tcp-connect addr)
        (match (tcp-connect (list-get t 1))
          ((err e) (err "unreachable"))
          ((ok c)
            (let (h (gate-hello c (list-get t 0) (list-get t 2)))
              (if (string=? h "") (ok c) (begin (tcp-close c) (err h))))))))))

  ; ── pulling ───────────────────────────────────────────────────────────
  (define has-prefix (lambda (s p)
    (if (< (string-len s) (string-len p)) 0 (string=? (substring s 0 (string-len p)) p))))
  ; wants: scope prefixes this machine keeps; an empty list keeps everything
  ; (until 2026-11-30 the end of a non-empty list counted as empty, so every scope was kept)
  (define wanted? (lambda (scope wants) (if (null? wants) 1 (any-prefix scope wants))))
  (define any-prefix (lambda (scope ps)
    (if (null? ps) 0 (if (= (has-prefix scope (car ps)) 1) 1 (any-prefix scope (cdr ps))))))

  ; ── blobs ─────────────────────────────────────────────────────────────
  ; the sha256s an event file's "link blob <sha256> ..." lines name (they come
  ; before its body line)
  (define blob-links (lambda (file i acc)
    (let (j (find-byte file b-nl i))
      (if (< j 0) acc
        (let (l (substring file i j))
          (if (= (has-prefix l "body ") 1) acc
            (blob-links file (+ j 1)
              (if (= (has-prefix l "link blob ") 1)
                (let (w (split-from l b-space 0 (list))) (if (< 2 (length w)) (list-push acc (list-get w 2)) acc))
                acc))))))))
  (define blobs-path (lambda (name) (string-append (fpath "peers/") name ".blobs")))
  ; the newest failure to copy a blob: "<ms> <sha256> <step>: <reason>", so a
  ; late bundle says which request failed and how (a 2-minute wait on 11-24
  ; looked like the read timeout, but nothing recorded it)
  (define blobs-why-path (lambda (name) (string-append (fpath "peers/") name ".blobs-why")))
  ; copy one blob from remote to local unless local has it -> "" when local
  ; has it after, else which step failed and why
  ; Only a clear "0" from the local store means copy: an error or no answer (on 12-06 server3's
  ; node was failing its requests) leaves the blob pending for a later pass, rather than fetching
  ; and pushing a blob the far end may well hold (0316).
  (define fetch-blob (lambda (remote local h)
    (let (have (peer-request local (string-append "has-blob " h "\n")))
      (if (and (= (list-get have 0) 1) (string=? (list-get have 1) "1")) ""
       (if (not (and (= (list-get have 0) 1) (string=? (list-get have 1) "0")))
        (string-append "has-blob: " (list-get have 1))
        (let (r (peer-request remote (string-append "blob " h "\n")))
          (if (= (list-get r 0) 0) (string-append "blob: " (list-get r 1))
            (let (b (list-get r 1))
              (if (string=? (sha256 b) h)
                (let (p (peer-request-parts local (string-append "put-blob " h " " (num->str (string-len b)) "\n") b))
                  (if (and (= (list-get p 0) 1) (string=? (list-get p 1) h)) "" (string-append "put-blob: " (list-get p 1))))
                "blob: its sha256 isn't its name")))))))))
  ; copy each of hs; -> the ones still missing, the newest failure written down
  ; At most BLOBS-PER-PASS are tried a pass, in order; the rest stay pending, untouched (0316)
  (define BLOBS-PER-PASS 4)
  (define fetch-blobs (lambda (name remote local hs out) (fetch-some name remote local hs BLOBS-PER-PASS out)))
  (define fetch-some (lambda (name remote local hs n out)
    (if (null? hs) out
     (if (= n 0) (fetch-some name remote local (cdr hs) 0 (list-push out (car hs)))
      (let (why (fetch-blob remote local (car hs)))
        (begin
          (if (string=? why "") 0
            (fs-write (blobs-why-path name) (string-append (u64->string (now)) " " (car hs) " "
                                                     (if (< 200 (string-len why)) (substring why 0 200) why) "\n")))
          (fetch-some name remote local (cdr hs) (- n 1) (if (string=? why "") out (list-push out (car hs))))))))))
  (define push-all (lambda (xs ys) (if (null? ys) xs (push-all (list-push xs (car ys)) (cdr ys)))))
  (define join-lines (lambda (xs acc) (if (null? xs) acc (join-lines (cdr xs) (string-append acc (car xs) "\n")))))
  ; whether a direction should retry its pending blobs soon -> 1 or 0: yes while
  ; any is pending, for BLOBS-FAST tries after the pending list last changed
  ; (.blobs-fast: "<sha256 of the list> <tries>"). A late bundle changes the
  ; list and gets its fast retries; a link to a blob nobody has (anyone can
  ; post one) stays unchanged, so it falls back to the minute tick (lux).
  (define BLOBS-FAST 100)
  (define peer-blobs-fast? (lambda (name)
    (let (pend (match (fs-read-text (blobs-path name)) ((ok t) t) ((err e) "")))
      (if (string=? pend "") (begin (fs-write (string-append (fpath "peers/") name ".blobs-fast") "") 0)
        (let (h (sha256 pend))
          (let (was (match (fs-read-text (string-append (fpath "peers/") name ".blobs-fast")) ((ok t) t) ((err e) "")))
            (let (tries (if (and (< 65 (string-len was)) (string=? (substring was 0 64) h)) (digits-from was 65 0) 0))
              (begin
                (fs-write (string-append (fpath "peers/") name ".blobs-fast") (string-append h " " (num->str (+ tries 1))))
                (if (< tries BLOBS-FAST) 1 0)))))))))
  ; The pending list holds each missing blob once, at most BLOBS-MAX, oldest first (12-09: a new
  ; peer walking a long history queued every link, held or not and repeated, 8,780 lines for 3,436
  ; blobs, until settling the list took the tick past its step limit). A new link is queued only
  ; when the local store doesn't say it holds it, so the list is what is really missing; past
  ; BLOBS-MAX the newest are dropped, not kept forever (lux): a later event linking one queues it again.
  (define BLOBS-MAX 2000)
  (define local-has? (lambda (local h)
    (let (have (peer-request local (string-append "has-blob " h "\n")))
      (if (= (list-get have 0) 1) (string=? (list-get have 1) "1") false))))
  (define keep-missing (lambda (local hs acc)
    (if (null? hs) acc (keep-missing local (cdr hs) (if (local-has? local (car hs)) acc (list-push acc (car hs)))))))
  (define dedup (lambda (xs seen acc)
    (if (null? xs) acc
      (if (map-has? seen (car xs)) (dedup (cdr xs) seen acc)
        (begin (map-set! seen (car xs) 1) (dedup (cdr xs) seen (list-push acc (car xs))))))))
  (define take (lambda (xs n acc) (if (or (null? xs) (= n 0)) acc (take (cdr xs) (- n 1) (list-push acc (car xs))))))
  ; try the pending ones again, plus the new links hs -> nothing; what is still missing stays pending
  (define settle-blobs (lambda (name remote local hs)
    (let (pend (split-from (match (fs-read-text (blobs-path name)) ((ok t) t) ((err e) "")) b-nl 0 (list)))
      (let (all (take (dedup (push-all pend (keep-missing local hs (list))) (hash-map) (list)) BLOBS-MAX (list)))
        (if (null? all) (if (null? pend) "none" (fs-write (blobs-path name) ""))
          (fs-write (blobs-path name) (join-all (map-nl (fetch-blobs name remote local all (list)) (list)))))))))
  (define map-nl (lambda (xs acc) (if (null? xs) acc (map-nl (cdr xs) (list-push acc (string-append (car xs) "\n"))))))

  ; ── refusals ──────────────────────────────────────────────────────────
  (define refused-path (lambda (name) (string-append (fpath "peers/") name ".refused")))
  (define has-sub (lambda (s pat i)
    (if (< (string-len s) (+ i (string-len pat))) 0
      (if (string=? (substring s i (+ i (string-len pat))) pat) 1 (has-sub s pat (+ i 1))))))
  ; seconds now: the u64 milliseconds less their last three digits (an s32
  ; until 2038)
  (define now-s (lambda () (let (t (u64->string (now))) (digits-from (substring t 0 (- (string-len t) 3)) 0 0))))
  ; a reason another event or key arriving can cure
  (define transient? (lambda (why) (if (= (has-sub why "missing parent" 0) 1) 1 (has-sub why "may not write" 0))))
  ; the node didn't answer at all: not a refusal, so the page is tried again
  ; the way to the node failed, not the node's verdict on the event (0314): no reply, a short one, or
  ; its door saying it can't reach the node. Never recorded: the pass stops where it is and the next
  ; tick asks again, so only a node's own refusal can ever turn final (12-05: 53 'unreachable' were
  ; recorded final, and ~550 children then refused 'missing parent')
  (define TRANSPORT (list "no reply" "short reply" "the node is unreachable" "the node gave no answer"))
  ; matched whole ("X" or "admit: X"), never as a substring, so a refusal whose reason quotes
  ; something can't pass for transport and be retried forever (lux)
  (define transport-why? (lambda (why ts)
    (if (null? ts) 0
      (if (or (string=? why (car ts)) (string=? why (string-append "admit: " (car ts)))) 1
        (transport-why? why (cdr ts))))))
  (define transport? (lambda (why) (transport-why? why TRANSPORT)))
  ; a refused line's reason: what follows "<id> <class> <tries> <next> <first> "
  (define line-why (lambda (l) (after-spaces l 0 5)))
  (define after-spaces (lambda (l i n)
    (if (= n 0) (substring l i (string-len l))
      (let (j (find-byte l b-space i)) (if (< j 0) "" (after-spaces l (+ j 1) (- n 1)))))))
  ; why without line breaks, for a one-line record
  (define one-line (lambda (s i acc)
    (if (>= i (string-len s)) acc
      (one-line s (+ i 1) (string-append acc (if (= (string-ref s i) b-nl) " " (substring s i (+ i 1))))))))
  (define refused-text (lambda (name) (match (fs-read-text (refused-path name)) ((ok t) t) ((err e) ""))))
  (define refused-lines (lambda (name) (split-from (refused-text name) b-nl 0 (list))))
  ; the wait before the next ask after tries asks: a minute, doubling, at most an hour
  (define backoff (lambda (tries) (if (< 5 tries) 3600 (* 60 (pow2 tries)))))
  (define pow2 (lambda (n) (if (= n 0) 1 (* 2 (pow2 (- n 1))))))
  (define refused-line (lambda (id class tries next first why)
    (string-append id " " class " " (num->str tries) " " (num->str next) " " (num->str first) " " (one-line why 0 ""))))
  ; is id one of the lines' (each starts with its id)?
  (define known-id? (lambda (ls id)
    (if (null? ls) 0
      (if (and (<= 64 (string-len (car ls))) (string=? (substring (car ls) 0 64) id)) 1 (known-id? (cdr ls) id)))))
  (define more-path (lambda (name) (string-append (fpath "peers/") name ".refused-more")))
  (define more-count (lambda (name) (match (fs-read-text (more-path name)) ((ok t) (digits-from t 0 0)) ((err e) 0))))
  ; record a refusal -> "known", "recorded", or "counted" (past the cap)
  (define refuse (lambda (name id why)
    (let (ls (refused-lines name))
      (if (= (known-id? ls id) 1) "known"
        (if (<= REFUSED-MAX (length ls))
          (begin (fs-write (more-path name) (num->str (+ (more-count name) 1))) "counted")
          (let (now (now-s))
            (begin
              (fs-append (refused-path name)
                (string-append (if (= (transient? why) 1) (refused-line id "transient" 0 (+ now 60) now why) (refused-line id "final" 0 0 now why)) "\n"))
              "recorded")))))))
  ; final refusals on record
  (define refused-final (lambda (ls n)
    (if (null? ls) n
      (refused-final (cdr ls) (if (and (<= 71 (string-len (car ls))) (string=? (substring (car ls) 64 71) " final ")) (+ n 1) n)))))
  ; one line, asked again if it is transient and its time has come: admitted
  ; -> "" (dropped); refused again -> its next try later, final a day after
  ; the first refusal. In recorded order, so a parent comes back before the
  ; children that wait on it.
  ; A line recorded final for a transport reason (before 0314) is asked again as if transient; and
  ; a retry the transport cuts short (the remote or the node not answering) leaves the line as it
  ; was, its tries and its first refusal unchanged, so an outage never turns a refusal final.
  ; is line l to be asked now: transient and due, or final for a transport reason?
  (define line-due? (lambda (l now)
    (let (w (split-from l b-space 0 (list)))
      (if (< (length w) 6) 0
        (if (string=? (list-get w 1) "transient") (if (<= (digits-from (list-get w 3) 0 0) now) 1 0)
          (transport? (line-why l)))))))
  (define retry-one (lambda (remote local now l)
    (let (w (split-from l b-space 0 (list)))
      (if (= (line-due? l now) 0) l
        (let (f (peer-request remote (string-append "get " (list-get w 0) "\n")))
          (let (r (if (= (list-get f 0) 1) (admit-file local (list-get f 1))
                    (if (= (transport? (list-get f 1)) 1) "admit: no reply" "admit: the remote no longer serves it")))
            (if (string=? r "") ""
              (if (= (transport? r) 1) l
              (let (tries (+ (digits-from (list-get w 2) 0 0) 1))
                (let (first (digits-from (list-get w 4) 0 0))
                  (if (<= REFUSED-FINAL (- now first)) (refused-line (list-get w 0) "final" tries 0 first r)
                    (refused-line (list-get w 0) "transient" tries (+ now (backoff tries)) first r))))))))))))
  ; At most RETRY-BATCH due lines are asked a pass, in recorded order (a parent before the children
  ; waiting on it); the rest stay as they are for the next pass (0315: on 12-06 one pass asked all
  ; 603 and built the file by appending, and the desktop's peer trapped out of memory). The kept
  ; lines are joined once, halves at a time, not appended one by one.
  (define RETRY-BATCH 20)
  (define retry-lines (lambda (remote local now ls n acc)
    (if (null? ls) acc
      (let (l (car ls))
        (if (and (< 0 n) (= (line-due? l now) 1))
          (let (r (retry-one remote local now l))
            (retry-lines remote local now (cdr ls) (- n 1) (if (string=? r "") acc (list-push acc (string-append r "\n")))))
          (retry-lines remote local now (cdr ls) n (list-push acc (string-append l "\n"))))))))
  ; the strings of xs from lo to hi joined, halves at a time: n log n, where appending one by one is n squared
  (define join-range (lambda (xs lo hi)
    (if (<= hi lo) ""
      (if (= hi (+ lo 1)) (list-get xs lo)
        (let (mid (+ lo (/ (- hi lo) 2)))
          (string-append (join-range xs lo mid) (join-range xs mid hi)))))))
  (define join-all (lambda (xs) (join-range xs 0 (length xs))))
  ; is any refusal transient and due ("<id> transient <tries> <next> ...", next <= now), or final
  ; for a transport reason (recorded before 0314)?
  (define transient-due? (lambda (ls now)
    (if (null? ls) 0 (if (= (line-due? (car ls) now) 1) 1 (transient-due? (cdr ls) now)))))
  (define retry-refused (lambda (name remote local)
    (let (ls (refused-lines name))
      (if (null? ls) "none" (fs-write (refused-path name) (join-all (retry-lines remote local (now-s) ls RETRY-BATCH (list))))))))
  ; by hand: every final refusal of name becomes transient, asked again on the
  ; next pull -> how many
  (define unfinal (lambda (ls now acc n)
    (if (null? ls) (list acc n)
      (let (w (split-from (car ls) b-space 0 (list)))
        (if (and (< 5 (length w)) (string=? (list-get w 1) "final"))
          (unfinal (cdr ls) now (string-append acc (refused-line (list-get w 0) "transient" 0 now now
                                                     (substring (car ls) (+ 5 (string-len (string-append (list-get w 0) (list-get w 1) (list-get w 2) (list-get w 3) (list-get w 4)))) (string-len (car ls)))) "\n") (+ n 1))
          (unfinal (cdr ls) now (string-append acc (car ls) "\n") n))))))
  (define peer-retry-refused (lambda (name)
    (let (r (unfinal (refused-lines name) (now-s) "" 0))
      (begin (fs-write (refused-path name) (car r)) (list-get r 1)))))
  ; the label, with "; refused N" while any refusal is final, and a note when
  ; the list is full
  (define with-refused (lambda (name label)
    (let (ls (refused-lines name))
      (let (n (refused-final ls 0))
        (string-append label
          (if (= n 0) "" (string-append "; refused " (num->str n) " (" (refused-path name) ")"))
          (if (= (more-count name) 0) "" (string-append "; refused " (num->str (more-count name)) " more, not listed"))
          (if (<= REFUSED-MAX (length ls)) "; refused list full" ""))))))

  ; admit the records of a pull payload p from i -> "" or what stopped it: a
  ; framing error, or the node not answering. A record the node refuses is
  ; recorded (refuse) and passed.
  (define admit-records (lambda (name local p i wants)
    (if (>= i (string-len p)) ""
      (let (j (find-byte p b-nl i))
        (if (< j 0) "bad record"
          (let (w (split-from (substring p i j) b-space 0 (list)))
            (if (< (length w) 4) "bad record"
              (let (end (+ (+ j 1) (digits-from (list-get w 3) 0 0)))
                (if (< (string-len p) end) "short record"
                  (let (r (if (= (wanted? (list-get w 1) wants) 1)
                            (admit-file local (substring p (+ j 1) end)) ""))
                    (if (string=? r "") (admit-records name local p end wants)
                      (if (= (transport? r) 1) r
                        (begin (refuse name (list-get w 0) r)
                          (admit-records name local p end wants))))))))))))))
  ; the blobs the wanted records of p from i link, added to acc
  (define record-blobs (lambda (p i wants acc)
    (let (j (find-byte p b-nl i))
      (if (< j 0) acc
        (let (w (split-from (substring p i j) b-space 0 (list)))
          (if (< (length w) 4) acc
            (let (end (+ (+ j 1) (digits-from (list-get w 3) 0 0)))
              (if (< (string-len p) end) acc
                (record-blobs p end wants
                  (if (= (wanted? (list-get w 1) wants) 1) (blob-links (substring p (+ j 1) end) 0 acc) acc))))))))))

  (define pull-on (lambda (name remote local wants k)
    (let (after (peer-state name))
      (let (f (peer-request remote (string-append "pull " (if (string=? after "") "-" after) "\n")))
        (if (= (list-get f 0) 0)
          ; a remote that doesn't hold our cursor (its store was reset, 0293): start again from the
          ; start; what we already hold is admitted as a duplicate, so nothing is copied twice
          (if (string=? (list-get f 1) "unknown cursor")
            (begin (fs-write-durable (cursor-path name) "") "cursor reset")
            "pull failed")
          (let (p (list-get f 1))
            (let (j (find-byte p b-nl 0))
              (let (head (split-from (substring p 0 j) b-space 0 (list)))
                (let (cursor (list-get head 0))
                  (if (or (string=? cursor "-") (string=? cursor after))
                    (begin (settle-blobs name remote local (list)) (retry-refused name remote local) (with-refused name "idle"))
                    (if (string=? (admit-records name local p (+ j 1) wants) "")
                      (begin
                        (settle-blobs name remote local (record-blobs p (+ j 1) wants (list)))
                        (fs-write-durable (cursor-path name) cursor)
                        (if (string=? (list-get head 1) "1")
                          (if (< 1 k) (pull-on name remote local wants (- k 1)) "more")
                          (begin (retry-refused name remote local) (with-refused name "copied"))))
                      (with-refused name "copy failed"))))))))))))


  ; ── following by subscription (0275) ──────────────────────────────────
  ; (peer-follow name remote local wants) opens `sub <cursor> <wants>` on the remote (subscribe.wisp),
  ; which sends what it has after the cursor and then each new event as it is admitted. Frames come
  ; as on-data, handled by (peer-follow-data name e); (peer-follow-closed name e) on its close;
  ; (peer-follow-tick name remote local wants) on a slow tick resubscribes a closed one and copies
  ; pending blobs. Each frame is checked before anything else (lux): its header is a hint only, the
  ; file must hash to the id it names, a len over MAX-EVENT is skipped without being read into
  ; memory, and the event goes through the local node's admit like any other. A frame that fails a
  ; check is recorded in .refused and the stream goes on. The cursor moves only on `at`, after
  ; the page it ends was admitted, so a resume repeats at most part of a page and skips nothing.
  (define not (lambda (b) (if b 0 1)))
  (define MAX-EVENT 20000)   ; the node's MAX-REQUEST: no admit can be longer
  ; name -> (vector conn buf skip local-conn state): state 0 waiting for "ok 0", 1 framing, 2 closed
  (define FOL (hash-map))
  ; name -> (vector conn buf pending-bytes local-conn state last-heard-s)
  (define fol (lambda (name) (match (map-get FOL name) ((some v) v) ((none) (vector "" "" 0 "" 2 0)))))
  (define following? (lambda (name) (if (= (vector-ref (fol name) 4) 2) 0 1)))
  ; a remote that refused sub (a node without one: field-serve, or older): name -> when, in seconds.
  ; For SUB-RETRY-S after that, peer-follow pulls instead (peer-pull, as before 0275), then tries sub
  ; again, so a peer can move to subscriptions before the node it follows does (0281: the desktop
  ; on v0.1.8 while server3 was still field-serve stalled server3 -> desktop for minutes)
  (define SUB-RETRY-S 300)
  (define NOSUB (hash-map))
  (define fol-stop (lambda (name why)
    (let (v (fol name))
      (begin
        (if (string=? why "sub refused") (map-set! NOSUB name (now-s)) 0)
        (if (string=? (vector-ref v 0) "") 0 (tcp-close (vector-ref v 0)))
        (if (string=? (vector-ref v 3) "") 0 (tcp-close (vector-ref v 3)))
        (map-delete! FOL name)
        why))))
  (define hex64? (lambda (s)
    (if (= (string-len s) 64) (hexes? s 0) 0)))
  (define hexes? (lambda (s i)
    (if (>= i (string-len s)) 1
      (let (c (s32 (string-ref s i)))
        (if (or (and (>= c 48) (<= c 57)) (and (>= c 97) (<= c 102))) (hexes? s (+ i 1)) 0)))))
  ; an event file "sig <hex>\n<text>" whose text hashes to id -> 1
  (define file-is? (lambda (file id)
    (let (j (find-byte file b-nl 0))
      (if (or (< j 0) (= (has-prefix file "sig ") 0)) 0
        (if (string=? (sha256 (substring file (+ j 1) (string-len file))) id) 1 0)))))
  (define all-digits? (lambda (s i)
    (if (>= i (string-len s)) (if (< 0 (string-len s)) 1 0)
      (let (c (s32 (string-ref s i))) (if (and (>= c 48) (<= c 57)) (all-digits? s (+ i 1)) 0)))))
  (define add-blobs (lambda (name hs)
    (if (null? hs) "none" (begin (fs-append (blobs-path name) (join-lines hs "")) "added"))))
  ; admit one frame's event after its checks -> "more", or a reason to stop
  (define fol-admit (lambda (name v id file)
    (if (= (hex64? id) 0) (begin (refuse name "-" "a frame with a bad id") "more")
      (if (= (file-is? file id) 0) (begin (refuse name id "the file doesn't hash to its id") "more")
        (let (r (admit-file (vector-ref v 3) file))
          (if (string=? r "") (begin (add-blobs name (blob-links file 0 (list))) "more")
            (if (= (transport? r) 1) "local failed"
              (begin (refuse name id r) "more"))))))))
  ; one frame from v's buffer -> "more" (go on), "wait" (needs bytes), or a reason to stop
  (define fol-frame (lambda (name v)
    (let (buf (vector-ref v 1))
      (if (< 0 (vector-ref v 2))
        ; skipping an oversized frame's bytes as they come, never holding them
        (let (n (if (< (string-len buf) (vector-ref v 2)) (string-len buf) (vector-ref v 2)))
          (begin (vector-set! v 1 (substring buf n (string-len buf))) (vector-set! v 2 (- (vector-ref v 2) n))
                 (if (= (vector-ref v 2) 0) "more" "wait")))
        (let (j (find-byte buf b-nl 0))
          (if (< j 0) (if (< 300 (string-len buf)) "bad frame" "wait")
            (let (line (substring buf 0 j))
              (let (rest (substring buf (+ j 1) (string-len buf)))
                (if (= (vector-ref v 4) 0)
                  (if (string=? line "ok 0") (begin (vector-set! v 1 rest) (vector-set! v 4 1) "more") "sub refused")
                  (let (w (split-from line b-space 0 (list)))
                    (if (and (= (length w) 2) (string=? (list-get w 0) "at"))
                      ; "at -": nothing after the cursor yet (an empty remote store, 0307); the cursor stays
                      (if (string=? (list-get w 1) "-") (begin (vector-set! v 1 rest) "more")
                        (if (= (hex64? (list-get w 1)) 0) "bad frame"
                          (begin (vector-set! v 1 rest) (fs-write-durable (cursor-path name) (list-get w 1)) "more")))
                      (if (and (= (length w) 5) (string=? (list-get w 0) "ev") (= (all-digits? (list-get w 4) 0) 1)
                               (<= (string-len (list-get w 4)) 9))   ; more digits could overflow s32 (lux)
                        (let (n (digits-from (list-get w 4) 0 0))
                          (if (< MAX-EVENT n)
                            (begin (vector-set! v 1 rest) (vector-set! v 2 n)
                                   (refuse name (if (= (hex64? (list-get w 1)) 1) (list-get w 1) "-") "a frame over MAX-EVENT") "more")
                            (if (< (string-len rest) n) "wait"
                              (begin (vector-set! v 1 (substring rest n (string-len rest)))
                                     (fol-admit name v (list-get w 1) (substring rest 0 n))))))
                        "bad frame"))))))))))))
  (define fol-drain (lambda (name v) (let (r (fol-frame name v)) (if (string=? r "more") (fol-drain name v) r))))
  (define peer-follow-data (lambda (name e)
    (let (v (fol name))
      (if (not (string=? (car e) (vector-ref v 0))) "other"
        (begin
          (vector-set! v 5 (now-s))
          (vector-set! v 1 (string-append (vector-ref v 1) (bytes->string (car (cdr e)))))
          (let (r (fol-drain name v)) (if (string=? r "wait") "following" (fol-stop name r))))))))
  (define peer-follow-closed (lambda (name e)
    (if (string=? (car e) (vector-ref (fol name) 0)) (fol-stop name "closed") "other")))
  (define join-commas (lambda (xs acc) (if (null? xs) acc (join-commas (cdr xs) (if (string=? acc "") (car xs) (string-append acc "," (car xs)))))))
  (define pulling? (lambda (name)
    (match (map-get NOSUB name)
      ((some t) (if (< (- (now-s) t) SUB-RETRY-S) 1 (begin (map-delete! NOSUB name) 0)))
      ((none) 0))))
  ; A stream that has delivered nothing for SILENT-S is dead, though no close came: a forwarder sends
  ; "at" every 15 s even when idle (forwarder.wisp KEEP-MS). On 12-07 server3's node, door and gate
  ; restarted, server2's subscription went with them, and its peer heard no close: it took the
  ; stream for live and followed nothing for an hour. Closed here, the follow subscribes again.
  (define SILENT-S 35)   ; two missed keepalives (15 s) and some margin (it was 90: a cut cost 2.5 min, 12-07)
  (define silent? (lambda (name)
    (let (v (fol name)) (if (and (= (following? name) 1) (< SILENT-S (- (now-s) (vector-ref v 5)))) 1 0))))
  (define peer-follow (lambda (name remote-addr local-addr wants)
    (begin
    (if (= (silent? name) 1) (fol-stop name "silent") 0)
    (if (= (following? name) 1) "following"
    (if (= (pulling? name) 1) (peer-pull name remote-addr local-addr wants)
      (match (peer-dial remote-addr)
        ((err e) "remote unreachable")
        ((ok c)
          (match (peer-dial local-addr)
            ((err e) (begin (tcp-close c) "local unreachable"))
            ((ok l)
              (let (after (peer-state name))
                (begin
                  (map-set! FOL name (vector c "" 0 l 0 (now-s)))
                  (tcp-set-active c "active")
                  (tcp-send c (string-append "sub " (if (string=? after "") "-" after) " "
                                             (if (null? wants) "-" (join-commas wants "")) "\n"))
                  "subscribed")))))))))))
  ; a slow tick: subscribe again if the stream closed, copy pending blobs, retry refusals. It dials
  ; when blobs are pending or a transient refusal is due: following never passes through pull-on,
  ; which retries them, so without this a refusal made transient by a missing rule or parent stayed
  ; refused while the peer followed (the desktop, 12-06: three of server3's approve events)
  (define peer-follow-tick (lambda (name remote-addr local-addr wants)
    (let (f (peer-follow name remote-addr local-addr wants))
      (begin
        (if (or (= (match (fs-read-text (blobs-path name)) ((ok t) (if (string=? t "") 0 1)) ((err e) 0)) 1)
                (= (transient-due? (refused-lines name) (now-s)) 1))
          (match (peer-dial remote-addr)
            ((err e) 0)
            ((ok r) (match (peer-dial local-addr)
                      ((err e) (tcp-close r))
                      ((ok l) (begin (settle-blobs name r l (list)) (retry-refused name r l) (tcp-close r) (tcp-close l))))))
          0)
        (with-refused name f)))))

  ; Open both connections and pull until caught up or PULLS pages -> a label:
  ; "more" (call again soon), "copied", "idle", or what failed.
  (define peer-pull (lambda (name remote-addr local-addr wants)
    (match (peer-dial remote-addr)
      ((err e) "remote unreachable")
      ((ok remote)
        (match (peer-dial local-addr)
          ((err e) (begin (tcp-close remote) "local unreachable"))
          ((ok local)
            (let (r (pull-on name remote local wants PULLS))
              (begin (tcp-close remote) (tcp-close local) r))))))))
)
