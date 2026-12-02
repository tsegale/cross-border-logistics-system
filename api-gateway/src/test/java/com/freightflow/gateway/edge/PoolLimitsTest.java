package com.freightflow.gateway.edge;

import com.freightflow.gateway.support.TestIssuer;
import com.github.tomakehurst.wiremock.WireMockServer;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Test;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.web.reactive.server.EntityExchangeResult;
import org.springframework.test.web.reactive.server.WebTestClient;

import java.time.Duration;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;

import static com.github.tomakehurst.wiremock.client.WireMock.any;
import static com.github.tomakehurst.wiremock.client.WireMock.anyUrl;
import static com.github.tomakehurst.wiremock.client.WireMock.okJson;
import static com.github.tomakehurst.wiremock.client.WireMock.postRequestedFor;
import static com.github.tomakehurst.wiremock.client.WireMock.urlPathEqualTo;
import static com.github.tomakehurst.wiremock.core.WireMockConfiguration.wireMockConfig;
import static org.assertj.core.api.Assertions.assertThat;
import static org.awaitility.Awaitility.await;

/**
 * The upstream pool is bounded (ADR 0049): when every connection to a service is busy, a request waits at most the
 * acquire timeout and is then refused with 503 upstream-busy, without being sent, instead of opening one more
 * connection. Also pins the names of reactor-netty's shaded pool exceptions that GatewayProblemHandler matches.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT, properties = {
        "management.server.port=0",
        "spring.cloud.gateway.server.webflux.httpclient.pool.max-connections=1",
        "spring.cloud.gateway.server.webflux.httpclient.pool.acquire-timeout=300",
        "RATE_LIMIT_BOOKING_RPS=1000",
        "RATE_LIMIT_BOOKING_BURST=1000"
})
class PoolLimitsTest {

    static final WireMockServer UPSTREAM = new WireMockServer(wireMockConfig().dynamicPort());

    static {
        UPSTREAM.start();
        UPSTREAM.stubFor(any(anyUrl()).willReturn(okJson("{}").withFixedDelay(3_000)));
    }

    @DynamicPropertySource
    static void properties(DynamicPropertyRegistry registry) {
        TestIssuer.register(registry);
        registry.add("LOGISTICS_SERVICE_URI", () -> TestIssuer.url(UPSTREAM));
        registry.add("BANKING_SERVICE_URI", () -> TestIssuer.url(UPSTREAM));
        registry.add("KEYCLOAK_SERVICE_URI", () -> TestIssuer.url(UPSTREAM));
    }

    @AfterAll
    static void stop() {
        UPSTREAM.stop();
    }

    @LocalServerPort
    private int port;

    private EntityExchangeResult<String> book(String key) {
        return TestIssuer.gateway(port).responseTimeout(Duration.ofSeconds(10)).build()
                .post().uri("/api/v1/shipments")
                .header(HttpHeaders.AUTHORIZATION, TestIssuer.bearer(TestIssuer.customer()))
                .header("Idempotency-Key", key)
                .contentType(MediaType.APPLICATION_JSON).bodyValue("{}")
                .exchange().expectBody(String.class).returnResult();
    }

    @Test
    void aRequestThatFindsEveryConnectionBusyIsRefusedWithoutBeingSent() throws Exception {
        UPSTREAM.resetRequests();
        CompletableFuture<EntityExchangeResult<String>> first = CompletableFuture.supplyAsync(() -> book("pool-1"));
        // The first booking holds the pool's only connection for 3 s.
        await().atMost(Duration.ofSeconds(5))
                .until(() -> UPSTREAM.countRequestsMatching(postRequestedFor(urlPathEqualTo("/api/v1/shipments"))
                        .build()).getCount() == 1);

        long started = System.nanoTime();
        EntityExchangeResult<String> second = book("pool-2");
        long waitedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);

        assertThat(second.getStatus().value()).isEqualTo(503);
        assertThat(second.getResponseHeaders().getFirst(HttpHeaders.RETRY_AFTER)).isEqualTo("1");
        assertThat(second.getResponseBody()).contains("\"type\":\"https://freightflow.dev/problems/upstream-busy\"");
        assertThat(waitedMs).as("refused after the acquire timeout, not the response timeout").isLessThan(2_500);
        assertThat(first.get(10, TimeUnit.SECONDS).getStatus().value()).isEqualTo(200);
        // Only the first booking reached the service.
        assertThat(UPSTREAM.countRequestsMatching(postRequestedFor(urlPathEqualTo("/api/v1/shipments")).build())
                .getCount()).isEqualTo(1);
    }
}
