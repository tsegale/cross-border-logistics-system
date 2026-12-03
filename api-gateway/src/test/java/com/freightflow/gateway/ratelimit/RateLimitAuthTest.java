package com.freightflow.gateway.ratelimit;

import com.freightflow.gateway.support.TestIssuer;
import com.github.tomakehurst.wiremock.WireMockServer;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.web.reactive.server.WebTestClient;
import org.testcontainers.containers.GenericContainer;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.stream.Stream;

import static com.freightflow.gateway.support.TestIssuer.bearer;
import static com.github.tomakehurst.wiremock.client.WireMock.any;
import static com.github.tomakehurst.wiremock.client.WireMock.anyUrl;
import static com.github.tomakehurst.wiremock.client.WireMock.okJson;
import static com.github.tomakehurst.wiremock.core.WireMockConfiguration.wireMockConfig;
import static org.assertj.core.api.Assertions.assertThat;

/**
 * The rate limiter as it connects to ElastiCache for Valkey (ADR 0055): as a named user with a password over TLS, the
 * default user switched off, and that user holding exactly the ACL infra/aws/modules/valkey grants it. Money routes
 * work through it; with a wrong password they fail closed (ADR 0017).
 */
class RateLimitAuthTest {

    /** The gateway user's ACL, as infra/aws/modules/valkey/main.tf grants it on ElastiCache. */
    static final String ACL = "~request_rate_limiter.* +@read +@write +@scripting +@connection +info +time -@dangerous";
    static final String PASSWORD = "the-gateway-password-for-this-test-only";

    static final GenericContainer<?> REDIS = TestIssuer.redis(Stream.concat(
            Stream.of("--user", "default", "off", "--user", "api-gateway", "on", ">" + PASSWORD),
            Stream.of(ACL.split(" "))).toArray(String[]::new));
    static final WireMockServer UPSTREAM = new WireMockServer(wireMockConfig().dynamicPort());

    static {
        REDIS.start();
        UPSTREAM.start();
        UPSTREAM.stubFor(any(anyUrl()).willReturn(okJson("{}")));
    }

    @AfterAll
    static void stop() {
        UPSTREAM.stop();
        REDIS.stop();
    }

    static void register(DynamicPropertyRegistry registry, String password) {
        TestIssuer.register(registry);
        registry.add("BANKING_SERVICE_URI", () -> TestIssuer.url(UPSTREAM));
        registry.add("LOGISTICS_SERVICE_URI", () -> TestIssuer.url(UPSTREAM));
        registry.add("REDIS_HOST", () -> "localhost".equals(REDIS.getHost()) ? "127.0.0.1" : REDIS.getHost());
        registry.add("REDIS_PORT", () -> REDIS.getMappedPort(6379));
        registry.add("REDIS_USERNAME", () -> "api-gateway");
        // What the config tree gives the gateway from /run/secrets/redis_password on AWS.
        registry.add("redis_password", () -> password);
    }

    static WebTestClient.ResponseSpec transfer(int port) {
        return TestIssuer.gateway(port).responseTimeout(Duration.ofSeconds(10)).build()
                .post().uri("/api/v1/transfers").header(HttpHeaders.AUTHORIZATION, bearer(TestIssuer.customer()))
                .contentType(MediaType.APPLICATION_JSON).bodyValue("{}").exchange();
    }

    /** The ACL tested here is the one OpenTofu grants: a change to either fails until both agree. */
    @Test
    void theTestedAclIsTheOneElastiCacheGrants() throws IOException {
        String module = Files.readString(Path.of("..", "infra", "aws", "modules", "valkey", "main.tf"));
        assertThat(module).contains("access_string = \"on " + ACL + "\"");
    }

    @Nested
    @SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
            properties = {"management.server.port=0", "RATE_LIMIT_MONEY_RPS=100", "RATE_LIMIT_MONEY_BURST=100"})
    class AsItsOwnUser {

        @DynamicPropertySource
        static void properties(DynamicPropertyRegistry registry) {
            register(registry, PASSWORD);
        }

        @LocalServerPort
        int port;

        @Test
        void theLimitersScriptRunsWithTheGrantedAclAndTheRequestPasses() throws InterruptedException {
            // A connection that stalls while opening on a busy runner fails closed (503) within the 1 s connect
            // timeout and is retried; what is tested is the user and its ACL once connected, so wait for that.
            long deadline = System.nanoTime() + Duration.ofSeconds(20).toNanos();
            while (transfer(port).returnResult(Void.class).getStatus().value() == 503 && System.nanoTime() < deadline) {
                Thread.sleep(200);
            }
            transfer(port).expectStatus().isOk()
                    .expectHeader().exists("RateLimit");
        }
    }

    @Nested
    @SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
            properties = {"management.server.port=0", "RATE_LIMIT_MONEY_RPS=100", "RATE_LIMIT_MONEY_BURST=100"})
    class WithAWrongPassword {

        @DynamicPropertySource
        static void properties(DynamicPropertyRegistry registry) {
            register(registry, "not-the-password");
        }

        @LocalServerPort
        int port;

        @Test
        void moneyRoutesFailClosed() {
            transfer(port).expectStatus().isEqualTo(503)
                    .expectBody().jsonPath("$.type")
                    .isEqualTo("https://freightflow.dev/problems/rate-limiter-unavailable");
        }
    }
}
