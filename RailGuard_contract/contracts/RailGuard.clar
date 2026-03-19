;; RailGuard - Payment Processor Reliability Profiler
;; Profiles payment-processor reliability through settlement speed,
;; failure rates, and chargeback-handling efficiency.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-PROCESSOR-NOT-FOUND  (err u101))
(define-constant ERR-PROCESSOR-EXISTS     (err u102))
(define-constant ERR-INVALID-SCORE        (err u103))
(define-constant ERR-INVALID-AMOUNT       (err u104))
(define-constant ERR-RECORD-NOT-FOUND     (err u105))
(define-constant ERR-INVALID-STATUS       (err u106))
(define-constant ERR-NOT-REPORTER         (err u107))
(define-constant ERR-REPORTER-EXISTS      (err u108))
(define-constant ERR-REPORTER-NOT-FOUND   (err u109))
(define-constant ERR-ZERO-DENOMINATOR     (err u110))
(define-constant ERR-DISPUTE-NOT-FOUND    (err u111))
(define-constant ERR-DISPUTE-CLOSED       (err u112))
(define-constant ERR-ALREADY-DISPUTED     (err u113))

;; Transaction status codes
(define-constant STATUS-PENDING    u0)
(define-constant STATUS-SETTLED    u1)
(define-constant STATUS-FAILED     u2)
(define-constant STATUS-CHARGEBACK u3)

;; Dispute resolution codes
(define-constant DISPUTE-OPEN      u0)
(define-constant DISPUTE-RESOLVED  u1)
(define-constant DISPUTE-ESCALATED u2)

;; Score ceiling (basis points out of 10000)
(define-constant MAX-SCORE u10000)

;; Settlement speed tiers (in Stacks blocks)
;; ~144 blocks/day on Stacks
(define-constant SPEED-TIER-FAST   u144)   ;; ~1 day
(define-constant SPEED-TIER-MEDIUM u432)   ;; ~3 days
(define-constant SPEED-TIER-SLOW   u1008)  ;; ~7 days

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var next-processor-id uint u1)
(define-data-var next-record-id     uint u1)
(define-data-var next-dispute-id    uint u1)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Approved reporters who can submit transaction records
(define-map reporters
  { reporter: principal }
  {
    active:       bool,
    added-at:     uint,
    record-count: uint
  }
)

;; Core processor registry
(define-map processors
  { processor-id: uint }
  {
    name:                    (string-ascii 64),
    owner:                   principal,
    registered-at:           uint,
    active:                  bool,
    ;; Volume and transaction counters
    total-volume:            uint,
    total-txs:               uint,
    settled-txs:             uint,
    failed-txs:              uint,
    chargeback-txs:          uint,
    ;; Settlement speed tracking
    total-settle-blocks:     uint,
    fast-settlements:        uint,
    medium-settlements:      uint,
    slow-settlements:        uint,
    ;; Chargeback handling stats
    chargebacks-resolved:    uint,
    chargebacks-escalated:   uint,
    total-chargeback-blocks: uint,
    avg-chargeback-blocks:   uint,
    ;; Reliability score (0-10000 basis points)
    reliability-score:       uint,
    score-updated-at:        uint
  }
)

;; Reverse lookup: owner principal -> processor-id
(define-map processor-by-owner
  { owner: principal }
  { processor-id: uint }
)

;; Individual transaction records
(define-map transaction-records
  { record-id: uint }
  {
    processor-id:  uint,
    reporter:      principal,
    submitted-at:  uint,
    settled-at:    uint,
    amount:        uint,
    status:        uint,
    settle-blocks: uint,
    has-dispute:   bool,
    dispute-id:    uint
  }
)

;; Dispute records for chargeback handling
(define-map disputes
  { dispute-id: uint }
  {
    record-id:       uint,
    processor-id:    uint,
    opened-at:       uint,
    closed-at:       uint,
    resolution:      uint,
    resolved-blocks: uint
  }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (is-active-reporter-private)
  (match (map-get? reporters { reporter: tx-sender })
    entry (get active entry)
    false
  )
)

(define-private (processor-exists (processor-id uint))
  (is-some (map-get? processors { processor-id: processor-id }))
)

;; Safe division - returns 0 when denominator is 0
(define-private (safe-div (num uint) (den uint))
  (if (is-eq den u0)
    u0
    (/ num den)
  )
)

;; Classify settlement speed into tier: u0=fast, u1=medium, u2=slow
(define-private (classify-speed (blocks uint))
  (if (<= blocks SPEED-TIER-FAST)
    u0
    (if (<= blocks SPEED-TIER-MEDIUM)
      u1
      u2
    )
  )
)

;; Compute reliability score in basis points (0-10000).
;; Weights:
;;   Settlement success rate  : 50%  (5000 bp)
;;   Fast settlement rate     : 20%  (2000 bp)
;;   Low failure rate         : 15%  (1500 bp)
;;   Chargeback resolution    : 15%  (1500 bp)
(define-private (compute-score
    (total-txs           uint)
    (settled-txs         uint)
    (failed-txs          uint)
    (chargeback-txs      uint)
    (fast-settlements    uint)
    (chargebacks-resolved uint)
  )
  (if (is-eq total-txs u0)
    u0
    (let (
      (success-component
        (safe-div (* settled-txs u5000) total-txs))
      (speed-component
        (if (is-eq settled-txs u0)
          u0
          (safe-div (* fast-settlements u2000) settled-txs)))
      (failure-rate-bps
        (safe-div (* failed-txs u10000) total-txs))
      (failure-component
        (if (>= failure-rate-bps u10000)
          u0
          (safe-div (* (- u10000 failure-rate-bps) u1500) u10000)))
      (chargeback-component
        (if (is-eq chargeback-txs u0)
          u1500
          (safe-div (* chargebacks-resolved u1500) chargeback-txs)))
      (raw-score
        (+ success-component
           (+ speed-component
              (+ failure-component chargeback-component))))
    )
      (if (> raw-score MAX-SCORE) MAX-SCORE raw-score)
    )
  )
)

;; Recalculate and persist the reliability score for a processor.
;; Returns the new score, or u0 if processor not found.
(define-private (refresh-score (processor-id uint))
  (match (map-get? processors { processor-id: processor-id })
    proc
      (let (
        (new-score (compute-score
          (get total-txs proc)
          (get settled-txs proc)
          (get failed-txs proc)
          (get chargeback-txs proc)
          (get fast-settlements proc)
          (get chargebacks-resolved proc)
        ))
      )
        (map-set processors { processor-id: processor-id }
          (merge proc {
            reliability-score: new-score,
            score-updated-at:  stacks-block-height
          })
        )
        new-score
      )
    u0
  )
)

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

;; Add a trusted reporter who may submit transaction records
(define-public (add-reporter (reporter principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (asserts! (is-none (map-get? reporters { reporter: reporter }))
              ERR-REPORTER-EXISTS)
    (map-set reporters { reporter: reporter }
      {
        active:       true,
        added-at:     stacks-block-height,
        record-count: u0
      }
    )
    (ok true)
  )
)

;; Deactivate a reporter
(define-public (remove-reporter (reporter principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (match (map-get? reporters { reporter: reporter })
      entry
        (begin
          (map-set reporters { reporter: reporter }
            (merge entry { active: false })
          )
          (ok true)
        )
      ERR-REPORTER-NOT-FOUND
    )
  )
)

;; ============================================================
;; PROCESSOR MANAGEMENT
;; ============================================================

;; Register a new payment processor profile
(define-public (register-processor (name (string-ascii 64)))
  (let (
    (pid (var-get next-processor-id))
  )
    (asserts! (is-none (map-get? processor-by-owner { owner: tx-sender }))
              ERR-PROCESSOR-EXISTS)
    (map-set processors { processor-id: pid }
      {
        name:                    name,
        owner:                   tx-sender,
        registered-at:           stacks-block-height,
        active:                  true,
        total-volume:            u0,
        total-txs:               u0,
        settled-txs:             u0,
        failed-txs:              u0,
        chargeback-txs:          u0,
        total-settle-blocks:     u0,
        fast-settlements:        u0,
        medium-settlements:      u0,
        slow-settlements:        u0,
        chargebacks-resolved:    u0,
        chargebacks-escalated:   u0,
        total-chargeback-blocks: u0,
        avg-chargeback-blocks:   u0,
        reliability-score:       u0,
        score-updated-at:        stacks-block-height
      }
    )
    (map-set processor-by-owner { owner: tx-sender } { processor-id: pid })
    (var-set next-processor-id (+ pid u1))
    (ok pid)
  )
)

;; Deactivate a processor (callable by processor owner or contract owner)
(define-public (deactivate-processor (processor-id uint))
  (match (map-get? processors { processor-id: processor-id })
    proc
      (begin
        (asserts!
          (or (is-owner) (is-eq tx-sender (get owner proc)))
          ERR-NOT-AUTHORIZED)
        (map-set processors { processor-id: processor-id }
          (merge proc { active: false })
        )
        (ok true)
      )
    ERR-PROCESSOR-NOT-FOUND
  )
)

;; Reactivate a previously deactivated processor (contract owner only)
(define-public (reactivate-processor (processor-id uint))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (match (map-get? processors { processor-id: processor-id })
      proc
        (begin
          (map-set processors { processor-id: processor-id }
            (merge proc { active: true })
          )
          (ok true)
        )
      ERR-PROCESSOR-NOT-FOUND
    )
  )
)

;; ============================================================
;; TRANSACTION RECORD SUBMISSION
;; ============================================================

;; Submit a transaction record for a processor.
;; status must be STATUS-PENDING (u0), STATUS-SETTLED (u1), or STATUS-FAILED (u2).
;; For chargebacks, first submit as settled, then call report-chargeback.
;; settle-blocks: number of Stacks blocks from initiation to settlement
;;                (only meaningful when status=STATUS-SETTLED, pass u0 otherwise)
(define-public (submit-record
    (processor-id  uint)
    (amount        uint)
    (status        uint)
    (settle-blocks uint)
  )
  (let (
    (rid (var-get next-record-id))
  )
    (asserts! (is-active-reporter-private) ERR-NOT-REPORTER)
    (asserts! (processor-exists processor-id) ERR-PROCESSOR-NOT-FOUND)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (asserts!
      (or (is-eq status STATUS-PENDING)
          (or (is-eq status STATUS-SETTLED) (is-eq status STATUS-FAILED)))
      ERR-INVALID-STATUS)
    (let (
      (proc (unwrap! (map-get? processors { processor-id: processor-id })
                     ERR-PROCESSOR-NOT-FOUND))
      (is-settled   (is-eq status STATUS-SETTLED))
      (is-failed    (is-eq status STATUS-FAILED))
      (speed-class  (classify-speed settle-blocks))
    )
      ;; Persist the transaction record
      (map-set transaction-records { record-id: rid }
        {
          processor-id:  processor-id,
          reporter:      tx-sender,
          submitted-at:  stacks-block-height,
          settled-at:    (if is-settled stacks-block-height u0),
          amount:        amount,
          status:        status,
          settle-blocks: settle-blocks,
          has-dispute:   false,
          dispute-id:    u0
        }
      )
      ;; Update processor aggregate counters
      (map-set processors { processor-id: processor-id }
        (merge proc {
          total-volume:        (+ (get total-volume proc) amount),
          total-txs:           (+ (get total-txs proc) u1),
          settled-txs:         (+ (get settled-txs proc)
                                   (if is-settled u1 u0)),
          failed-txs:          (+ (get failed-txs proc)
                                   (if is-failed u1 u0)),
          total-settle-blocks: (+ (get total-settle-blocks proc)
                                   (if is-settled settle-blocks u0)),
          fast-settlements:    (+ (get fast-settlements proc)
                                   (if (and is-settled (is-eq speed-class u0)) u1 u0)),
          medium-settlements:  (+ (get medium-settlements proc)
                                   (if (and is-settled (is-eq speed-class u1)) u1 u0)),
          slow-settlements:    (+ (get slow-settlements proc)
                                   (if (and is-settled (is-eq speed-class u2)) u1 u0))
        })
      )
      ;; Increment reporter record count
      (match (map-get? reporters { reporter: tx-sender })
        rep
          (map-set reporters { reporter: tx-sender }
            (merge rep { record-count: (+ (get record-count rep) u1) })
          )
        false
      )
      (var-set next-record-id (+ rid u1))
      ;; Recompute and persist reliability score
      (refresh-score processor-id)
      (ok rid)
    )
  )
)

;; ============================================================
;; CHARGEBACK REPORTING
;; ============================================================

;; Report a chargeback against an existing settled record.
;; Opens a dispute and decrements settled-txs for the processor.
(define-public (report-chargeback (record-id uint))
  (let (
    (did (var-get next-dispute-id))
  )
    (asserts! (is-active-reporter-private) ERR-NOT-REPORTER)
    (match (map-get? transaction-records { record-id: record-id })
      record
        (let (
          (pid  (get processor-id record))
          (proc (unwrap! (map-get? processors { processor-id: pid })
                         ERR-PROCESSOR-NOT-FOUND))
        )
          (asserts! (is-eq (get status record) STATUS-SETTLED) ERR-INVALID-STATUS)
          (asserts! (not (get has-dispute record)) ERR-ALREADY-DISPUTED)
          ;; Open a new dispute
          (map-set disputes { dispute-id: did }
            {
              record-id:       record-id,
              processor-id:    pid,
              opened-at:       stacks-block-height,
              closed-at:       u0,
              resolution:      DISPUTE-OPEN,
              resolved-blocks: u0
            }
          )
          ;; Update record status and link dispute
          (map-set transaction-records { record-id: record-id }
            (merge record {
              status:      STATUS-CHARGEBACK,
              has-dispute: true,
              dispute-id:  did
            })
          )
          ;; Update processor: increment chargeback count, decrement settled count
          (map-set processors { processor-id: pid }
            (merge proc {
              chargeback-txs: (+ (get chargeback-txs proc) u1),
              settled-txs:    (if (> (get settled-txs proc) u0)
                                (- (get settled-txs proc) u1)
                                u0)
            })
          )
          (var-set next-dispute-id (+ did u1))
          (refresh-score pid)
          (ok did)
        )
      ERR-RECORD-NOT-FOUND
    )
  )
)

;; Resolve or escalate an open chargeback dispute.
;; resolution: DISPUTE-RESOLVED (u1) = processor handled it; DISPUTE-ESCALATED (u2) = unresolved
(define-public (resolve-dispute (dispute-id uint) (resolution uint))
  (begin
    (asserts! (is-active-reporter-private) ERR-NOT-REPORTER)
    (asserts!
      (or (is-eq resolution DISPUTE-RESOLVED) (is-eq resolution DISPUTE-ESCALATED))
      ERR-INVALID-STATUS)
    (match (map-get? disputes { dispute-id: dispute-id })
      dispute
        (begin
          (asserts! (is-eq (get resolution dispute) DISPUTE-OPEN) ERR-DISPUTE-CLOSED)
          (let (
            (pid              (get processor-id dispute))
            (resolve-blks     (- stacks-block-height (get opened-at dispute)))
            (proc (unwrap! (map-get? processors { processor-id: pid })
                           ERR-PROCESSOR-NOT-FOUND))
            (new-resolved
              (if (is-eq resolution DISPUTE-RESOLVED)
                (+ (get chargebacks-resolved proc) u1)
                (get chargebacks-resolved proc)))
            (new-escalated
              (if (is-eq resolution DISPUTE-ESCALATED)
                (+ (get chargebacks-escalated proc) u1)
                (get chargebacks-escalated proc)))
            (new-total-cb-blks
              (+ (get total-chargeback-blocks proc) resolve-blks))
            (closed-count (+ new-resolved new-escalated))
          )
            ;; Close the dispute
            (map-set disputes { dispute-id: dispute-id }
              (merge dispute {
                closed-at:       stacks-block-height,
                resolution:      resolution,
                resolved-blocks: resolve-blks
              })
            )
            ;; Update processor chargeback handling metrics
            (map-set processors { processor-id: pid }
              (merge proc {
                chargebacks-resolved:    new-resolved,
                chargebacks-escalated:   new-escalated,
                total-chargeback-blocks: new-total-cb-blks,
                avg-chargeback-blocks:   (safe-div new-total-cb-blks closed-count)
              })
            )
            (refresh-score pid)
            (ok resolve-blks)
          )
        )
      ERR-DISPUTE-NOT-FOUND
    )
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

;; Retrieve the full processor data map entry
(define-read-only (get-processor (processor-id uint))
  (match (map-get? processors { processor-id: processor-id })
    proc (ok proc)
    ERR-PROCESSOR-NOT-FOUND
  )
)

;; Reverse-lookup: get processor-id by owner principal
(define-read-only (get-processor-id-by-owner (owner principal))
  (match (map-get? processor-by-owner { owner: owner })
    entry (ok (get processor-id entry))
    ERR-PROCESSOR-NOT-FOUND
  )
)

;; Get the current reliability score (0-10000 basis points)
(define-read-only (get-reliability-score (processor-id uint))
  (match (map-get? processors { processor-id: processor-id })
    proc (ok (get reliability-score proc))
    ERR-PROCESSOR-NOT-FOUND
  )
)

;; Get settlement speed statistics
(define-read-only (get-settlement-stats (processor-id uint))
  (match (map-get? processors { processor-id: processor-id })
    proc
      (ok {
        total-settled:      (get settled-txs proc),
        fast-settlements:   (get fast-settlements proc),
        medium-settlements: (get medium-settlements proc),
        slow-settlements:   (get slow-settlements proc),
        avg-settle-blocks:
          (safe-div (get total-settle-blocks proc) (get settled-txs proc))
      })
    ERR-PROCESSOR-NOT-FOUND
  )
)

;; Get failure rate in basis points (0-10000)
(define-read-only (get-failure-rate (processor-id uint))
  (match (map-get? processors { processor-id: processor-id })
    proc
      (ok (safe-div (* (get failed-txs proc) u10000)
                    (get total-txs proc)))
    ERR-PROCESSOR-NOT-FOUND
  )
)

;; Get chargeback statistics
(define-read-only (get-chargeback-stats (processor-id uint))
  (match (map-get? processors { processor-id: processor-id })
    proc
      (ok {
        total-chargebacks:     (get chargeback-txs proc),
        chargebacks-resolved:  (get chargebacks-resolved proc),
        chargebacks-escalated: (get chargebacks-escalated proc),
        avg-resolution-blocks: (get avg-chargeback-blocks proc),
        chargeback-rate-bps:
          (safe-div (* (get chargeback-txs proc) u10000)
                    (get total-txs proc))
      })
    ERR-PROCESSOR-NOT-FOUND
  )
)

;; Get a single transaction record
(define-read-only (get-record (record-id uint))
  (match (map-get? transaction-records { record-id: record-id })
    record (ok record)
    ERR-RECORD-NOT-FOUND
  )
)

;; Get a dispute record
(define-read-only (get-dispute (dispute-id uint))
  (match (map-get? disputes { dispute-id: dispute-id })
    dispute (ok dispute)
    ERR-DISPUTE-NOT-FOUND
  )
)

;; Get reporter info
(define-read-only (get-reporter (reporter principal))
  (match (map-get? reporters { reporter: reporter })
    entry (ok entry)
    ERR-REPORTER-NOT-FOUND
  )
)

;; Check whether a given principal is an active reporter
(define-read-only (is-active-reporter (reporter principal))
  (match (map-get? reporters { reporter: reporter })
    entry (ok (get active entry))
    (ok false)
  )
)

;; Compare two processors by reliability score.
;; Returns: u0 = equal, u1 = processor-a higher, u2 = processor-b higher
(define-read-only (compare-processors (processor-a uint) (processor-b uint))
  (let (
    (score-a (match (map-get? processors { processor-id: processor-a })
               p (get reliability-score p)
               u0))
    (score-b (match (map-get? processors { processor-id: processor-b })
               p (get reliability-score p)
               u0))
  )
    (ok (if (is-eq score-a score-b)
          u0
          (if (> score-a score-b) u1 u2)))
  )
)

;; Get a concise scorecard summary for a processor
(define-read-only (get-scorecard (processor-id uint))
  (match (map-get? processors { processor-id: processor-id })
    proc
      (let (
        (ttx (get total-txs proc))
      )
        (ok {
          name:               (get name proc),
          active:             (get active proc),
          reliability-score:  (get reliability-score proc),
          total-txs:          ttx,
          total-volume:       (get total-volume proc),
          settled-txs:        (get settled-txs proc),
          failed-txs:         (get failed-txs proc),
          chargeback-txs:     (get chargeback-txs proc),
          avg-settle-blocks:
            (safe-div (get total-settle-blocks proc)
                      (get settled-txs proc)),
          failure-rate-bps:
            (safe-div (* (get failed-txs proc) u10000) ttx),
          chargeback-rate-bps:
            (safe-div (* (get chargeback-txs proc) u10000) ttx),
          score-updated-at:   (get score-updated-at proc)
        })
      )
    ERR-PROCESSOR-NOT-FOUND
  )
)

;; Get global contract usage counters
(define-read-only (get-contract-stats)
  (ok {
    total-processors: (- (var-get next-processor-id) u1),
    total-records:    (- (var-get next-record-id)    u1),
    total-disputes:   (- (var-get next-dispute-id)   u1)
  })
)
