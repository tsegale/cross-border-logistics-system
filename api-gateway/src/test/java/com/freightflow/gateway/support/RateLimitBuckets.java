package com.freightflow.gateway.support;

import java.time.Duration;

import org.springframework.data.redis.core.ReactiveStringRedisTemplate;
import org.springframework.data.redis.core.ScanOptions;
import reactor.core.publisher.Mono;

/**
 * The rate limiter's token buckets in the test JVM's one Redis ({@link TestIssuer#REDIS}). Buckets are keyed by the
 * caller, the carrier or the source address only ({@code request_rate_limiter.{<key>}.tokens}), so a bucket one
 * class empties at a low rate is still empty, or refilling at that class's rate, when the next class sends the same
 * key. A class that empties buckets forgets them after each test.
 */
public final class RateLimitBuckets {

    private RateLimitBuckets() {
    }

    public static void forgetAll(ReactiveStringRedisTemplate redis) {
        redis.scan(ScanOptions.scanOptions().match("request_rate_limiter.*").count(1000).build())
                .collectList()
                .flatMap(keys -> keys.isEmpty() ? Mono.just(0L)
                        : redis.delete(keys.toArray(String[]::new)))
                .block(Duration.ofSeconds(10));
    }
}
