# Threat model (Phase 3; insider misuse and the broker added in Phase 4, telemetry in Phase 5, outside data in Phase 6; bounded inputs, the OWASP API Top 10, the supply chain, backups, load and faults in Phase 7; CI/CD and the cloud boundary in Phase 8)

STRIDE per trust boundary. Every threat names the control that stops it and the test or check that proves the
control works. "Residual" is what remains, and where it is addressed.

```mermaid
flowchart LR
    I((Internet)) -->|1 HTTPS, :8080| G[api-gateway]
    G -->|5 logins, /realms only| K[Keycloak]
    G -->|2 token relay| B[banking-service]
    G -->|2 token relay| L[logistics-service]
    L -->|3 client credentials| B
    L -->|3 token request| K
    B -->|4| BD[(banking-db)]
    L -->|4| LD[(logistics-db)]
    K -->|4| KD[(keycloak-db)]
    G -.->|keys| K
    B -.->|keys| K
    L -.->|keys| K
    G --> R[(redis)]
    B -->|7 SCRAM| KF[(kafka)]
    L -->|7 SCRAM| KF
```

## 1. Internet to gateway

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Spoofing | Request without a token, or with a forged, expired, wrongly signed or wrong-audience token | Resource server: RS256 only, issuer, audience `api-gateway`, lifetime (ADR 0017) | `GatewaySecurityTest.tokensThatAreNotExactlyRightAre401` (unknown key, other issuer, other audience, expired, HS256, `alg: none`) |
| Spoofing | Client sends `X-User-Id`, `X-Org-Id`, `X-Roles` to impersonate | Forgeable identity headers stripped before routing; services never read identity from headers | `GatewaySecurityTest.forgedIdentityHeadersAreStrippedAndTheTokenIsRelayedUnchanged` |
| Tampering | Oversized or slow bodies to exhaust memory | 1 MB body limit (256 KB for carrier webhooks), 15 s response timeout (ADR 0015); headers to 16 KB, 20 s idle until the headers are in, then 10 s of silence or 30 s in all for the body (ADR 0042) | `GatewayEdgeTest`, `CarrierWebhookLimitsTest`, `EdgeHardeningTest` |
| Denial of service | A deeply nested or enormous JSON document costs a service stack or memory | Every mapper bounded while it parses: depth 32, 1 MB, 100k-character strings, 64-digit numbers (ADR 0042) | `BoundedInputsIntegrationTest` |
| Information disclosure | A page or script from another site reads API responses in a user's browser, or frames them | CORS closed (no origin allowed); `Content-Security-Policy: default-src 'none'; frame-ancestors 'none'`, `nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer` (ADR 0042) | `EdgeHardeningTest` |
| Repudiation | Customer denies a transfer | Actor on every journal entry and hold, request id end to end (ADR 0020) | `AuthorisationMatrixTest.everyMoneyMovementRecordsWhoMadeItAndOnlyStaffSeeIt` (banking) |
| Information disclosure | Error bodies leak internals; 401 explains why a token failed | RFC 9457 problems without stack traces; a detail is passed on only when written for the caller (`InvalidRequestException`), otherwise generic (ADR 0042); `WWW-Authenticate` with an error code only | `GatewayProblemHandlerTest`, `GatewaySecurityTest`, `ProblemLeakTest` (each service) |
| Information disclosure | Public tracking leaks customer data | Tracking view without parties, payer or values (ADR 0009) | smoke test `expect .shipper ""` |
| Denial of service | A caller floods money-moving routes | Per-caller Redis token buckets, fail closed (ADR 0017) | `RateLimitTest`, `RateLimitRedisDownTest` |
| Denial of service | Forged key ids make the gateway hammer Keycloak | Unknown key ids refetch at most once per 30 s | `IssuerOutageTest.unknownKeyIdsDoNotRefetchTheKeysAgainWithinTheMinimumInterval` |
| Elevation of privilege | A customer calls an operator route | Edge role rules, then the service's own rules | `GatewaySecurityTest.coarseRoleRulesAtTheEdge` |
| Information disclosure | A token or a body read or changed on the way to the gateway | HTTPS only, Mozilla intermediate (TLS 1.2 and 1.3, AEAD suites), HSTS for two years, a certificate from the internal CA renewed without a restart (ADR 0039) | `GatewayTlsTest` |

Residual: the gateway's certificate comes from the internal CA, so a browser or client outside the stack has to be given the root; production puts a certificate from a public CA on the same listener (ADR 0039). HSTS is ignored by browsers for an IP address such as `127.0.0.1`: it protects the production host name.

## 2. Gateway to services

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Spoofing | A container on the network calls a service directly with forged identity | Each service validates the token itself, for its own audience (ADR 0017) | both `AuthorisationMatrixTest`s: every endpoint anonymous is 401 |
| Spoofing | A carrier's token used against banking directly | Carrier tokens have no `banking-service` audience (ADR 0016) | `KeycloakRealmIntegrationTest.aCarrierTokenNamesTheGatewayAndLogisticsButNeverBanking` |
| Elevation of privilege | BOLA: a customer changes an id to reach another tenant's object | Ownership checked on the loaded object; foreign is 404 (ADR 0018) | both `AuthorisationMatrixTest`s (299 cases) |
| Information disclosure | Lists include other tenants' shipments | Visibility in the query | `AuthorisationMatrixTest.listsOnlyShowWhatTheCallerMaySee` |
| Tampering | Idempotency key reuse across tenants returns another tenant's response | Keys scoped to the caller (ADR 0020) | `AuthorisationMatrixTest.sameKeyFromTwoTenantsIs...` (both services) |
| Denial of service | Keycloak down makes services answer 500 or 401 | 503 `issuer-unavailable` when keys cannot be fetched | `IssuerOutageTest`; `IssuerOutageFilter` in both services |
| Spoofing | A container on the network, with or without a stolen token, calls a service directly | Mutual TLS on every service port: a certificate from the internal CA or no handshake, then only the listed callers (`freightflow.tls.allowed-callers`), then the token as before (ADR 0040) | `CallerCertificateIntegrationTest` (all three services), `GatewayMutualTlsTest` |
| Information disclosure | Tokens and bodies read on the wire between containers | TLS 1.2 or 1.3 on every hop, verified by name against the internal root (ADR 0040) | each hop's test in ADR 0040 |

Residual: a container whose key leaks can call what its identity is allowed until its certificate expires (24 h at most, ADR 0039); the allowlists keep that to its own callers' rights. The observability profile's backends (Tempo, Loki, Prometheus, Grafana, Alertmanager) talk to each other without TLS; they carry ids, never tokens or personal data, and publish only on 127.0.0.1 (ADR 0040).

## 3. logistics-service to banking-service, and to Keycloak

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Spoofing | Anyone on the network authorises or captures holds | Holds need logistics' token with scope `banking.holds` (ADR 0019) | banking `AuthorisationMatrixTest` hold rows: every other caller 403 |
| Elevation of privilege | A booking reserves another organisation's money | Hold carries `payerOrganizationId`; banking refuses an account it does not own | `HoldIntegrationTest`, logistics `AuthorisationMatrixTest.theHoldIsChargedToTheOrganisationThatBooked...` |
| Tampering | Lost responses lead to duplicate holds | Deterministic idempotency keys, outbox, replay (ADR 0012) | `BankingFaultInjectionTest` |
| Denial of service | Keycloak down stops payments | Commands stay PENDING, no attempt charged, retried later | `BankingFaultInjectionTest.keycloakDownWhileLogisticsNeedsAFreshToken...` |
| Information disclosure | Client secret leaks from config | Secret file mounted as compose secret; no default (ADR 0019) | `RequiredSecretsTest`, gitleaks in CI |

## 4. Services to databases

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Information disclosure | Database reachable from the host or the internet | No database port published by default; `--profile debug` only | CI `Default stack starts` checks 5441 and 5442 are closed |
| Tampering | A bug or an attacker with SQL access rewrites history | Append-only triggers on postings, journal entries, extensions, checkpoints; actor triggers | `JournalIntegrationTest`, `HoldIntegrationTest.extensionHistoryIsAppendOnly`, `AuthorisationMatrixTest.aJournalEntryWithoutAnActorIsRefusedByTheDatabase` |
| Tampering | A forged balance checkpoint | Reconciliation recomputes the latest checkpoint | `SystemBalanceCheckpointsIntegrationTest.aTamperedCheckpointIsADiscrepancy` |
| Spoofing | Default database passwords | Generated passwords from secret files; the superuser has none anyone knows and no TCP login (ADR 0048) | `RequiredSecretsTest.theRealConfigurationHasNoDefaultSecret` |

| Elevation of privilege | A bug or an injection in a service changes the schema, or rewrites the ledger past its triggers | The service connects as `<service>_app`, rows only; Flyway as the owner, in a migrate container the service never shares, and the owner no superuser (ADR 0048); append-only tables without `UPDATE` or `DELETE` for the runtime role; reference data `SELECT` only (ADR 0041) | `DatabaseRolesIntegrationTest` (each service); tests run as the runtime role; `OwnerRoleConversionIntegrationTest`; `check_hardening.py` (no service holds an owner's password) |
| Information disclosure | A connection to a database read or changed on the way | TLS required (`hostssl` only), certificates from the internal CA verified by name (`verify-full`) (ADR 0039, 0040) | `tls_probe.py` (plaintext refused by `pg_hba`) in CI |

Residual: Keycloak migrates its own schema, so it keeps its database owner's password (no longer a superuser's).
The migrate containers hold the owners' passwords for the seconds they run (ADR 0048).

## 5. Keycloak

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Spoofing | Password guessing | Brute-force lockout, temporary (5 failures, up to 15 min) (ADR 0016) | realm file |
| Spoofing | Password grant used to bypass the login page | No client has the password grant | `KeycloakRealmIntegrationTest.thereIsNoPasswordGrant` |
| Elevation of privilege | Built-in roles leak into tokens | `fullScopeAllowed: false`, scope mappings of the four roles only | `KeycloakRealmIntegrationTest` (logistics token has no roles) |
| Tampering | A long-lived token keeps working after a role change | 5-minute access tokens, single-use refresh tokens | `KeycloakRealmIntegrationTest.logisticsGetsATokenForBankingOnlyWithItsHoldsScope` (lifetime 300 s) |
| Information disclosure | Realm secrets in git | Placeholders resolved from `secrets/keycloak.env` | gitleaks |

| Elevation of privilege | The Admin Console or the master realm reached from outside | Keycloak publishes no port; the gateway forwards only `/realms/` and `/resources/` (Keycloak's documented exposed paths) and refuses `/realms/master/`; `/admin/` has no route (ADR 0041) | `KeycloakRoutesTest` |

Residual: an administrator reaches the console on 127.0.0.1:8443 with `--profile debug`; in production it sits on an
internal network behind its own access control.

## 6. Insider misuse (staff with valid credentials)

The boundaries above stop outsiders. These threats come from someone who legitimately holds an operator login, or
who has taken over one session.

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Elevation of privilege | One operator creates money: a deposit from CLEARING into an account they control | Deposits are four-eyes: requested by one operator, posted only by a different operator's approval (ADR 0021) | `ApprovalIntegrationTest.aDepositPostsOnlyWhenASecondOperatorApprovesItAndRecordsBoth`; matrix rows `POST approval` |
| Elevation of privilege | One operator moves a customer's money out with a transfer | Operators may not `POST /transfers`; only the owning customer moves its money (ADR 0021) | matrix rows `POST transfer from account`, `POST transfer with fx quote` (operator 403) |
| Tampering | One operator reverses a legitimate entry, or a whole day's | Reversals are four-eyes; one open reversal per entry | `ApprovalIntegrationTest.aRequestIsCheckedBeforeAnyoneIsAskedToApproveIt` |
| Tampering | A code path or a direct SQL session posts a deposit or reversal without approval | `trg_journal_entries_require_approval`; `chk_approval_four_eyes`; `journal_entries.approval_id` unique | `ApprovalIntegrationTest.theDatabaseRefusesWhatTheServiceWouldNeverDo` |
| Tampering | Two checkers race and post one approval twice | Row lock on the request, unique `approval_id` | `ApprovalIntegrationTest.twoCheckersApprovingAtOnceProduceExactlyOneEntry` |
| Repudiation | Maker or checker denies their part | Both recorded with subject, client and request id; the entry's actor is the checker, its approval the maker | `AuthorisationMatrixTest.everyMoneyMovementRecordsWhoMadeItAndOnlyStaffSeeIt` |
| Denial of service | A stale request is approved days later, after the facts changed | Requests expire (24 h); an expired request cannot be approved | `ApprovalIntegrationTest.anUnansweredRequestExpiresAndCanNoLongerBeApproved` |
| Elevation of privilege | An auditor changes something | Auditors read approvals and the ledger, decide nothing | matrix: auditor 403 on every POST |

Residual: two colluding operators, or one person with two operator logins, defeat any four-eyes control. Each person
gets one account (an organisational control); a Phase 5 alert flags a pair of operators who approve each other far
more than the rest. A Keycloak realm administrator can create operator accounts and is outside this model; production
restricts the admin console (section 5).

## 7. Services to the broker (Kafka)

Events are acted on by their consumers, so a forged or altered event is as dangerous as a forged API call. ADR 0022.

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Spoofing | A client with no credential connects and reads or writes events | One listener, SASL/SCRAM-SHA-512 only; no port published | `KafkaAccessIntegrationTest.aWrongPasswordIsRefusedBeforeAnything`; CI `Default stack starts` checks 9092 and 29092 are closed |
| Spoofing | One service logs in as another | One SCRAM user per service; each container mounts only its own password | compose `secrets:` per service; `RequiredSecretsTest` |
| Tampering | logistics (or a compromised logistics) forges a money event on banking's topic | ACLs: only a topic's owner may write it; `allow.everyone.if.no.acl.found=false` | `KafkaAccessIntegrationTest.logisticsWritesItsOwnTopicButCannotWriteOrCreateBankings`, `EventTopicsIntegrationTest.bankingWritesItsOwnTopicsButNotLogistics` |
| Tampering | A consumer typo or a rogue client creates a look-alike topic | `auto.create.topics.enable=false`; only owners may Create their own topics, by literal name | `KafkaAccessIntegrationTest` (create refused) |
| Information disclosure | A service reads events it has no business with | Consumers may Read only the topics in `infra/kafka/acls.conf`, and only as their own group | `KafkaAccessIntegrationTest.logisticsReadsHoldEventsOnlyAsItsOwnGroupAndNothingElse` |
| Elevation of privilege | A service changes ACLs or users | Only `admin` (the broker and `kafka-init`) holds cluster permissions; services never see its password | `infra/kafka/acls.conf`, compose `secrets:` |
| Elevation of privilege | The controller's PLAINTEXT listener used to act as the super user ANONYMOUS | Bound to the container's loopback (`127.0.0.1:9093`); no other container can reach it | `infra/kafka/start.sh`; ADR 0022 |

Since Phase 7 the broker's client listener is SASL_SSL with a certificate from the internal CA, verified by name by
every client (ADR 0022's update, ADR 0039), so a process on the network sees neither events nor passwords.
Residual: removing a line from `acls.conf` does not revoke a grant (ADR 0022's runbook). Events carry no
personal data (ADR 0024), which limits what a reader of the log could learn.

## 8. Events in the log, consumers and email

What an event says is acted on later, elsewhere, possibly twice. ADRs 0023 to 0028.

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Information disclosure | Personal data copied into a retained, replayed log no erasure can reach | Events carry ids and business facts only; payload schemas list every field (`additionalProperties: false`); a schema that marks or names personal data fails the build | `EventSchemaFilesTest.noSchemaCarriesPersonalData`, `check_event_schemas.py`, `theBookingEventCarriesNothingOfTheParties` |
| Tampering | A producer publishes an event its consumers misread (a renamed field, a number for money) | JSON Schema contract per type; every outbox row validated in the producer's tests; changes checked for compatibility against `main` | `EventContractIntegrationTest` (both producers), CI "Event schemas stay compatible" |
| Repudiation | Nobody can say who caused an email or a re-authorisation | Every event carries the actor and request id of the change (ADR 0020); a redrive records the operator | envelope schema; `DeadLetterIntegrationTest` (`redrivenBy`) |
| Denial of service | A poison message blocks a partition, or one customer's failing event delays every other email | Poison goes straight to the dead-letter topic; notification retries off the main partition (retry topics) | `aPoisonMessageIsDeadLetteredWithoutRetries`, `aPoisonMessageGoesStraightToTheDeadLetterTopic` |
| Tampering | A duplicate or replayed event re-authorises a hold or emails a customer twice | `processed_events` per consumer, in the effect's transaction; emails unique per event and recipient; a crashed send is never resent | `aRedeliveredExpiryChangesNothingTheSecondTime`, `aReplayedEventSendsNoSecondEmail`, `anEmailWhoseSenderDiedWhileSendingIsNeverSentAgain`, CI smoke test |
| Elevation of privilege | An operator uses redrive to push arbitrary content into a consumer | Redrive replays only a stored dead letter through the normal handler and its checks; it can send no email the original event could not | `DeadLetterController`, ADR 0026 |
| Information disclosure | A customer reads another organisation's recipients or email history | Settings and history are scoped by the token's organisation; matrix test per role | notification `AuthorisationMatrixTest` |
| Spoofing | Someone sends mail through the stack's SMTP server | Mailpit requires SMTP auth (`secrets/smtp_password`) and is not published | compose `mailpit`; CI port check (1025, 8025 closed) |

Residual: an email that was being sent when its sender died is marked `UNKNOWN` and not resent on its own, so a
customer can miss one until an operator resends it (acknowledging a possible duplicate, recorded with the operator); SMTP on the compose network is plaintext, a production relay takes STARTTLS (`SMTP_STARTTLS=true`).

## 9. Telemetry: traces, logs and metrics

Every request now leaves a trace, log lines and metrics in a second set of stores, kept for days and read by more
people than the databases. ADRs 0030 to 0033.

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Information disclosure | A recipient, a party's contact or a bearer token copied into a span, a log line or a log body, then kept in Tempo or Loki | Spans carry ids only (ADR 0030); request bodies and headers are not attributes; an SMTP refusal is masked before it is logged (`Redaction`); the collector masks any email address, bearer token or JWT in any attribute and any key naming authorization or password, and the same patterns in log bodies (ADR 0031) | `TelemetryLeaks` in `BookingTraceIntegrationTest`, `HoldTraceIntegrationTest`, `NotificationFlowIntegrationTest` (and its own `TelemetryLeaksTest`); CI `scripts/trace_booking.py` scans the booking's whole trace and its Loki lines |
| Information disclosure | Someone reads traces or dashboards: shipment ids, organisations, amounts | The observability ports are published on 127.0.0.1 only, with the profile; anonymous local viewers may explore in Grafana but save nothing (provisioned dashboards) | compose `observability` services; ADR 0032 |
| Tampering | A caller sends `traceparent: ...-00` to switch tracing off for its requests, or floods traces | The gateway samples always (`always-on`) whatever the caller's flag; services follow the gateway; the collector's memory limiter refuses before it runs out | `application.yml` sampler settings; collector `memory_limiter` |
| Spoofing | A caller chooses its request's trace id | Accepted: the id identifies nothing and grants nothing; the request id and the token's identity are what the services record (ADR 0020) | ADR 0030, consequences |
| Elevation of privilege | The collector's Docker socket mount (container memory) used to control containers | Mounted read-only; the collector publishes no port and is reachable only on the compose network | compose `otel-collector`; ADR 0031 |
| Information disclosure | The Kafka monitoring credential reads events | The `monitoring` user may Describe the cluster, topics and groups, and nothing else: no Read, no Write | `infra/kafka/init.sh`; ADR 0031 |

Residual: the collector no longer mounts the Docker socket. It reads container memory through `docker-api`, a proxy
that passes GET on an allowlist and nothing else, on an internal network of its own (ADR 0041). Inspect is on that
list, and it shows a container's environment, Keycloak's secrets included. In Kubernetes the kubelet's metrics replace
it. Tail sampling keeps 10 % of healthy traces in
production, so an exemplar can point at a trace that was dropped.

## 10. Outside data: exchange rates, tariffs and carrier events

Phase 6 makes three outside sources inputs to money and to shipments: reference rates price FX, tariffs price duties,
and carrier events move shipments and trigger captures. ADRs 0034 to 0037.

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Tampering | A poisoned or broken rate feed (a wrong ECB figure, a man in the middle, an altered table) prices quotes and holds | HTTPS to the ECB; every rate is checked against the confirmed one before it and against the Bank of Namibia's NAD per EUR. A move over 5 %, a peg breach over 2 %, a closing day, a future date or a first rate without a second source is quarantined, and only two operators release it (ADR 0021, ADR 0034) | `ReferenceRateServiceTest`, `ReferenceRateFlowIntegrationTest` |
| Tampering | A stored rate is changed afterwards, to reprice history | Rates are never overwritten or deleted: a trigger refuses both; quotes and holds record the rate row they used | `ReferenceRateFlowIntegrationTest` (update and delete refused) |
| Denial of service | The ECB stops answering, and FX quietly runs on an old rate | Past 2 TARGET working days FX is refused with `fx-rates-stale`, never priced; the refusal does not open logistics' breaker for other payments | `ReferenceRateServiceTest`, `FxRatesStaleBreakerIntegrationTest`; alert `FxReferenceRateStale` |
| Tampering | A tampered tariff file or subset changes duties | Tariff data is a reviewed migration only, with its source, date, review date and evidence file (the fetched TARIC JSON; the SARS PDF's SHA-256); `scripts/check_live_apis.py` compares a sample to the live TARIC weekly | V13, `docs/tariffs/README.md`; alert `CustomsTariffReviewOverdue`; workflow `live-apis.yml` |
| Spoofing | A forged carrier notification marks a shipment delivered or triggers a capture | Notifications are accepted only with the carrier's Subscription-ID and a Notification-Signature that is HMAC-SHA256 of the exact body with that subscription's secret (constant-time comparison); nothing is stored otherwise | `DcsaSignatureTest`, `DcsaTrackingIntegrationTest.aForgedOrForeignNotificationIsRefusedAndNothingIsStored`, gateway `aCarrierNotificationNeedsNoTokenAndReachesLogisticsUnchanged`; smoke test; alert `CarrierWebhookSignaturesFailing` |
| Tampering | A captured genuine notification is replayed | Events created more than 24 h ago or in the future refuse the notification; within the window, each eventID is stored once, so a replay changes nothing | `DcsaTrackingIntegrationTest.aReplayedNotificationChangesNothingAndAStaleOneIsRefused` |
| Elevation of privilege | A carrier's notifications move another carrier's shipments | An event is matched only to shipments assigned to that carrier, by their container, and recorded as that carrier, through the same object check as its own API calls (ADR 0018) | `DcsaEventProcessor.target`; logistics `AuthorisationMatrixTest` |
| Denial of service | Flooding the public notification endpoint | Gateway budgets per carrier in the path and per source address, failing closed; bodies to 256 KB at the gateway and in logistics; the signature check runs before any database write; refusals are counted with bounded labels (unknown carriers share one) | `CarrierWebhookLimitsTest`, `BoundedInputsIntegrationTest`; alert `CarrierWebhooksRateLimited`; ADR 0037, ADR 0042 |
| Information disclosure | Personal data from carriers or customs reaches events or telemetry | DCSA events hold container and location codes, no parties; logs name carriers by whether they are known, never the path a caller typed; customs settlements carry amounts and references only | ADR 0024; `TelemetryLeaks` |

Residual: the Bank of Namibia endpoint is undocumented; when it changes, the cross-check silently stops (a first
rate then waits for two operators). A carrier's secret is shared by the carrier and FreightFlow, so either side can
leak it; rotation replaces both together. The notification endpoint's source budget is per address as the gateway
sees it: behind a load balancer, the balancer's (ADR 0042).

## 11. OWASP API Security Top 10 (2023)

Each risk of the 2023 edition (owasp.org/API-Security/editions/2023, checked 2026-11-26), what stops it here, and what
proves it. ZAP's API scan (ADR 0042) runs over the public edge on every CI build, judged by `infra/zap/rules.tsv`.

| Risk | Control | Proof |
| --- | --- | --- |
| API1 Broken Object Level Authorization | Every service checks the object, not only the role; another organisation's object is a 404, never a 403 (ADR 0018); idempotency keys are scoped to the caller (ADR 0020) | `AuthorisationMatrixTest.everyEndpointRoleAndOwnershipMatchesThePolicy` (banking, logistics), `listsOnlyShowWhatTheCallerMaySee`, notification's `aCustomerSeesOnlyItsOwnOrganisationsNotificationsWhateverItAsksFor`, `sameKeyFromTwoTenants...` |
| API2 Broken Authentication | RS256 tokens checked for issuer, audience and lifetime by the gateway and again by every service (ADR 0017); Keycloak's brute-force protection after 5 failures; its admin console not routed (ADR 0041); carriers' webhooks authenticated by HMAC signature (ADR 0037) | `GatewaySecurityTest.tokensThatAreNotExactlyRightAre401`, `KeycloakRoutesTest`, `DcsaSignatureTest` |
| API3 Broken Object Property Level Authorization | Request records carry no owner, role or status field: identity comes from the token as a `Caller` (ADR 0017), and only an operator may name the booking organisation; response records are written per audience (the public tracking view has no parties, payer or values, ADR 0009); events carry no personal data (ADR 0024) | `AuthorisationMatrixTest` (each service), smoke test `expect .shipper ""`, `TelemetryLeaks` |
| API4 Unrestricted Resource Consumption | Body, header and JSON limits; slow-client timeouts; per-caller budgets on money routes; per-carrier and per-address budgets on webhooks; connection pools and container memory limits (ADRs 0015, 0017, 0029, 0042) | `GatewayEdgeTest`, `EdgeHardeningTest`, `BoundedInputsIntegrationTest`, `RateLimitTest`, `CarrierWebhookLimitsTest` |
| API5 Broken Function Level Authorization | Coarse role rules at the gateway, then the service's own; internal endpoints (`/api/v1/holds/**`, payment commands) never routed (ADR 0015); four eyes on deposits and reversals, enforced by the database too (ADR 0021) | `GatewaySecurityTest.coarseRoleRulesAtTheEdge`, `GatewayEdgeTest` (internal paths 404), `AuthorisationMatrixTest`, `aJournalEntryWithoutAnActorIsRefusedByTheDatabase` |
| API6 Unrestricted Access to Sensitive Business Flows | Money moves only through bounded flows: idempotency keys on every money or shipment POST, per-caller budgets, holds with a TTL, no operator moving money alone (ADRs 0017, 0020, 0021) | `RateLimitTest`, `ApprovalIntegrationTest` (banking), `AuthorisationMatrixTest.sameKeyFromTwoTenants...`, `IdempotencyLockTimeoutIntegrationTest` |
| API7 Server Side Request Forgery | No endpoint takes a URL: outbound calls go only to configured hosts (banking, Keycloak, the rate sources, the carriers' configured endpoints), over verified TLS (ADR 0040) | configuration only; `tls_probe.py` |
| API8 Security Misconfiguration | HTTPS only with Mozilla's intermediate profile and HSTS; CORS closed; API security headers; problems that name no internals; every container read-only and unprivileged; secrets only as files (ADRs 0019, 0039, 0041, 0042) | `GatewayTlsTest`, `EdgeHardeningTest`, `ProblemLeakTest`, `check_hardening.py`, ZAP scan |
| API9 Improper Inventory Management | One edge with an explicit route per path family, everything else 404; banking's contract is `docs/api/banking-openapi.json`, checked by contract tests on both sides (ADR 0014); the OpenAPI documents ZAP scans are the ones the services serve | `OpenApiContractTest`, `BankingContractTest`, `GatewayEdgeTest` |
| API10 Unsafe Consumption of APIs | Partner data is checked before use: reference rates cross-checked and quarantined (ADR 0034), carrier events signed, replay-windowed and matched to their carrier's shipments (ADR 0037); partner responses parsed by the bounded mappers (ADR 0042), over verified TLS | `ReferenceRateServiceTest`, `DcsaTrackingIntegrationTest`, `BoundedInputsIntegrationTest` |

Residual: the scan uses a customer's token only; the edge's limits are per address as the gateway sees it, which
behind a load balancer needs its forwarded header trusted (Phase 8).

## 12. Supply chain

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Tampering | A third-party action's tag is moved to malicious code, which then runs with the job's token | Every action is pinned to a full commit SHA, its version beside it for Dependabot; top-level `contents: read`, wider permissions per job only (ADR 0043) | The line-endings job fails on an unpinned `uses:`; OpenSSF Scorecard (Pinned-Dependencies, Token-Permissions) |
| Tampering | A base or service image's tag is pushed again with other content | Every image in compose, the Dockerfiles, CI and the scripts is pinned by its index digest; Dependabot moves tag and digest together | `docker compose config`; the digests in the files |
| Tampering | An image between build and run is swapped or altered | On main, each service image is signed keyless with cosign, its SBOM a signed SPDX attestation, SLSA v1 provenance from attest-build-provenance; the stack test verifies all three against this workflow's identity and runs the digests only (ADR 0043) | `scripts/verify_images.py` in CI, with its self-test refusing another workflow's identity |
| Information disclosure | A dependency with a known vulnerability ships | Trivy fails the build on a fixable CRITICAL; SBOMs kept per image; Dependabot weekly; Scorecard weekly | `Docker image` jobs in CI |
| Spoofing | A developer runs an image that is not what CI built | Locally compose still builds from source; CI alone verifies | Residual below |

Residual: a developer's `docker compose up` builds from source and verifies nothing, and no admission control
enforces signatures where the stack runs. Phase 8 deploys from the registry with a policy controller on the same
identity. The `ca` and `keycloak` images are built in compose over pinned upstream images, and are not signed.

## 13. Backups and restore

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Denial of service | A database volume is lost or corrupted | WAL archived continuously (at least every 60 s) and daily full backups to the object store, for every database; restore to the latest WAL or to a point in time (ADR 0046) | `scripts/restore_drill.py` (RPO and RTO measured, docs/benchmarks/restore.md) |
| Information disclosure | The backups are read: the ledger, the customers' shipments | Encrypted by pgBackRest (AES-256-CBC) with a passphrase from `secrets/`; the object store takes TLS only, one S3 identity that may read, write and list; its other ports on its loopback | `infra/objectstore/start.sh`; `tls_probe.py` |
| Tampering | Restoring to an earlier point pays something twice, or loses what consumers did | Idempotency keys, which go back with the ledger; a REAUTHORISE per lost hold, keyed per hold; sequences moved past the topics; a restored consumer's offsets reset to the point (`after_restore.py`); a full backup as soon as a restore starts a new timeline, so a second restore never replays what the first rolled back | The drill: no shipment holds twice, `after_restore.py` a second time changes nothing, the invariant audit passes |
| Repudiation | A restore silently drops money movements | The restore runbook lists every capture the restore lost, to collect by hand; the audit's capture totals compare both services | docs/runbooks/restore.md; `audit_invariants.py` |

Residual: the object store runs on the same host as the databases. A lost host loses both, and the passphrase with
the secrets. Production puts the repository in another region, with object lock, and the passphrase in a secrets
manager (Phase 8).

## 14. Load and faults (Phase 7)

Measured on hosted runners by the Resilience workflow (ADR 0045); each experiment ends with the invariant auditor.

| Threat | Scenario | Control | Verified by |
| --- | --- | --- | --- |
| Denial of service | Bookings arrive faster than payment settles them, and the backlog grows unseen | The payment relay runs rounds while each claims a full batch; the knee counts a rate only if payment keeps pace; outbox backlog and age are metrics with alerts | `PaymentCommandRelayTest`; docs/benchmarks/knee.md |
| Denial of service | A dependency dies mid-booking: banking, its database, Kafka, the network between them | Bookings accepted before banking is asked; the payment outbox retries with the same key; the event outbox holds events until the broker is back | docs/chaos: kill-banking, partition-banking, slow-banking-db, kill-kafka |
| Tampering | A fault leaves a booking half-done or paid twice | Every experiment waits for every booking to settle, then audits both services, their captures and every topic | `scripts/chaos.py`, `scripts/audit_invariants.py` |
| Denial of service | A restarted container gets a new address and callers keep the old one | JVM DNS cache 5 s (1 s for a failure); the gateway resolves again every 5 s (`UpstreamDns`) | docs/chaos/kill-banking.md |

Residual: Keycloak is a single point of failure for logins; an outage longer than a token's 300 s life stops the
customers whose tokens expire (docs/chaos/keycloak-down.md). Redis down stops bookings, by the choice to fail closed
(ADR 0017). An expired certificate refuses new connections while pooled ones keep working, so callers fail unevenly;
the 6 h expiry alert is the control. Production runs Keycloak and Redis replicated (Phase 8).

## 15. CI/CD and the cloud boundary (Phase 8)

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Spoofing | A workflow outside this repository, or a fork's pull request, assumes an AWS role | OIDC trust on the exact subject: `repo:<this repo>:pull_request` for the plan role, `environment:staging` for apply, `environment:staging-verify` for verify, `environment:staging-teardown` for teardown; GitHub gives fork pull requests no token (ADR 0064) | `infra/aws/bootstrap`, the roles' trust policies |
| Elevation of privilege | A change applies to AWS without review | Apply runs only from main, in the `staging` environment, which needs the owner's approval; the apply role's trust names that environment, so no other job can assume it | GitHub environment protection; ADR 0064 |
| Elevation of privilege | Code from a dependency update runs with AWS credentials before the owner reads it (a provider, an action) | The plan job never runs for Dependabot's pull requests: GitHub's documentation lets a Dependabot run raise its token's permissions and does not rule out `id-token: write`, so no credential is offered; such a change is planned by the owner. A custom OIDC subject with `job_workflow_ref` was not chosen: on a pull request it names the pull request's own workflow file, so it would not stop a workflow that edits itself | The plan job's condition in `.github/workflows/infra.yml` |
| Information disclosure | Generated passwords leak through OpenTofu's state or a plan (an artifact, a log, the plan role) | Every generated password is an ephemeral `random_password` written through write-only arguments (`secret_string_wo`, ElastiCache `passwords_wo`): in Secrets Manager and on the user, never in state or plan. The plan role reads no secret value: a refresh of a write-only version lists version ids only | `scripts/check_plan_secrets.py` on the code (every pull request) and on each plan's state (the plan job) |
| Elevation of privilege | The apply role widens its own or the CI roles' rights | IAM only on `freightflow-*` roles and policies, with an explicit deny on the plan, verify and apply roles | `infra/aws/bootstrap`, statement `NotTheCiRoles` |
| Tampering | The state is altered or read in transit | One bucket, versioned, TLS only, KMS at rest with its own key; environments add OpenTofu's AES-GCM encryption with a KMS data key; the bootstrap's own state holds no secret and has the bucket's encryption | ADR 0050; docs/deployment.md, step 1 |

Residual: the plan role can read everything ReadOnlyAccess allows in the account, including resource metadata of
other projects in it; the account is FreightFlow's alone. The plan's JSON (state values included) exists only on the
runner, for the secret check, and is deleted after it.

## 16. The cloud boundary at runtime (Phase 8)

What changes when the stack runs on AWS: the account, the cluster's control plane, the load balancer and the backups
become boundaries of their own. Inside the cluster the Phase 7 controls hold unchanged (mutual TLS from cert-manager's
internal CA, ADR 0058; the same database roles, ADR 0048; the same NetworkPolicies).

| STRIDE | Threat | Control | Proof |
| --- | --- | --- | --- |
| Spoofing | Someone on the internet calls the Kubernetes API | The endpoint is public, because CI's hosted runners have no fixed addresses to allow; every call needs an IAM identity listed in an EKS access entry (the apply role, the teardown role and the owner's SSO role), no `aws-auth` ConfigMap, no static token. Control plane api, audit and authenticator logs go to CloudWatch for 30 days | `infra/aws/modules/eks` (`access_config`, `enabled_cluster_log_types`); the reviewed Trivy exceptions AWS-0040 and AWS-0041 (ADR 0053) |
| Elevation of privilege | A compromised pod takes the node's AWS role through the instance metadata service | IMDSv2 required with a hop limit of 1 on every node, managed and Karpenter's, so a pod's request never reaches IMDS; node roles carry only what the kubelet, the VPC CNI and ECR pulls need | `modules/eks` (`metadata_options`), `deploy/charts/freightflow-nodes` (`metadataOptions`) |
| Elevation of privilege | A compromised service pod calls AWS | The four services and Keycloak have no AWS identity at all. Only three service accounts do, by EKS Pod Identity: External Secrets (read this environment's secrets, decrypt through Secrets Manager only), the load balancer controller (register the gateway's pods in one target group) and Karpenter (launch and end its nodes) | `aws_eks_pod_identity_association` in `modules/app-secrets`, `modules/edge-controllers`, `modules/eks` |
| Information disclosure | A secret is read from git, an image, a Helm value or the state | Secrets live in Secrets Manager under the environment's KMS key; External Secrets writes them into Kubernetes Secrets the charts mount; generated ones never pass through the state (section 15); RDS's master password is RDS's own, mounted only by the bootstrap Job | ADR 0060; `check_plan_secrets.py`; `check_hardening.py` |
| Tampering | An image that CI did not build and sign runs in the cluster | Kyverno refuses any FreightFlow image not referenced by digest or not signed keyless by `ci.yml` on main; `failurePolicy: Fail`, so a Kyverno outage refuses rather than admits | `deploy/kind/admission-test.sh` in CI, including the refusal of an image signed by another workflow (ADR 0061) |
| Spoofing | A client forges `X-Forwarded-For` to take another caller's rate budget | The gateway trusts the header only from the public subnets' addresses (the ALB's), and then only the last entry, which the ALB appended | `ClientAddress` tests in the gateway (ADR 0057) |
| Denial of service | A flood or known-bad inputs reach the gateway | AWS WAF before the ALB: IP reputation, the common rule set, known bad inputs, a rate rule per source (6,000 per 5 minutes, 300 for the webhook path), a source allow-list for carriers that publish theirs; the gateway's own limits behind it (ADR 0042) | `modules/edge`; CloudWatch alarm on blocked requests (ADR 0065) |
| Information disclosure | Traffic between the ALB and the gateway, or to RDS and Valkey, is read inside the VPC | The ALB forwards over HTTPS to the gateway's pods; RDS requires TLS (`rds.force_ssl`) and clients verify its name (`verify-full`); Valkey takes TLS and an AUTH user only | `modules/edge`, `modules/rds`, `modules/valkey` |
| Elevation of privilege | Something in the VPC other than the cluster reaches a database | RDS and Valkey sit in private subnets, with security groups that admit only the cluster's security group on 5432 and 6379; the ALB's group is the only one admitted to the gateway's ports | `aws_vpc_security_group_ingress_rule` in `modules/rds`, `modules/valkey`, `modules/edge` |
| Repudiation | An action in the account cannot be traced | IAM Identity Center sessions per person, CI sessions named per pull request or run; EKS audit logs; WAF logs with `Authorization` and `Cookie` redacted | docs/deployment.md, before step 0; `modules/edge` |
| Tampering | An attacker who owns the account deletes the backups before the data | AWS Backup vaults in eu-central-1 and eu-west-1 under Vault Lock in compliance mode: no one, root included, deletes a recovery point before its lifecycle ends; optionally a copy in a separate backup account, which survives this account's closure | ADR 0056; `modules/backup-vaults`, in the standing root that staging's teardown never touches (ADR 0066); docs/deployment.md, step 7 |
| Denial of service | Cost runs away (a session left up, a scaling loop, a compromised pipeline building more) | Staging exists only in sessions: the teardown runs at 22:00 Windhoek time if it is still up. The account's budget mails the owner at 50, 80 and 100 %; at 100 % actually spent an AWS Budgets action attaches a deny-all policy to the apply role, so nothing more can be applied. Karpenter's NodePool stops at 64 vCPU and 256 GiB in all; HPA and KEDA cap each service at six replicas | `.github/workflows/staging-teardown.yml`; `infra/aws/standing` (`aws_budgets_budget_action`); `deploy/charts/freightflow-nodes`; ADRs 0063, 0066 |
| Tampering | CI lifts its own spending stop, or rewrites what outlives a session | Neither CI role may modify or delete the budget or its action, act on the stop policy or the role Budgets attaches it with, or write the standing or bootstrap state (explicit denies); the standing root is applied by the owner only | `infra/aws/bootstrap`, statements `NotTheBudgetsStop`, `NotTheStopsIam`, `NotTheStandingState` |
| Elevation of privilege | The unattended teardown role is used to build or change rather than take down | It is assumable only from the `staging-teardown` environment on main, so what it runs is `staging-teardown.yml` as reviewed; it has the apply role's rights, needed by `tofu destroy`, and is exempt from the stop so a teardown still runs after it | `infra/aws/bootstrap` (`teardown_trust`); ADR 0066 |

Residual:
- The Kubernetes API is reachable from the internet, protected by IAM alone. A private endpoint would need CI on
  self-hosted runners inside the VPC; that is the step to take before production holds real money.
- An attacker with administrator rights in the account can stop new backups, read the secrets and delete the
  running databases; the locked vaults bound the loss to the last continuous backup (point in time) or the last
  daily copy (the region), not to nothing.
- Until the backup account exists, closing the account deletes every vault 90 days later (ADR 0056).
- The spending stop acts on Budgets' data, which is updated up to three times a day: a runaway can spend for 8 to 12
  hours before the stop lands. The nightly teardown bounds a forgotten session to the day.
- The teardown role has the apply role's rights without an approval; a change to the teardown workflow that misuses it
  is caught only by review of that change.
