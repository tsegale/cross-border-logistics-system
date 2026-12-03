package com.freightflow.gateway.ratelimit;

import io.lettuce.core.ClientOptions;
import io.lettuce.core.TimeoutOptions;
import org.springframework.boot.data.redis.autoconfigure.LettuceClientConfigurationBuilderCustomizer;
import org.springframework.cloud.gateway.filter.ratelimit.KeyResolver;
import org.springframework.cloud.gateway.filter.ratelimit.RedisRateLimiter;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.context.annotation.Primary;
import org.springframework.security.oauth2.server.resource.authentication.JwtAuthenticationToken;
import reactor.core.publisher.Mono;

/** Per-caller token buckets on money-moving routes (ADR 0017), as in Smart Tours' ADR 0010. */
@Configuration
public class RateLimitConfig {

    /**
     * {@code caller:<client id>:<subject>}: one budget per person per client, and one per machine client. Money-moving
     * routes are never anonymous (the security chain answers 401 first), so there is no address-based fallback key.
     */
    @Bean
    @Primary
    KeyResolver callerKeyResolver() {
        return exchange -> exchange.getPrincipal()
                .filter(JwtAuthenticationToken.class::isInstance)
                .map(principal -> ((JwtAuthenticationToken) principal).getToken())
                .map(token -> "caller:" + token.getClaimAsString("azp") + ":" + token.getSubject())
                .switchIfEmpty(Mono.just("caller:anonymous"));
    }

    @Bean
    RateLimitGatewayFilterFactory rateLimitGatewayFilterFactory(RedisRateLimiter redisRateLimiter,
                                                                KeyResolver callerKeyResolver,
                                                                io.micrometer.core.instrument.MeterRegistry meters,
                                                                com.freightflow.gateway.edge.ClientAddress clientAddress) {
        return new RateLimitGatewayFilterFactory(redisRateLimiter, callerKeyResolver, meters, clientAddress);
    }

    /**
     * When Redis is unreachable, fail the command at once instead of queueing it until the timeout: the limiter then
     * decides fail-open or fail-closed immediately, per route. Changes the options Boot built rather than replacing
     * them: those carry the TLS settings from the SSL bundle (ADR 0039), and new options would connect without them.
     */
    @Bean
    LettuceClientConfigurationBuilderCustomizer failFastWhenRedisIsDown() {
        return builder -> {
            ClientOptions current = builder.build().getClientOptions().orElseGet(ClientOptions::create);
            builder.clientOptions(current.mutate()
                    .disconnectedBehavior(ClientOptions.DisconnectedBehavior.REJECT_COMMANDS)
                    .autoReconnect(true)
                    .timeoutOptions(TimeoutOptions.enabled())
                    .build());
        };
    }
}
