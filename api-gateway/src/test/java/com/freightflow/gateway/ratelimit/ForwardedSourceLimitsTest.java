package com.freightflow.gateway.ratelimit;

import com.freightflow.gateway.support.RateLimitBuckets;
import com.freightflow.gateway.support.TestIssuer;
import com.github.tomakehurst.wiremock.WireMockServer;
import java.time.Duration;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.data.redis.core.ReactiveStringRedisTemplate;
import org.springframework.http.MediaType;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.web.reactive.server.WebTestClient;

import static com.github.tomakehurst.wiremock.client.WireMock.aResponse;
import static com.github.tomakehurst.wiremock.client.WireMock.any;
import static com.github.tomakehurst.wiremock.client.WireMock.anyUrl;
import static com.github.tomakehurst.wiremock.core.WireMockConfiguration.wireMockConfig;

/**
 * The per-source budget behind a load balancer (ADR 0057), against a real Redis: with the test's own address as the
 * trusted proxy, each client named by the balancer's X-Forwarded-For entry has its own bucket; without it, the header
 * changes nothing, so a client cannot dodge its budget by writing the header. Each request names another carrier, so
 * only the source budget (two) is spent.
 */
class ForwardedSourceLimitsTest {

    static final WireMockServer LOGISTICS = new WireMockServer(wireMockConfig().dynamicPort());
    static final AtomicInteger CARRIERS = new AtomicInteger();

    static {
        LOGISTICS.start();
        LOGISTICS.stubFor(any(anyUrl()).willReturn(aResponse().withStatus(204)));
    }

    @AfterAll
    static void stop() {
        LOGISTICS.stop();
    }

    static void register(DynamicPropertyRegistry registry) {
        TestIssuer.register(registry);
        registry.add("LOGISTICS_SERVICE_URI", () -> TestIssuer.url(LOGISTICS));
    }

    static WebTestClient.ResponseSpec push(int port, String forwardedFor) {
        WebTestClient.RequestBodySpec request = TestIssuer.gateway(port).responseTimeout(Duration.ofSeconds(10)).build()
                .post().uri("/api/v1/dcsa/notifications/carrier-" + CARRIERS.incrementAndGet())
                .contentType(MediaType.APPLICATION_JSON);
        if (forwardedFor != null) {
            request.header("X-Forwarded-For", forwardedFor);
        }
        return request.bodyValue("[]").exchange();
    }

    /** A cold context's first call takes its time (Redis, the script, the pool); then the source's bucket refills. */
    static void warmUp(int port) throws InterruptedException {
        push(port, "192.0.2.250").expectStatus().isNoContent();
        Thread.sleep(3_000);
        // The limiter refills per whole second: the requests that follow all fall inside one.
        long intoTheSecond = System.currentTimeMillis() % 1000;
        if (intoTheSecond > 100) {
            Thread.sleep(1000 - intoTheSecond);
        }
    }

    abstract static class Limited {

        @Autowired
        ReactiveStringRedisTemplate redis;

        @AfterEach
        void forgetTheBuckets() {
            RateLimitBuckets.forgetAll(redis);
        }
    }

    @Nested
    @SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT, properties = {
            "management.server.port=0", "GATEWAY_TRUSTED_PROXIES=127.0.0.1/32, ::1/128",
            "RATE_LIMIT_WEBHOOK_SOURCE_RPS=1", "RATE_LIMIT_WEBHOOK_SOURCE_BURST=2"})
    class BehindATrustedProxy extends Limited {

        @DynamicPropertySource
        static void properties(DynamicPropertyRegistry registry) {
            register(registry);
        }

        @LocalServerPort
        int port;

        @Test
        void eachForwardedClientHasItsOwnBudgetAndAForgedEntryDoesNotChooseIt() throws InterruptedException {
            warmUp(port);
            push(port, "203.0.113.7").expectStatus().isNoContent();
            // The client wrote 198.51.100.1 itself; the balancer appended 203.0.113.7, whose budget it spends.
            push(port, "198.51.100.1, 203.0.113.7").expectStatus().isNoContent();
            push(port, "203.0.113.7").expectStatus().isEqualTo(429);
            // Another client behind the same balancer still has its own.
            push(port, "203.0.113.8").expectStatus().isNoContent();
        }
    }

    @Nested
    @SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT, properties = {
            "management.server.port=0",
            "RATE_LIMIT_WEBHOOK_SOURCE_RPS=1", "RATE_LIMIT_WEBHOOK_SOURCE_BURST=2"})
    class WithoutATrustedProxy extends Limited {

        @DynamicPropertySource
        static void properties(DynamicPropertyRegistry registry) {
            register(registry);
        }

        @LocalServerPort
        int port;

        @Test
        void aClientWritingTheHeaderStillSpendsItsOwnBudget() throws InterruptedException {
            warmUp(port);
            push(port, "203.0.113.7").expectStatus().isNoContent();
            push(port, "203.0.113.8").expectStatus().isNoContent();
            push(port, "203.0.113.9").expectStatus().isEqualTo(429);
        }
    }
}
