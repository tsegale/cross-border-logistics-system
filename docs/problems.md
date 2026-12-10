# RFC 9457 Problem Details Registry

Extension members never reuse the standard member names (`type`, `title`, `status`, `detail`, `instance`):
`status` is always the HTTP status code. Phase 1's `account-not-active` used `status` for the account status; since
Phase 2 that member is `accountStatus`.

Every error emitted by `banking-service`, `logistics-service` and `notification-service` uses `Content-Type: application/problem+json` ([RFC 9457](https://www.rfc-editor.org/rfc/rfc9457)) with a stable `type` URI under `https://freightflow.dev/problems/<slug>`.

## Common Problem Types (`banking-service`, `logistics-service`, `notification-service`)

| `type` URI | HTTP Status | Title | Extension Fields | When Returned |
| --- | --- | --- | --- | --- |
| `https://freightflow.dev/problems/validation-failed` | `400 Bad Request` | Request validation failed | `errors: [{field, message}]` | Bean Validation constraint failure on request DTO fields |
| `https://freightflow.dev/problems/invalid-request-body` | `400 Bad Request` | Invalid request body | — | Malformed JSON body or unrecognized enum value |
| `https://freightflow.dev/problems/invalid-argument` | `400 Bad Request` | Invalid request argument | — | Domain argument violation (e.g., excess minor-unit precision). The detail is passed on only when it was written for the caller (`InvalidRequestException`); any other illegal argument gets a generic detail (ADR 0042) |
| `https://freightflow.dev/problems/unsupported-currency` | `400 Bad Request` | Unsupported currency | `currency`, `supportedCurrencies` | Currency is not in `{NAD, ZAR, EUR}` |
| `https://freightflow.dev/problems/invalid-account-number` | `400 Bad Request` | Invalid account number | `accountNumber` | Account number fails `FF<2 check digits><CCY><9 digits>` format or ISO 7064 MOD 97-10 check digits |
| `https://freightflow.dev/problems/invalid-cursor` | `400 Bad Request` | Invalid pagination cursor | — | Malformed Base64URL keyset cursor, mismatched scope/filter, or invalid `size` parameter |
| `https://freightflow.dev/problems/idempotency-key-missing` | `400 Bad Request` | Missing or invalid Idempotency-Key header | — | `Idempotency-Key` header is missing, blank, or exceeds 128 characters |
| `https://freightflow.dev/problems/idempotency-key-payload-mismatch` | `422 Unprocessable Content` | Idempotency-Key reused with different request payload | — | Same `(scope, Idempotency-Key)` replayed with a different canonical SHA-256 request hash |
| `https://freightflow.dev/problems/idempotency-key-in-flight` | `409 Conflict` (`Retry-After: 1`) | Request with this Idempotency-Key is currently in flight | — | Concurrent request holds the transactional advisory lock or `IN_PROGRESS` record for the same key |
| `https://freightflow.dev/problems/database-unavailable` | `503 Service Unavailable` (`Retry-After: 5`) | Temporarily unavailable | — | PostgreSQL connection pool cannot reach the service database |
| `https://freightflow.dev/problems/lock-timeout` | `503 Service Unavailable` (`Retry-After: 1`) | Resource busy | — | SQLSTATE `55P03`: a row lock was not granted within its lock timeout. The transaction rolled back; retry the same request with the same `Idempotency-Key` |
| `https://freightflow.dev/problems/transaction-conflict` | `409 Conflict` (`Retry-After: 1`) | Transaction conflict | — | SQLSTATE `40P01` (deadlock) or `40001` (serialization failure). The transaction rolled back; retry the same request |
| `https://freightflow.dev/problems/data-conflict` | `409 Conflict` | Conflicting data | — | A database constraint rejected the write (for example two requests racing on a unique key). The constraint name is only in the log |
| `https://freightflow.dev/problems/unauthenticated` | `401 Unauthorized` (`WWW-Authenticate: Bearer`) | Authentication required | none | No bearer token, or one the service rejects: not RS256 from the realm, wrong issuer, not for this service's audience, expired (ADR 0017) |
| `https://freightflow.dev/problems/forbidden` | `403 Forbidden` | Forbidden | none | The caller's role may not use this endpoint, or a customer acts for an organisation other than its own (ADR 0018). Someone else's object is a 404 instead |
| `https://freightflow.dev/problems/issuer-unavailable` | `503 Service Unavailable` (`Retry-After: 5`) | Token cannot be verified right now | none | Keycloak's keys cannot be fetched: retry with the same token |
| `https://freightflow.dev/problems/caller-not-allowed` | `403 Forbidden` | Caller not allowed | none | The client certificate is from the internal CA but not one this service takes requests from (`freightflow.tls.allowed-callers`, ADR 0040). Checked before the bearer token; a client without a certificate from the CA does not get past the TLS handshake |
| `https://freightflow.dev/problems/internal-error` | `500 Internal Server Error` | Internal error | — | Anything unexpected. The detail is generic; the cause is only in the service log |

---

## `banking-service` Problem Types

| `type` URI | HTTP Status | Title | Extension Fields | When Returned |
| --- | --- | --- | --- | --- |
| `https://freightflow.dev/problems/account-not-found` | `404 Not Found` | Account not found | `identifier` | Account UUID or account number does not exist |
| `https://freightflow.dev/problems/account-not-active` | `409 Conflict` | Account is not active | `accountNumber`, `accountStatus` | Attempted posting or status change on a `FROZEN` or `CLOSED` account |
| `https://freightflow.dev/problems/insufficient-funds` | `409 Conflict` | Insufficient funds | `accountNumber`, `currency`, `availableBalance`, `requestedAmount` | A debit or a new hold exceeds the `CUSTOMER` account's available balance (ledger balance minus active holds) |
| `https://freightflow.dev/problems/unbalanced-journal-entry` | `422 Unprocessable Content` | Journal entry is not balanced | `currency`, `debits`, `credits` | Per-currency sum of `DEBIT` postings does not equal sum of `CREDIT` postings |
| `https://freightflow.dev/problems/currency-mismatch` | `422 Unprocessable Content` | Currency mismatch | — | Posting currency does not match account currency, or cross-currency transfer lacks a matching FX quote |
| `https://freightflow.dev/problems/same-account-transfer` | `422 Unprocessable Content` | Source and destination accounts must differ | — | Transfer source and destination resolve to the same account |
| `https://freightflow.dev/problems/journal-entry-not-found` | `404 Not Found` | Journal entry not found | `entryId` | Journal entry UUID does not exist |
| `https://freightflow.dev/problems/journal-entry-already-reversed` | `409 Conflict` | Journal entry has already been reversed | `entryId` | Attempted to reverse an entry a second time (`uq_journal_entries_reverses_once`) |
| `https://freightflow.dev/problems/approval-not-found` | `404 Not Found` | Approval request not found | `approvalId` | No four-eyes approval request with this id (ADR 0021) |
| `https://freightflow.dev/problems/four-eyes-required` | `403 Forbidden` | A second operator must decide | `approvalId` | The operator who requested a deposit or reversal tried to approve or reject it (ADR 0021), or the operator who recorded a customs assessment tried to confirm it (ADR 0036) |
| `https://freightflow.dev/problems/approval-not-pending` | `409 Conflict` | Approval request already decided | `approvalId`, `approvalStatus` | Approving or rejecting a request that is already `APPROVED`, `REJECTED` or `EXPIRED`; the loser of two concurrent approvals |
| `https://freightflow.dev/problems/approval-expired` | `409 Conflict` | Approval request has expired | `approvalId`, `expiresAt` | Deciding a request past its expiry; request it again |
| `https://freightflow.dev/problems/reversal-already-requested` | `409 Conflict` | A reversal is already waiting for approval | `journalEntryId` | A second reversal request for an entry while one is `PENDING` |
| `https://freightflow.dev/problems/invalid-approval-request` | `400 Bad Request` | Invalid approval request | — | A `DEPOSIT` without account, amount, currency or reference, a `REVERSAL` without an entry, a `RATE_CONFIRMATION` without `referenceRateId` or `reason`, fields of the other kind, a rejection without a comment, or a list `limit` outside 1..100 |
| `https://freightflow.dev/problems/fx-rates-stale` | `503 Service Unavailable` | Exchange rates are out of date | `currencyPair`, `rateValueDate`, `expectedValueDate`, `maxAgeWorkingDays` | The newest confirmed reference rate is more than `FX_MAX_AGE_WORKING_DAYS` TARGET working days behind the one due, or there is none yet (ADR 0034). Sent with `Retry-After: 900`. NAD/ZAR, priced by the peg, is never refused |
| `https://freightflow.dev/problems/hold-not-captured` | `409 Conflict` | Hold is not captured | `holdId`, `holdStatus` | A customs settlement for a hold that is not `CAPTURED`: the estimate it settles against is put aside by the capture (ADR 0036) |
| `https://freightflow.dev/problems/customs-already-settled` | `409 Conflict` | Customs already settled | `holdId` | A second customs settlement for a hold, with any key: customs is paid once |
| `https://freightflow.dev/problems/invalid-hs-code` | `400 Bad Request` | Invalid tariff code | `line`, `hsCode` | A goods line's code of the wrong length for the market: 10 digits (TARIC) into Germany, 8 (SACU tariff) into Namibia (ADR 0035) |
| `https://freightflow.dev/problems/unknown-tariff-code` | `422 Unprocessable Content` | Tariff code not in the loaded tariff | `hsCode`, `market`, `tariffDate` | A well-formed code the market's loaded tariff subset does not have (docs/tariffs/README.md) |
| `https://freightflow.dev/problems/customs-market-unsupported` | `422 Unprocessable Content` | Duties are not estimated for this destination | `country` | Goods declared for a destination other than Germany or Namibia |
| `https://freightflow.dev/problems/customs-conversion-unavailable` | `503 Service Unavailable` | Exchange rate for the customs estimate unavailable | `from`, `to` | A declared value in another currency than the customs currency, and banking has no usable rate (ADR 0034) |
| `https://freightflow.dev/problems/customs-assessment-not-found` | `404 Not Found` | Customs assessment not found | `shipmentId` | The shipment has no recorded customs assessment |
| `https://freightflow.dev/problems/customs-assessment-conflict` | `409 Conflict` | Customs assessment not possible now | `shipmentId` | Duties were not collected with the shipment, the currency differs from the collected one, an assessment is already recorded or confirmed, or the payment is not captured yet (ADR 0036) |
| `https://freightflow.dev/problems/invalid-webhook-signature` | `401 Unauthorized` | Invalid notification signature | none | A DCSA notification for an unknown carrier, with another Subscription-ID, or whose Notification-Signature is not the HMAC-SHA256 of the body with the subscription's secret (ADR 0037). Nothing is stored |
| `https://freightflow.dev/problems/webhook-replay-rejected` | `400 Bad Request` | Notification outside the accepted window | none | An event of the notification was created more than `DCSA_REPLAY_WINDOW` (24 h) ago or more than 5 minutes ahead; the whole notification is refused |
| `https://freightflow.dev/problems/malformed-dcsa-event` | `400 Bad Request` | Not a DCSA event notification | none | The body is not a non-empty JSON array of events with an eventID (UUID), an eventCreatedDateTime and an eventType |
| `https://freightflow.dev/problems/invalid-container-number` | `400 Bad Request` | Invalid container number | `containerNumber` | Not an ISO 6346 number: owner code, U/J/Z, six digits and the right check digit |
| `https://freightflow.dev/problems/reference-rate-not-found` | `404 Not Found` | Reference rate not found | `referenceRateId` | No stored reference rate with this id (ADR 0034) |
| `https://freightflow.dev/problems/reference-rate-not-quarantined` | `409 Conflict` | Reference rate is not quarantined | `referenceRateId`, `referenceRateStatus` | A `RATE_CONFIRMATION` for a rate that is `CONFIRMED` or `REJECTED`: only a quarantined rate is decided, once |
| `https://freightflow.dev/problems/rate-confirmation-already-requested` | `409 Conflict` | A confirmation of this rate is already waiting for approval | `referenceRateId` | A second `RATE_CONFIRMATION` for a rate while one is `PENDING` |
| `https://freightflow.dev/problems/invalid-reference-rate-query` | `400 Bad Request` | Invalid reference rate query | none | `GET /api/v1/reference-rates` with a `limit` outside 1..100 |
| `https://freightflow.dev/problems/transfer-not-found` | `404 Not Found` | Transfer not found | `transferId` | Transfer UUID does not exist |
| `https://freightflow.dev/problems/fx-quote-not-found` | `404 Not Found` | FX quote not found | `quoteId` | FX quote UUID does not exist |
| `https://freightflow.dev/problems/fx-quote-expired` | `409 Conflict` | FX quote has expired | `quoteId`, `expiresAt` | FX quote `expiresAt` is not after `clock.instant()` |
| `https://freightflow.dev/problems/hold-not-found` | `404 Not Found` | Hold not found | `holdId` | Hold UUID does not exist (internal API) |
| `https://freightflow.dev/problems/hold-not-active` | `409 Conflict` | Hold is not active | `holdId`, `holdStatus` | Capture, release or extension of a hold that is already `CAPTURED`, `RELEASED` or `EXPIRED` |
| `https://freightflow.dev/problems/hold-expired` | `409 Conflict` | Hold has expired | `holdId`, `expiresAt` | Capture or extension after `expiresAt`; the sweeper releases the hold |
| `https://freightflow.dev/problems/capture-exceeds-hold` | `422 Unprocessable Content` | Capture exceeds the hold | `holdId`, `holdAmount`, `requestedAmount` | Capture amount above the authorised amount |
| `https://freightflow.dev/problems/invalid-hold` | `422 Unprocessable Content` | Invalid hold | — | Payer is not a customer account; `expiresAt` is not in the future or more than `max-ttl` (30 days) away; an extension's `expiresAt` is not later than the current one or beyond `max-lifetime` (120 days from the hold's creation) |
| `https://freightflow.dev/problems/fx-quote-already-consumed` | `409 Conflict` | FX quote has already been consumed | `quoteId` | FX quote was already used by a prior cross-currency transfer |

---

## `logistics-service` Problem Types

| `type` URI | HTTP Status | Title | Extension Fields | When Returned |
| --- | --- | --- | --- | --- |
| `https://freightflow.dev/problems/unknown-location` | `422 Unprocessable Content` | Unknown UN/LOCODE location | `field`, `unlocode` | Location code does not exist in seeded corridor `locations` |
| `https://freightflow.dev/problems/same-origin-destination` | `422 Unprocessable Content` | Invalid route | `origin`, `destination`, `mode` | Quote `origin` and `destination` are the same UN/LOCODE |
| `https://freightflow.dev/problems/unsupported-route` | `422 Unprocessable Content` | Unsupported corridor lane or mode | `origin`, `destination`, `mode` | No tariff exists for `(origin, destination, mode)` (e.g., `SEA_LCL` from inland `NAWDH`) |
| `https://freightflow.dev/problems/nothing-to-quote` | `422 Unprocessable Content` | Nothing to quote for this payer | `incoterm`, `payerRole` | The quoting party pays for no leg under the Incoterm (`EXW` asked by the shipper, `DDP` asked by the consignee) |
| `https://freightflow.dev/problems/quote-not-found` | `404 Not Found` | Freight quote not found | `quoteId` | Freight quote UUID does not exist |
| `https://freightflow.dev/problems/quote-expired` | `409 Conflict` | Freight quote has expired | `quoteId`, `validUntil` | Freight quote `validUntil` has passed when booking a shipment |
| `https://freightflow.dev/problems/shipment-not-found` | `404 Not Found` | Shipment not found | `identifier` | Shipment UUID or valid tracking number does not exist |
| `https://freightflow.dev/problems/invalid-tracking-number` | `400 Bad Request` | Invalid tracking number | `trackingNumber` | Tracking number fails `FF-<8 Crockford Base32 chars>-<check>` format or ISO 7064 MOD 37-2 check character |
| `https://freightflow.dev/problems/invalid-shipment-state-transition` | `409 Conflict` | Invalid shipment state transition | `currentStatus`, `requestedStatus`, `allowedNextStatuses` | Requested state transition is not in `currentStatus.allowedNextStatuses()` |
| `https://freightflow.dev/problems/payment-command-not-found` | `404 Not Found` | Payment command not found | `commandId` | Internal operator API: no such payment command |
| `https://freightflow.dev/problems/payment-command-not-parked` | `409 Conflict` | Payment command is not parked | `commandId`, `commandStatus` | Operator retry of a command that is not `PARKED` |
| `https://freightflow.dev/problems/dead-letter-not-found` | `404 Not Found` | Dead letter not found | — | `/api/v1/logistics/dead-letters/{id}`: no dead letter with that id (ADR 0026) |
| `https://freightflow.dev/problems/dead-letter-already-redriven` | `409 Conflict` | Dead letter already redriven | — | The dead letter was redriven before |
| `https://freightflow.dev/problems/dead-letter-redrive-failed` | `409 Conflict` | Redrive failed | `redriveAttempts` | Handling the stored hold event failed again (for example a poison record); it stays `NEW` with the error recorded |
| `https://freightflow.dev/problems/precondition-failed` | `412 Precondition Failed` | Precondition failed | `expectedETag`, `currentETag` | `If-Match` header does not match current `shipments.version` ETag |

---

## `notification-service` Problem Types (ADR 0026, ADR 0027)

| `type` URI | HTTP Status | Title | Extension Fields | When Returned |
| --- | --- | --- | --- | --- |
| `https://freightflow.dev/problems/invalid-notification-settings` | `400 Bad Request` | Invalid notification settings | — | `language` is not `de` or `en`, or a `kinds` entry is not one of `shipment-booked`, `shipment-status`, `payment-failed`, `payment-captured`, `payment-released` |
| `https://freightflow.dev/problems/precondition-failed` | `412 Precondition Failed` | Precondition failed | `expectedETag`, `currentETag` | `PUT /notification-settings` with an `If-Match` that is no longer the settings' `ETag` |
| `https://freightflow.dev/problems/dead-letter-not-found` | `404 Not Found` | Dead letter not found | — | No dead letter with that id |
| `https://freightflow.dev/problems/dead-letter-already-redriven` | `409 Conflict` | Dead letter already redriven | — | The dead letter was redriven before; it is not handled twice |
| `https://freightflow.dev/problems/dead-letter-redrive-failed` | `409 Conflict` | Redrive failed | `redriveAttempts` | Handling the stored event failed again (for example its shipment is still unknown); the letter stays `NEW` with the error recorded |
| `https://freightflow.dev/problems/notification-not-found` | `404 Not Found` | Notification not found | — | `POST /notifications/{id}/resend` for an id that does not exist |
| `https://freightflow.dev/problems/notification-not-resendable` | `409 Conflict` | Notification cannot be sent again | `notificationStatus` | Only an `UNKNOWN` email is resent by hand; this one is `PENDING`, `SENDING`, `SENT` or `FAILED` (a second resend finds it `PENDING` or `SENT`) |
| `https://freightflow.dev/problems/resend-not-acknowledged` | `422 Unprocessable Content` | Duplicate not acknowledged | — | The resend did not send `{"acknowledgeDuplicate": true}`: the email may have arrived, and the operator has to accept that the customer may get it twice |

## `api-gateway` Problem Types (ADR 0015)

Errors the gateway produces itself. Problems returned by a service pass through unchanged. Every gateway problem
carries the request's `requestId` (also in the `X-Request-Id` header).

| `type` URI | HTTP Status | Title | When Returned |
| --- | --- | --- | --- |
| `https://freightflow.dev/problems/unauthenticated` | `401 Unauthorized` (`WWW-Authenticate: Bearer`, or `Bearer error="invalid_token"`) | Authentication required | No bearer token, or one that is not signed by the realm's key with RS256, not for this issuer and audience, or expired (ADR 0017) |
| `https://freightflow.dev/problems/forbidden` | `403 Forbidden` | Forbidden | The token is valid but its role may not use this route (ADR 0017). A resource the caller may not see is a 404 from the service instead (ADR 0018) |
| `https://freightflow.dev/problems/issuer-unavailable` | `503 Service Unavailable` (`Retry-After: 5`) | Token cannot be verified right now | The token's signing key is not cached and Keycloak's keys cannot be fetched: retry with the same token |
| `https://freightflow.dev/problems/rate-limited` | `429 Too Many Requests` (`Retry-After`, `RateLimit-Policy`, `RateLimit`) | Too many requests | The caller's token bucket for a money-moving route is empty; retry with the same `Idempotency-Key` |
| `https://freightflow.dev/problems/rate-limiter-unavailable` | `503 Service Unavailable` (`Retry-After: 1`) | Temporarily unavailable | The rate limiter's Redis is unreachable; money-moving routes fail closed |
| `https://freightflow.dev/problems/not-found` | `404 Not Found` | Not found | No route matches (the gateway's own actuator is only on the management port 8085), or the path is internal (`/api/v1/holds/**`) |
| `https://freightflow.dev/problems/method-not-allowed` | `405 Method Not Allowed` | Method not allowed | The route does not accept the method |
| `https://freightflow.dev/problems/request-too-large` | `413 Content Too Large` | Request too large | Body over 1 MB, by `Content-Length` or while reading a chunked body |
| `https://freightflow.dev/problems/invalid-request` | `4xx` | (reason phrase) | Any other client error the gateway raises itself |
| `https://freightflow.dev/problems/upstream-error` | `502 Bad Gateway` | Bad gateway | The service answered with an invalid response, or closed the connection without one. In the second case a request that changes data may still have been applied: resend it with the same `Idempotency-Key` |
| `https://freightflow.dev/problems/upstream-unavailable` | `503 Service Unavailable` (`Retry-After: 5`) | Service unavailable | The service cannot be reached (connection refused, unknown host, connect timeout) |
| `https://freightflow.dev/problems/upstream-busy` | `503 Service Unavailable` (`Retry-After: 1`) | Service busy | Every connection to the service was busy for the pool's 1 s acquire timeout (ADR 0049). The request was not sent: retrying it cannot apply anything twice |
| `https://freightflow.dev/problems/upstream-timeout` | `504 Gateway Timeout` | Upstream timeout | No answer within the route's 15 s response timeout. A request that changes data may still have been applied: resend it with the same `Idempotency-Key` |
| `https://freightflow.dev/problems/internal-error` | `500 Internal Server Error` | Internal error | Anything unexpected in the gateway |
