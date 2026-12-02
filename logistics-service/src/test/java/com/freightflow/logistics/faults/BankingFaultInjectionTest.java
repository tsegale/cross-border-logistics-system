package com.freightflow.logistics.faults;

import com.freightflow.logistics.support.Relays;
import java.time.Clock;
import com.freightflow.logistics.banking.BankingTokenCache;
import com.freightflow.logistics.payment.PaymentCommandRelay;
import com.freightflow.logistics.support.SharedContainers;
import com.freightflow.logistics.support.LogisticsFixtures;
import eu.rekawek.toxiproxy.Proxy;
import eu.rekawek.toxiproxy.ToxiproxyClient;
import eu.rekawek.toxiproxy.model.ToxicDirection;
import io.github.resilience4j.circuitbreaker.CircuitBreaker;
import io.github.resilience4j.circuitbreaker.CircuitBreakerRegistry;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.context.ImportTestcontainers;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.web.client.RestClient;
import org.testcontainers.containers.GenericContainer;
import org.testcontainers.containers.Network;
import org.testcontainers.containers.wait.strategy.Wait;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.postgresql.PostgreSQLContainer;
import org.testcontainers.toxiproxy.ToxiproxyContainer;
import org.testcontainers.utility.DockerImageName;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.io.IOException;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.UUID;

import static com.freightflow.logistics.support.LogisticsFixtures.json;
import static org.assertj.core.api.Assertions.assertThat;
import static org.awaitility.Awaitility.await;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * Payment saga against a real banking-service (the image compose builds) behind Toxiproxy (ADR 0013). Each test
 * breaks the network or banking in one way, lets the relay run, repairs it, lets the relay run again, and ends by
 * asking banking itself: exactly one hold per shipment, and a balanced ledger.
 *
 * <p>Not an {@code IntegrationTest}: that base class points banking at WireMock, and this one needs the real thing.
 *
 * <p>Since Phase 3 banking validates every token (ADR 0017) and logistics fetches its own from Keycloak (ADR 0019),
 * so a real Keycloak with the repository's realm runs on the same network. Every call needs a fresh token here
 * (refresh skew 299 s on 300 s tokens), so the Keycloak-down test exercises the token request on every attempt.
 *
 * <p>Needs the banking image: {@code docker compose build banking-service} (or {@code -Dbanking.image=...}).
 */
@SpringBootTest(properties = {
        // MockMvc, no TLS connector: no client certificate to check here. Banking's image checks logistics'.
        "freightflow.tls.mutual=false",
        "spring.datasource.hikari.minimum-idle=2",
        "freightflow.logistics.payments.relay-enabled=false",
        "freightflow.logistics.dcsa.processing-enabled=false",
        "spring.http.serviceclient.banking.connect-timeout=500ms",
        "spring.http.serviceclient.banking.read-timeout=3s",
        "freightflow.logistics.banking.retry.max-retries=2",
        "freightflow.logistics.banking.retry.delay=50ms",
        "freightflow.logistics.banking.retry.budget=8s",
        "resilience4j.circuitbreaker.instances.banking.sliding-window-size=4",
        "resilience4j.circuitbreaker.instances.banking.minimum-number-of-calls=4",
        "resilience4j.circuitbreaker.instances.banking.wait-duration-in-open-state=2s",
        "resilience4j.circuitbreaker.instances.banking.permitted-number-of-calls-in-half-open-state=2",
        "freightflow.logistics.banking.token.refresh-skew=299s"
})
@AutoConfigureMockMvc
@org.springframework.context.annotation.Import(com.freightflow.logistics.support.TestSecurity.class)
@ImportTestcontainers(SharedContainers.class)
@Testcontainers(disabledWithoutDocker = true)
class BankingFaultInjectionTest {

    private static final String BANKING_IMAGE = System.getProperty("banking.image", "freightflow-banking-service:latest");
    private static final JsonMapper JSON = JsonMapper.builder().build();
    private static final Network NETWORK = Network.newNetwork();
    private static final String TEST_OPERATOR = "fault-test-operator";
    private static final String TEST_OPERATOR_SECRET = "fault-test-operator-secret";
    /** Approves the funding deposits TEST_OPERATOR requests: banking posts none on one operator's word (ADR 0021). */
    private static final String TEST_CHECKER = "fault-test-checker";
    private static final String TEST_CHECKER_SECRET = "fault-test-checker-secret";

    static final dasniko.testcontainers.keycloak.KeycloakContainer KEYCLOAK =
            com.freightflow.logistics.support.RealmKeycloak.container(NETWORK);

    private static final String BANKING_OWNER_PASSWORD = "banking-owner-fault-test";
    private static final String BANKING_APP_PASSWORD = "banking-app-fault-test";

    /** banking's database as compose's (ADR 0048): the superuser postgres, the owner banking made by roles.sh. */
    static final PostgreSQLContainer BANKING_DB = new PostgreSQLContainer(DockerImageName.parse("postgres:17-alpine"))
            .withNetwork(NETWORK)
            .withNetworkAliases("banking-db")
            .withDatabaseName("banking")
            .withUsername("postgres")
            .withEnv("FREIGHTFLOW_DB_OWNER", "banking")
            .withEnv("FREIGHTFLOW_DB_OWNER_PASSWORD_FILE", "/run/secrets/banking_db_password")
            .withEnv("FREIGHTFLOW_DB_OWNER_MANAGES_ROLES", "true")
            .withCopyToContainer(org.testcontainers.images.builder.Transferable.of(BANKING_OWNER_PASSWORD),
                    "/run/secrets/banking_db_password")
            .withCopyFileToContainer(org.testcontainers.utility.MountableFile.forHostPath("../infra/postgres/roles.sh"),
                    "/etc/freightflow/postgres/roles.sh");

    /** The banking image's migrate mode, run once before the service as compose's banking-migrate is. */
    static final GenericContainer<?> BANKING_MIGRATE = new GenericContainer<>(DockerImageName.parse(BANKING_IMAGE))
            .withNetwork(NETWORK)
            .withCommand("migrate")
            .withEnv(Map.of(
                    "BANKING_DB_URL", "jdbc:postgresql://banking-db:5432/banking",
                    "BANKING_DB_USER", "banking",
                    "BANKING_DB_PASSWORD", BANKING_OWNER_PASSWORD,
                    "BANKING_DB_APP_PASSWORD", BANKING_APP_PASSWORD))
            .withStartupCheckStrategy(new org.testcontainers.containers.startupcheck.OneShotStartupCheckStrategy()
                    .withTimeout(Duration.ofMinutes(3)));

    static final GenericContainer<?> BANKING = new GenericContainer<>(DockerImageName.parse(BANKING_IMAGE))
            .withNetwork(NETWORK)
            .withNetworkAliases("banking-service")
            // banking's identity and the internal root where compose mounts them, from the test CA: its port takes
            // mutual TLS, and logistics calls it as logistics-service (ADR 0040).
            .withCopyToContainer(org.testcontainers.images.builder.Transferable.of(
                    com.freightflow.logistics.support.TestCertificates.caPem(), 0644), "/tls/ca.pem")
            .withCopyToContainer(org.testcontainers.images.builder.Transferable.of(
                    com.freightflow.logistics.support.TestCertificates.of("banking-service").certificatePem(), 0644),
                    "/tls/cert.pem")
            .withCopyToContainer(org.testcontainers.images.builder.Transferable.of(
                    com.freightflow.logistics.support.TestCertificates.of("banking-service").privateKeyPem(), 0644),
                    "/tls/key.pem")
            .withExposedPorts(8081)
            // Readiness is behind mutual TLS, which the wait strategy cannot present: the warm-up's last line is
            // logged as the service goes ready.
            .waitingFor(Wait.forLogMessage(".*Warm-up (finished|disabled).*", 1)
                    .withStartupTimeout(Duration.ofMinutes(5)));

    static final ToxiproxyContainer TOXIPROXY = new ToxiproxyContainer(
            DockerImageName.parse("ghcr.io/shopify/toxiproxy:2.12.0"))
            .withNetwork(NETWORK);

    private static Proxy proxy;

    static {
        KEYCLOAK.start();
        com.freightflow.logistics.support.RealmKeycloak.addOperatorTestClient(KEYCLOAK, TEST_OPERATOR, TEST_OPERATOR_SECRET);
        com.freightflow.logistics.support.RealmKeycloak.addOperatorTestClient(KEYCLOAK, TEST_CHECKER, TEST_CHECKER_SECRET);
        BANKING_DB.start();
        com.freightflow.logistics.support.SharedContainers.setUpRoles(BANKING_DB);
        BANKING_MIGRATE.start();
        BANKING.withEnv(Map.of(
                "BANKING_DB_URL", "jdbc:postgresql://banking-db:5432/banking",
                // banking connects as its runtime role only; its migrate mode created it (ADR 0041, 0048).
                "BANKING_DB_APP_PASSWORD", BANKING_APP_PASSWORD,
                "KEYCLOAK_ISSUER_URI", com.freightflow.logistics.support.RealmKeycloak.ISSUER,
                "KEYCLOAK_JWK_SET_URI", "http://keycloak:8080/realms/freightflow/protocol/openid-connect/certs",
                // No broker on this network: banking starts without one, as it does when Kafka is down (ADR 0022).
                // The faults under test are on HTTP; nothing listens on port 9.
                "KAFKA_BOOTSTRAP_SERVERS", "127.0.0.1:9",
                "KAFKA_PASSWORD", "no-broker-here"));
        BANKING.start();
        TOXIPROXY.start();
        try {
            proxy = new ToxiproxyClient(TOXIPROXY.getHost(), TOXIPROXY.getControlPort())
                    .createProxy("banking", "0.0.0.0:8666", "banking-service:8081");
        } catch (IOException ex) {
            throw new IllegalStateException("Could not create the Toxiproxy proxy", ex);
        }
    }

    @DynamicPropertySource
    static void bankingBehindToxiproxy(DynamicPropertyRegistry registry) {
        // Before the context starts (SharedContainers' own registration applies later): the runtime role (ADR 0041).
        SharedContainers.database(registry);
        // Mutual TLS through the proxy, which passes the bytes on: banking's certificate names 127.0.0.1.
        registry.add("spring.http.serviceclient.banking.base-url",
                () -> "https://127.0.0.1:" + TOXIPROXY.getMappedPort(8666));
        registry.add("spring.ssl.bundle.pem.internal.truststore.certificate",
                com.freightflow.logistics.support.TestCertificates::caPem);
        registry.add("spring.ssl.bundle.pem.internal.keystore.certificate",
                () -> com.freightflow.logistics.support.TestCertificates.of("logistics-service").certificatePem());
        registry.add("spring.ssl.bundle.pem.internal.keystore.private-key",
                () -> com.freightflow.logistics.support.TestCertificates.of("logistics-service").privateKeyPem());
        registry.add("spring.ssl.bundle.pem.internal.reload-on-update", () -> "false");
        registry.add("KEYCLOAK_TOKEN_URI", () -> com.freightflow.logistics.support.RealmKeycloak.tokenUri(KEYCLOAK));
        registry.add("spring.security.oauth2.client.registration.banking.client-secret",
                () -> com.freightflow.logistics.support.RealmKeycloak.LOGISTICS_SECRET);
    }

    @AfterAll
    static void stopNetworkSharers() {
        TOXIPROXY.stop();
        BANKING.stop();
        BANKING_MIGRATE.stop();
        BANKING_DB.stop();
        KEYCLOAK.stop();
    }

    @Autowired
    private MockMvc mockMvc;

    @Autowired
    private PaymentCommandRelay relay;

    @Autowired
    private JdbcTemplate jdbcTemplate;

    @Autowired
    private Clock clock;

    @Autowired
    private CircuitBreakerRegistry breakers;

    @Autowired
    private BankingTokenCache bankingTokens;

    /**
     * Mutual TLS straight to banking's port, around the proxy (ADR 0040): an operator's requests come through the
     * gateway, so they present its certificate; logistics' present logistics'.
     */
    private static org.springframework.http.client.ClientHttpRequestFactory direct(String identity) {
        return new org.springframework.http.client.JdkClientHttpRequestFactory(java.net.http.HttpClient.newBuilder()
                .sslContext(com.freightflow.logistics.support.TestCertificates.clientContext(
                        com.freightflow.logistics.support.TestCertificates.of(identity)))
                .version(java.net.http.HttpClient.Version.HTTP_1_1).build());
    }

    /** Talks to banking directly, around the proxy, as an operator: sets accounts up and checks the ledger. */
    private final RestClient banking = RestClient.builder()
            .baseUrl("https://127.0.0.1:" + BANKING.getMappedPort(8081)).requestFactory(direct("api-gateway"))
            .requestInterceptor((request, body, execution) -> {
                request.getHeaders().setBearerAuth(com.freightflow.logistics.support.RealmKeycloak.clientToken(
                        KEYCLOAK, TEST_OPERATOR, TEST_OPERATOR_SECRET));
                return execution.execute(request, body);
            })
            .build();

    /** The second operator: approves what {@link #banking} requests. */
    private final RestClient bankingAsChecker = RestClient.builder()
            .baseUrl("https://127.0.0.1:" + BANKING.getMappedPort(8081)).requestFactory(direct("api-gateway"))
            .requestInterceptor((request, body, execution) -> {
                request.getHeaders().setBearerAuth(com.freightflow.logistics.support.RealmKeycloak.clientToken(
                        KEYCLOAK, TEST_CHECKER, TEST_CHECKER_SECRET));
                return execution.execute(request, body);
            })
            .build();

    /** Holds are logistics' to read (ADR 0019): its own token. */
    private final RestClient bankingAsLogistics = RestClient.builder()
            .baseUrl("https://127.0.0.1:" + BANKING.getMappedPort(8081)).requestFactory(direct("logistics-service"))
            .requestInterceptor((request, body, execution) -> {
                request.getHeaders().setBearerAuth(com.freightflow.logistics.support.RealmKeycloak.clientToken(
                        KEYCLOAK, "logistics-service", com.freightflow.logistics.support.RealmKeycloak.LOGISTICS_SECRET));
                return execution.execute(request, body);
            })
            .build();

    private String payerAccount;

    @BeforeEach
    void healthyNetworkAndAFundedPayer() throws IOException {
        for (var toxic : proxy.toxics().getAll()) {
            toxic.remove();
        }
        proxy.enable();
        breakers.circuitBreaker("banking").reset();
        // Commands an earlier test left pending must not be claimed by this one and trip its breaker.
        jdbcTemplate.update("UPDATE shipment_payments SET next_attempt_at = now() + interval '1 day' WHERE status = 'PENDING'");
        JsonNode account = JSON.readTree(banking.post().uri("/api/v1/accounts").contentType(MediaType.APPLICATION_JSON)
                .body("{\"currency\":\"EUR\",\"organizationId\":\"0193a0e0-0000-7000-8000-00000000a001\"}")
                .retrieve().body(String.class));
        payerAccount = account.get("accountNumber").asString();
        JsonNode requested = JSON.readTree(banking.post().uri("/api/v1/approvals")
                .header("Idempotency-Key", "fault-fund-" + UUID.randomUUID())
                .contentType(MediaType.APPLICATION_JSON)
                .body("{\"kind\":\"DEPOSIT\",\"account\":\"" + payerAccount
                        + "\",\"amount\":10000.00,\"currency\":\"EUR\",\"reference\":\"FAULT-FUND\"}")
                .retrieve().body(String.class));
        bankingAsChecker.post().uri("/api/v1/approvals/{id}/approval", requested.get("id").asString())
                .header("Idempotency-Key", "fault-fund-approval-" + UUID.randomUUID())
                .retrieve().toBodilessEntity();
    }

    @Test
    void bankingSlowerThanTheReadTimeoutStillEndsWithOneHold() throws Exception {
        String shipment = book();
        // Requests reach banking at once; its answers take longer than logistics waits. Banking commits the hold.
        proxy.toxics().latency("slow-answers", ToxicDirection.DOWNSTREAM, 4_000);

        relayFor(shipment);
        assertThat(shipmentStatus(shipment)).isEqualTo("AWAITING_PAYMENT");
        assertThat(commandStatus(shipment)).isEqualTo("PENDING");

        proxy.toxics().get("slow-answers").remove();
        relayUntilBooked(shipment);

        assertExactlyOneHoldAndACleanLedger(shipment);
    }

    @Test
    void bankingDownThenBackBooksTheShipmentWithOneHold() throws Exception {
        String shipment = book();
        proxy.disable();

        relayFor(shipment);
        assertThat(commandStatus(shipment)).isEqualTo("PENDING");
        assertThat(holds(shipment)).isEmpty();

        proxy.enable();
        relayUntilBooked(shipment);

        assertExactlyOneHoldAndACleanLedger(shipment);
    }

    @Test
    void connectionResetAfterBankingCommittedIsReplayedNotDuplicated() throws Exception {
        // Banking takes TLS (ADR 0040): on a fresh connection the one byte below would be the server's handshake, and
        // banking would never see the request. A booking of its own opens the relay's pooled connection first, so
        // the toxic cuts an answer, whatever ran before this test.
        String warm = book();
        relayFor(warm);
        assertThat(shipmentStatus(warm)).isEqualTo("BOOKED");
        String shipment = book();
        // Banking reads the request, commits the hold and answers; the proxy cuts the answer after one byte.
        proxy.toxics().limitData("lose-the-answer", ToxicDirection.DOWNSTREAM, 1);

        relayFor(shipment);
        assertThat(shipmentStatus(shipment)).isEqualTo("AWAITING_PAYMENT");
        assertThat(holds(shipment)).as("banking committed the hold before the answer was lost").hasSize(1);

        proxy.toxics().get("lose-the-answer").remove();
        // For a moment after the cut, new TLS handshakes through the proxy are refused (measured: every immediate
        // retry failed with "Remote host terminated the handshake", one 2 s later succeeded). The relay retries with
        // the same key, as it would after any transport error, until banking's stored answer comes back.
        relayUntilBooked(shipment);

        String holdId = jdbcTemplate.queryForObject("SELECT hold_id::text FROM shipments WHERE id = ?::uuid",
                String.class, shipment);
        assertThat(holds(shipment).getFirst().get("id").asString()).isEqualTo(holdId);
        assertExactlyOneHoldAndACleanLedger(shipment);
    }

    @Test
    void bankingAnswering503UntilItsDatabaseIsBackThenSucceeds() throws Exception {
        String shipment = book();
        BANKING_DB.getDockerClient().pauseContainerCmd(BANKING_DB.getContainerId()).exec();
        try {
            relayFor(shipment);
        } finally {
            BANKING_DB.getDockerClient().unpauseContainerCmd(BANKING_DB.getContainerId()).exec();
        }
        assertThat(commandStatus(shipment)).isEqualTo("PENDING");
        assertThat(lastError(shipment)).containsAnyOf("503", "ResourceAccessException");

        relayUntilBooked(shipment);
        assertExactlyOneHoldAndACleanLedger(shipment);
    }

    @Test
    void breakerOpensWhileBankingIsDownAndClosesWhenItRecovers() throws Exception {
        List<String> shipments = new ArrayList<>();
        for (int i = 0; i < 3; i++) {
            shipments.add(book());
        }
        CircuitBreaker breaker = breakers.circuitBreaker("banking");
        proxy.disable();

        relayFor(shipments.toArray());
        assertThat(breaker.getState()).isEqualTo(CircuitBreaker.State.OPEN);
        // Calls refused by the open breaker never reached banking and did not use up an attempt.
        Integer attempts = jdbcTemplate.queryForObject(
                "SELECT max(attempts) FROM shipment_payments WHERE command = 'AUTHORISE' AND shipment_id = ANY (?::uuid[])",
                Integer.class, (Object) shipments.toArray(new String[0]));
        assertThat(attempts).isLessThanOrEqualTo(1);

        proxy.enable();
        Thread.sleep(2_500);
        assertThat(breaker.getState()).isEqualTo(CircuitBreaker.State.HALF_OPEN);
        // The first trial call can still hit a pooled connection the proxy closed, fail, and re-open the breaker for
        // another wait, which is the breaker doing its job. Half-open permits two trial calls, so the third shipment
        // waits for the breaker to close. Calls the open breaker refuses use up no attempt.
        relayUntilBooked(shipments.toArray(new String[0]));

        assertThat(breaker.getState()).isEqualTo(CircuitBreaker.State.CLOSED);
        for (String shipment : shipments) {
            assertExactlyOneHoldAndACleanLedger(shipment);
        }
    }

    @Test
    void keycloakDownWhileLogisticsNeedsAFreshTokenKeepsTheCommandPendingAndLosesNothing() throws Exception {
        String shipment = book();
        // An earlier test may have left a token that is still valid for minutes: the point is a *fresh* one.
        bankingTokens.evictAll();
        var docker = KEYCLOAK.getDockerClient();
        docker.pauseContainerCmd(KEYCLOAK.getContainerId()).exec();
        try {
            for (int run = 0; run < 3; run++) {
                makeDue(shipment);
                relayFor(shipment);
            }
            // No token, so nothing was sent: still pending, and no attempt used up (ADR 0019).
            assertThat(commandStatus(shipment)).isEqualTo("PENDING");
            assertThat(jdbcTemplate.queryForObject(
                    "SELECT attempts FROM shipment_payments WHERE shipment_id = ?::uuid AND command = 'AUTHORISE'",
                    Integer.class, shipment)).isZero();
            assertThat(shipmentStatus(shipment)).isEqualTo("AWAITING_PAYMENT");
        } finally {
            docker.unpauseContainerCmd(KEYCLOAK.getContainerId()).exec();
        }
        relayUntilBooked(shipment);

        assertExactlyOneHoldAndACleanLedger(shipment);
    }

    // ------------------------------------------------------------------ helpers

    /** One relay run for these shipments' commands, however many other tests left due (see {@link Relays}). */
    private void relayFor(Object... shipments) {
        Relays.payments(relay::relayOnce, jdbcTemplate, clock, shipments);
    }

    /**
     * After a fault clears, does what the scheduled relay would: makes the commands due and relays until every
     * shipment is BOOKED, or fails at the deadline with each command's row. One round is not enough to assert on: a
     * pooled connection the proxy closed, a breaker the fault opened, or a slow machine can each take a round, and
     * which of them happens depends on test order and load, not on the code under test.
     */
    private void relayUntilBooked(String... shipments) {
        await("shipments " + Arrays.toString(shipments) + " booked")
                .atMost(Duration.ofSeconds(90))
                .pollDelay(Duration.ZERO)
                // As long as the proxy's refused handshakes after a cut and the breaker's 2 s open wait, so failing
                // rounds do not use up the command's attempts while the fault's after-effects pass.
                .pollInterval(Duration.ofSeconds(2))
                .untilAsserted(() -> {
                    for (String shipment : shipments) {
                        makeDue(shipment);
                    }
                    relayFor((Object[]) shipments);
                    for (String shipment : shipments) {
                        assertThat(shipmentStatus(shipment)).as(() -> paymentRow(shipment)).isEqualTo("BOOKED");
                    }
                });
    }

    private String paymentRow(String shipment) {
        return jdbcTemplate.queryForMap("SELECT status, attempts, next_attempt_at, now() AS db_now, last_error "
                + "FROM shipment_payments WHERE shipment_id = ?::uuid AND command = 'AUTHORISE'", shipment).toString();
    }

    /** Books a shipment paid from the funded payer: its AUTHORISE command is the only one this test adds. */
    private String book() throws Exception {
        String quote = new LogisticsFixtures(mockMvc).createQuote();
        JsonNode booked = json(mockMvc.perform(post("/api/v1/shipments")
                        .header("Idempotency-Key", "fault-" + UUID.randomUUID())
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("""
                                {"quoteId":"%s","shipper":{"name":"Namib Fisheries","address":"Walvis Bay","contact":"x"},
                                 "consignee":{"name":"Hanseatic Seafood","address":"Hamburg","contact":"y"},
                                 "payerAccountNumber":"%s","goodsDescription":"Frozen hake","declaredValue":1000.00,
                                 "plannedPickupDate":"%s","bookingOrganizationId":"0193a0e0-0000-7000-8000-00000000a001"}
                                """.formatted(quote, payerAccount, LogisticsFixtures.defaultPickup())))
                .andExpect(status().isCreated()).andReturn());
        return booked.get("id").asString();
    }

    private String shipmentStatus(String shipment) throws Exception {
        return json(mockMvc.perform(get("/api/v1/shipments/{id}", shipment)).andReturn()).get("status").asString();
    }

    private String commandStatus(String shipment) {
        return jdbcTemplate.queryForObject(
                "SELECT status FROM shipment_payments WHERE shipment_id = ?::uuid AND command = 'AUTHORISE'",
                String.class, shipment);
    }

    private String lastError(String shipment) {
        return jdbcTemplate.queryForObject(
                "SELECT coalesce(last_error, '') FROM shipment_payments WHERE shipment_id = ?::uuid AND command = 'AUTHORISE'",
                String.class, shipment);
    }

    private void makeDue(String shipment) {
        jdbcTemplate.update("UPDATE shipment_payments SET next_attempt_at = now() - interval '1 minute' "
                + "WHERE shipment_id = ?::uuid AND status = 'PENDING'", shipment);
    }

    private List<JsonNode> holds(String shipment) {
        JsonNode list = JSON.readTree(bankingAsLogistics.get().uri("/api/v1/holds?reference={ref}", "SHIPMENT " + shipment)
                .retrieve().body(String.class));
        List<JsonNode> holds = new ArrayList<>();
        list.forEach(holds::add);
        return holds;
    }

    private void assertExactlyOneHoldAndACleanLedger(String shipment) {
        assertThat(holds(shipment)).as("holds for shipment %s", shipment).hasSize(1);
        JsonNode reconciliation = JSON.readTree(banking.get().uri("/api/v1/ledger/reconciliation")
                .retrieve().body(String.class));
        assertThat(reconciliation.get("balanced").asBoolean()).isTrue();
        assertThat(reconciliation.get("discrepancies").size()).isZero();
    }
}
