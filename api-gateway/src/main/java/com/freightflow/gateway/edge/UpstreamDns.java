package com.freightflow.gateway.edge;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.cloud.gateway.config.HttpClientCustomizer;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

import java.time.Duration;

/**
 * How long the gateway trusts a service's address. reactor-netty keeps a DNS answer for its full TTL, and Docker's
 * resolver answers with 600 s: a service that came back on a new address (a restore's one-off container took its old
 * one) got no traffic for up to ten minutes after it was ready. The restore drill measured 574 s (ADR 0046). Capped,
 * a moved service is found again within this time; a lookup on the compose network costs well under a millisecond.
 */
@Configuration(proxyBeanMethods = false)
public class UpstreamDns {

    @Bean
    HttpClientCustomizer upstreamAddressesExpire(@Value("${freightflow.gateway.dns-cache-ttl:5s}") Duration ttl) {
        return http -> http.resolver(spec -> spec.cacheMaxTimeToLive(ttl).cacheNegativeTimeToLive(Duration.ZERO));
    }
}
