;; title: violation-registry
;; version: 1.0.0
;; summary: Smart contract to log and verify reported traffic violations
;; description: Manages the complete lifecycle of traffic violations from reporting through verification

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-unauthorized (err u103))
(define-constant err-invalid-status (err u104))
(define-constant err-invalid-type (err u105))
(define-constant err-already-verified (err u106))
(define-constant err-cannot-dispute (err u107))

;; Violation status constants
(define-constant status-pending u1)
(define-constant status-under-review u2)
(define-constant status-verified u3)
(define-constant status-disputed u4)
(define-constant status-dismissed u5)
(define-constant status-paid u6)

;; Violation type constants
(define-constant type-speeding u1)
(define-constant type-red-light u2)
(define-constant type-illegal-parking u3)
(define-constant type-lane-violation u4)
(define-constant type-seatbelt u5)
(define-constant type-phone-usage u6)
(define-constant type-dui u7)
(define-constant type-registration u8)

;; Severity levels
(define-constant severity-minor u1)
(define-constant severity-moderate u2)
(define-constant severity-major u3)
(define-constant severity-critical u4)

;; data vars
(define-data-var violation-counter uint u0)
(define-data-var total-verified-violations uint u0)
(define-data-var total-disputed-violations uint u0)

;; data maps
;; Main violation registry
(define-map violations
  { violation-id: uint }
  {
    vehicle-id: (string-ascii 50),
    driver: principal,
    violation-type: uint,
    severity: uint,
    location: (string-ascii 100),
    reported-by: principal,
    report-block: uint,
    evidence-uri: (string-ascii 200),
    status: uint,
    fine-amount: uint,
    verification-count: uint,
    dispute-reason: (optional (string-ascii 200))
  }
)

;; Track violations by driver
(define-map driver-violations
  { driver: principal, violation-id: uint }
  { active: bool }
)

;; Track violation count per driver
(define-map driver-violation-count
  { driver: principal }
  { count: uint, paid-count: uint }
)

;; Track violations by vehicle
(define-map vehicle-violations
  { vehicle-id: (string-ascii 50), violation-id: uint }
  { active: bool }
)

;; Verification records
(define-map violation-verifications
  { violation-id: uint, verifier: principal }
  {
    verification-time: uint,
    approved: bool,
    notes: (string-ascii 200)
  }
)

;; Authority registry
(define-map authorities
  { authority: principal }
  { authorized: bool, authority-name: (string-ascii 100) }
)

;; Dispute records
(define-map dispute-records
  { violation-id: uint }
  {
    filed-by: principal,
    filed-at-block: uint,
    reason: (string-ascii 200),
    status: uint,
    resolution: (optional (string-ascii 200))
  }
)

;; Violation evidence trail
(define-map evidence-trail
  { violation-id: uint, evidence-id: uint }
  {
    submitted-by: principal,
    submission-block: uint,
    evidence-uri: (string-ascii 200),
    evidence-type: (string-ascii 50)
  }
)

;; Track evidence count per violation
(define-map evidence-count
  { violation-id: uint }
  { count: uint }
)

;; public functions

;; Register authority
(define-public (register-authority (authority principal) (authority-name (string-ascii 100)))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set authorities
      { authority: authority }
      { authorized: true, authority-name: authority-name }
    ))
  )
)

;; Report violation
(define-public (report-violation 
  (vehicle-id (string-ascii 50))
  (driver principal)
  (violation-type uint)
  (severity uint)
  (location (string-ascii 100))
  (evidence-uri (string-ascii 200))
  (fine-amount uint))
  (let
    (
      (new-violation-id (+ (var-get violation-counter) u1))
      (caller tx-sender)
    )
    ;; Verify caller is authorized authority
    (asserts! (default-to false (get authorized (map-get? authorities { authority: caller })))
              err-unauthorized)
    
    ;; Validate violation type
    (asserts! (and (>= violation-type type-speeding) (<= violation-type type-registration))
              err-invalid-type)
    
    ;; Validate severity
    (asserts! (and (>= severity severity-minor) (<= severity severity-critical))
              err-invalid-type)
    
    ;; Create violation record
    (map-set violations
      { violation-id: new-violation-id }
      {
        vehicle-id: vehicle-id,
        driver: driver,
        violation-type: violation-type,
        severity: severity,
        location: location,
        reported-by: caller,
        report-block: stacks-block-height,
        evidence-uri: evidence-uri,
        status: status-pending,
        fine-amount: fine-amount,
        verification-count: u0,
        dispute-reason: none
      }
    )
    
    ;; Link to driver
    (map-set driver-violations
      { driver: driver, violation-id: new-violation-id }
      { active: true }
    )
    
    ;; Update driver violation count
    (map-set driver-violation-count
      { driver: driver }
      { 
        count: (+ (get-driver-violation-count driver) u1),
        paid-count: (get paid-count (default-to { count: u0, paid-count: u0 } 
                                                  (map-get? driver-violation-count { driver: driver })))
      }
    )
    
    ;; Link to vehicle
    (map-set vehicle-violations
      { vehicle-id: vehicle-id, violation-id: new-violation-id }
      { active: true }
    )
    
    ;; Initialize evidence count
    (map-set evidence-count
      { violation-id: new-violation-id }
      { count: u1 }
    )
    
    ;; Add initial evidence
    (map-set evidence-trail
      { violation-id: new-violation-id, evidence-id: u1 }
      {
        submitted-by: caller,
        submission-block: stacks-block-height,
        evidence-uri: evidence-uri,
        evidence-type: "initial-report"
      }
    )
    
    ;; Update counter
    (var-set violation-counter new-violation-id)
    
    (ok new-violation-id)
  )
)

;; Add additional evidence
(define-public (add-evidence 
  (violation-id uint)
  (evidence-uri (string-ascii 200))
  (evidence-type (string-ascii 50)))
  (let
    (
      (violation (unwrap! (map-get? violations { violation-id: violation-id }) err-not-found))
      (caller tx-sender)
      (current-evidence-count (get-evidence-count violation-id))
      (new-evidence-id (+ current-evidence-count u1))
    )
    ;; Only authority or driver can add evidence
    (asserts! (or (is-eq caller (get driver violation))
                  (default-to false (get authorized (map-get? authorities { authority: caller }))))
              err-unauthorized)
    
    ;; Add evidence
    (map-set evidence-trail
      { violation-id: violation-id, evidence-id: new-evidence-id }
      {
        submitted-by: caller,
        submission-block: stacks-block-height,
        evidence-uri: evidence-uri,
        evidence-type: evidence-type
      }
    )
    
    ;; Update evidence count
    (map-set evidence-count
      { violation-id: violation-id }
      { count: new-evidence-id }
    )
    
    (ok new-evidence-id)
  )
)

;; Verify violation
(define-public (verify-violation (violation-id uint) (approved bool) (notes (string-ascii 200)))
  (let
    (
      (violation (unwrap! (map-get? violations { violation-id: violation-id }) err-not-found))
      (caller tx-sender)
    )
    ;; Verify caller is authorized authority
    (asserts! (default-to false (get authorized (map-get? authorities { authority: caller })))
              err-unauthorized)
    
    ;; Cannot verify if already verified or dismissed
    (asserts! (not (or (is-eq (get status violation) status-verified)
                       (is-eq (get status violation) status-dismissed)))
              err-already-verified)
    
    ;; Record verification
    (map-set violation-verifications
      { violation-id: violation-id, verifier: caller }
      {
        verification-time: stacks-block-height,
        approved: approved,
        notes: notes
      }
    )
    
    ;; Update violation
    (let
      (
        (new-verification-count (+ (get verification-count violation) u1))
        (new-status (if approved status-verified status-dismissed))
      )
      (map-set violations
        { violation-id: violation-id }
        (merge violation {
          verification-count: new-verification-count,
          status: new-status
        })
      )
      
      ;; Update global count if verified
      (if approved
        (var-set total-verified-violations (+ (var-get total-verified-violations) u1))
        true
      )
      
      (ok true)
    )
  )
)

;; File dispute
(define-public (file-dispute (violation-id uint) (reason (string-ascii 200)))
  (let
    (
      (violation (unwrap! (map-get? violations { violation-id: violation-id }) err-not-found))
      (caller tx-sender)
    )
    ;; Must be the driver
    (asserts! (is-eq caller (get driver violation)) err-unauthorized)
    
    ;; Can only dispute verified violations
    (asserts! (is-eq (get status violation) status-verified) err-cannot-dispute)
    
    ;; Create dispute record
    (map-set dispute-records
      { violation-id: violation-id }
      {
        filed-by: caller,
        filed-at-block: stacks-block-height,
        reason: reason,
        status: status-under-review,
        resolution: none
      }
    )
    
    ;; Update violation status
    (map-set violations
      { violation-id: violation-id }
      (merge violation {
        status: status-disputed,
        dispute-reason: (some reason)
      })
    )
    
    ;; Update global count
    (var-set total-disputed-violations (+ (var-get total-disputed-violations) u1))
    
    (ok true)
  )
)

;; Resolve dispute
(define-public (resolve-dispute 
  (violation-id uint)
  (approved bool)
  (resolution (string-ascii 200)))
  (let
    (
      (violation (unwrap! (map-get? violations { violation-id: violation-id }) err-not-found))
      (dispute (unwrap! (map-get? dispute-records { violation-id: violation-id }) err-not-found))
      (caller tx-sender)
    )
    ;; Only authority can resolve
    (asserts! (default-to false (get authorized (map-get? authorities { authority: caller })))
              err-unauthorized)
    
    ;; Update dispute record
    (map-set dispute-records
      { violation-id: violation-id }
      (merge dispute {
        status: (if approved status-dismissed status-verified),
        resolution: (some resolution)
      })
    )
    
    ;; Update violation status
    (map-set violations
      { violation-id: violation-id }
      (merge violation {
        status: (if approved status-dismissed status-verified)
      })
    )
    
    (ok true)
  )
)

;; Update violation status (for payment processing)
(define-public (mark-as-paid (violation-id uint))
  (let
    (
      (violation (unwrap! (map-get? violations { violation-id: violation-id }) err-not-found))
    )
    ;; Update violation status
    (map-set violations
      { violation-id: violation-id }
      (merge violation { status: status-paid })
    )
    
    ;; Update driver paid count
    (let
      (
        (driver-stats (default-to { count: u0, paid-count: u0 }
                                   (map-get? driver-violation-count { driver: (get driver violation) })))
      )
      (map-set driver-violation-count
        { driver: (get driver violation) }
        {
          count: (get count driver-stats),
          paid-count: (+ (get paid-count driver-stats) u1)
        }
      )
    )
    
    (ok true)
  )
)

;; read only functions

;; Get violation details
(define-read-only (get-violation (violation-id uint))
  (map-get? violations { violation-id: violation-id })
)

;; Get verification record
(define-read-only (get-verification (violation-id uint) (verifier principal))
  (map-get? violation-verifications { violation-id: violation-id, verifier: verifier })
)

;; Get dispute record
(define-read-only (get-dispute (violation-id uint))
  (map-get? dispute-records { violation-id: violation-id })
)

;; Get evidence
(define-read-only (get-evidence (violation-id uint) (evidence-id uint))
  (map-get? evidence-trail { violation-id: violation-id, evidence-id: evidence-id })
)

;; Get evidence count
(define-read-only (get-evidence-count (violation-id uint))
  (default-to u0 (get count (map-get? evidence-count { violation-id: violation-id })))
)

;; Check if authority
(define-read-only (is-authority (principal-check principal))
  (default-to false (get authorized (map-get? authorities { authority: principal-check })))
)

;; Get driver violation count
(define-read-only (get-driver-violation-count (driver principal))
  (get count (default-to { count: u0, paid-count: u0 } 
                          (map-get? driver-violation-count { driver: driver })))
)

;; Get driver stats
(define-read-only (get-driver-stats (driver principal))
  (default-to { count: u0, paid-count: u0 } (map-get? driver-violation-count { driver: driver }))
)

;; Get total violations
(define-read-only (get-total-violations)
  (var-get violation-counter)
)

;; Get total verified violations
(define-read-only (get-total-verified-violations)
  (var-get total-verified-violations)
)

;; Get total disputed violations
(define-read-only (get-total-disputed-violations)
  (var-get total-disputed-violations)
)

;; Check if violation exists for driver
(define-read-only (has-driver-violation (driver principal) (violation-id uint))
  (default-to false (get active (map-get? driver-violations { driver: driver, violation-id: violation-id })))
)
