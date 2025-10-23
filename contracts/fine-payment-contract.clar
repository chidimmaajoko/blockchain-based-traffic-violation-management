;; title: fine-payment-contract
;; version: 1.0.0
;; summary: Smart contract to automate fine payments and update violation records after settlement
;; description: Handles payment processing, refunds, and payment plan management for traffic violations

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-not-found (err u201))
(define-constant err-already-paid (err u202))
(define-constant err-unauthorized (err u203))
(define-constant err-insufficient-payment (err u204))
(define-constant err-invalid-amount (err u205))
(define-constant err-payment-plan-active (err u206))
(define-constant err-refund-not-allowed (err u207))

;; Payment status constants
(define-constant payment-status-pending u1)
(define-constant payment-status-partial u2)
(define-constant payment-status-completed u3)
(define-constant payment-status-refunded u4)
(define-constant payment-status-overdue u5)

;; data vars
(define-data-var payment-counter uint u0)
(define-data-var total-fines-collected uint u0)
(define-data-var total-refunds-issued uint u0)
(define-data-var payment-plan-counter uint u0)

;; data maps
;; Payment records
(define-map payments
  { payment-id: uint }
  {
    violation-id: uint,
    payer: principal,
    amount-due: uint,
    amount-paid: uint,
    payment-block: uint,
    status: uint,
    payment-deadline: uint
  }
)

;; Link violations to payments
(define-map violation-payments
  { violation-id: uint }
  { payment-id: uint, fully-paid: bool }
)

;; Payment plans
(define-map payment-plans
  { plan-id: uint }
  {
    payment-id: uint,
    payer: principal,
    total-amount: uint,
    installment-amount: uint,
    installments-paid: uint,
    total-installments: uint,
    next-due-block: uint,
    active: bool
  }
)

;; Installment records
(define-map installments
  { plan-id: uint, installment-number: uint }
  {
    amount: uint,
    paid-block: uint,
    paid: bool
  }
)

;; Refund records
(define-map refunds
  { refund-id: uint }
  {
    payment-id: uint,
    recipient: principal,
    amount: uint,
    reason: (string-ascii 200),
    refund-block: uint
  }
)

;; Driver payment history
(define-map driver-payment-stats
  { driver: principal }
  {
    total-paid: uint,
    total-violations-paid: uint,
    active-payment-plans: uint
  }
)

;; Payment receipts
(define-map payment-receipts
  { payment-id: uint }
  {
    receipt-hash: (buff 32),
    issued-block: uint
  }
)

;; public functions

;; Create payment record for violation
(define-public (create-payment (violation-id uint) (payer principal) (amount uint) (deadline-blocks uint))
  (let
    (
      (new-payment-id (+ (var-get payment-counter) u1))
      (payment-deadline (+ stacks-block-height deadline-blocks))
    )
    ;; Validate amount
    (asserts! (> amount u0) err-invalid-amount)
    
    ;; Check violation doesn't already have payment
    (asserts! (is-none (map-get? violation-payments { violation-id: violation-id }))
              err-already-paid)
    
    ;; Create payment record
    (map-set payments
      { payment-id: new-payment-id }
      {
        violation-id: violation-id,
        payer: payer,
        amount-due: amount,
        amount-paid: u0,
        payment-block: stacks-block-height,
        status: payment-status-pending,
        payment-deadline: payment-deadline
      }
    )
    
    ;; Link violation to payment
    (map-set violation-payments
      { violation-id: violation-id }
      { payment-id: new-payment-id, fully-paid: false }
    )
    
    ;; Update counter
    (var-set payment-counter new-payment-id)
    
    (ok new-payment-id)
  )
)

;; Process payment
(define-public (pay-fine (payment-id uint) (amount uint))
  (let
    (
      (payment (unwrap! (map-get? payments { payment-id: payment-id }) err-not-found))
      (caller tx-sender)
      (remaining-amount (- (get amount-due payment) (get amount-paid payment)))
    )
    ;; Verify payer
    (asserts! (is-eq caller (get payer payment)) err-unauthorized)
    
    ;; Verify not already paid
    (asserts! (not (is-eq (get status payment) payment-status-completed)) err-already-paid)
    
    ;; Validate amount
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (<= amount remaining-amount) err-invalid-amount)
    
    ;; Transfer payment
    (try! (stx-transfer? amount caller (as-contract tx-sender)))
    
    ;; Calculate new paid amount and status
    (let
      (
        (new-amount-paid (+ (get amount-paid payment) amount))
        (new-status (if (is-eq new-amount-paid (get amount-due payment))
                       payment-status-completed
                       payment-status-partial))
      )
      ;; Update payment record
      (map-set payments
        { payment-id: payment-id }
        (merge payment {
          amount-paid: new-amount-paid,
          status: new-status
        })
      )
      
      ;; Update violation payment status if fully paid
      (if (is-eq new-status payment-status-completed)
        (map-set violation-payments
          { violation-id: (get violation-id payment) }
          { payment-id: payment-id, fully-paid: true }
        )
        true
      )
      
      ;; Generate receipt
      (map-set payment-receipts
        { payment-id: payment-id }
        {
          receipt-hash: (keccak256 (concat (unwrap-panic (to-consensus-buff? payment-id))
                                           (unwrap-panic (to-consensus-buff? amount)))),
          issued-block: stacks-block-height
        }
      )
      
      ;; Update driver stats
      (let
        (
          (driver-stats (default-to { total-paid: u0, total-violations-paid: u0, active-payment-plans: u0 }
                                     (map-get? driver-payment-stats { driver: caller })))
        )
        (map-set driver-payment-stats
          { driver: caller }
          {
            total-paid: (+ (get total-paid driver-stats) amount),
            total-violations-paid: (if (is-eq new-status payment-status-completed)
                                      (+ (get total-violations-paid driver-stats) u1)
                                      (get total-violations-paid driver-stats)),
            active-payment-plans: (get active-payment-plans driver-stats)
          }
        )
      )
      
      ;; Update global stats
      (var-set total-fines-collected (+ (var-get total-fines-collected) amount))
      
      (ok new-status)
    )
  )
)

;; Create payment plan
(define-public (create-payment-plan 
  (payment-id uint)
  (installment-amount uint)
  (total-installments uint)
  (blocks-per-installment uint))
  (let
    (
      (payment (unwrap! (map-get? payments { payment-id: payment-id }) err-not-found))
      (caller tx-sender)
      (new-plan-id (+ (var-get payment-plan-counter) u1))
    )
    ;; Verify payer
    (asserts! (is-eq caller (get payer payment)) err-unauthorized)
    
    ;; Verify payment not completed
    (asserts! (not (is-eq (get status payment) payment-status-completed)) err-already-paid)
    
    ;; Validate plan parameters
    (asserts! (>= (* installment-amount total-installments) (get amount-due payment))
              err-invalid-amount)
    
    ;; Create payment plan
    (map-set payment-plans
      { plan-id: new-plan-id }
      {
        payment-id: payment-id,
        payer: caller,
        total-amount: (get amount-due payment),
        installment-amount: installment-amount,
        installments-paid: u0,
        total-installments: total-installments,
        next-due-block: (+ stacks-block-height blocks-per-installment),
        active: true
      }
    )
    
    ;; Update driver stats
    (let
      (
        (driver-stats (default-to { total-paid: u0, total-violations-paid: u0, active-payment-plans: u0 }
                                   (map-get? driver-payment-stats { driver: caller })))
      )
      (map-set driver-payment-stats
        { driver: caller }
        (merge driver-stats {
          active-payment-plans: (+ (get active-payment-plans driver-stats) u1)
        })
      )
    )
    
    ;; Update counter
    (var-set payment-plan-counter new-plan-id)
    
    (ok new-plan-id)
  )
)

;; Pay installment
(define-public (pay-installment (plan-id uint))
  (let
    (
      (plan (unwrap! (map-get? payment-plans { plan-id: plan-id }) err-not-found))
      (caller tx-sender)
      (next-installment-num (+ (get installments-paid plan) u1))
    )
    ;; Verify payer
    (asserts! (is-eq caller (get payer plan)) err-unauthorized)
    
    ;; Verify plan is active
    (asserts! (get active plan) err-not-found)
    
    ;; Pay via main payment function
    (try! (pay-fine (get payment-id plan) (get installment-amount plan)))
    
    ;; Record installment
    (map-set installments
      { plan-id: plan-id, installment-number: next-installment-num }
      {
        amount: (get installment-amount plan),
        paid-block: stacks-block-height,
        paid: true
      }
    )
    
    ;; Update plan
    (let
      (
        (new-installments-paid next-installment-num)
        (plan-complete (is-eq new-installments-paid (get total-installments plan)))
      )
      (map-set payment-plans
        { plan-id: plan-id }
        (merge plan {
          installments-paid: new-installments-paid,
          active: (not plan-complete)
        })
      )
      
      ;; Update driver stats if plan complete
      (if plan-complete
        (let
          (
            (driver-stats (default-to { total-paid: u0, total-violations-paid: u0, active-payment-plans: u0 }
                                       (map-get? driver-payment-stats { driver: caller })))
          )
          (map-set driver-payment-stats
            { driver: caller }
            (merge driver-stats {
              active-payment-plans: (- (get active-payment-plans driver-stats) u1)
            })
          )
        )
        true
      )
      
      (ok plan-complete)
    )
  )
)

;; Issue refund
(define-public (issue-refund (payment-id uint) (reason (string-ascii 200)))
  (let
    (
      (payment (unwrap! (map-get? payments { payment-id: payment-id }) err-not-found))
      (caller tx-sender)
      (refund-amount (get amount-paid payment))
    )
    ;; Only contract owner can issue refunds
    (asserts! (is-eq caller contract-owner) err-owner-only)
    
    ;; Verify payment has been made
    (asserts! (> refund-amount u0) err-refund-not-allowed)
    
    ;; Transfer refund
    (try! (as-contract (stx-transfer? refund-amount tx-sender (get payer payment))))
    
    ;; Update payment status
    (map-set payments
      { payment-id: payment-id }
      (merge payment {
        status: payment-status-refunded,
        amount-paid: u0
      })
    )
    
    ;; Update violation payment status
    (map-set violation-payments
      { violation-id: (get violation-id payment) }
      { payment-id: payment-id, fully-paid: false }
    )
    
    ;; Update global stats
    (var-set total-refunds-issued (+ (var-get total-refunds-issued) refund-amount))
    
    (ok refund-amount)
  )
)

;; read only functions

;; Get payment info
(define-read-only (get-payment (payment-id uint))
  (map-get? payments { payment-id: payment-id })
)

;; Get payment by violation
(define-read-only (get-violation-payment (violation-id uint))
  (map-get? violation-payments { violation-id: violation-id })
)

;; Get payment plan
(define-read-only (get-payment-plan (plan-id uint))
  (map-get? payment-plans { plan-id: plan-id })
)

;; Get installment
(define-read-only (get-installment (plan-id uint) (installment-number uint))
  (map-get? installments { plan-id: plan-id, installment-number: installment-number })
)

;; Get driver payment stats
(define-read-only (get-driver-payment-stats (driver principal))
  (default-to { total-paid: u0, total-violations-paid: u0, active-payment-plans: u0 }
              (map-get? driver-payment-stats { driver: driver }))
)

;; Get receipt
(define-read-only (get-receipt (payment-id uint))
  (map-get? payment-receipts { payment-id: payment-id })
)

;; Get total fines collected
(define-read-only (get-total-fines-collected)
  (var-get total-fines-collected)
)

;; Get total refunds issued
(define-read-only (get-total-refunds-issued)
  (var-get total-refunds-issued)
)

;; Check if payment is overdue
(define-read-only (is-payment-overdue (payment-id uint))
  (match (map-get? payments { payment-id: payment-id })
    payment (and (< (get payment-deadline payment) stacks-block-height)
                 (not (is-eq (get status payment) payment-status-completed)))
    false
  )
)
