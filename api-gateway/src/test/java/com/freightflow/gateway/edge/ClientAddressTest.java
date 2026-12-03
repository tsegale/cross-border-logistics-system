package com.freightflow.gateway.edge;

import java.net.InetSocketAddress;
import org.junit.jupiter.api.Test;
import org.springframework.mock.http.server.reactive.MockServerHttpRequest;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/** Whose address a request is (ADR 0057): the load balancer's last X-Forwarded-For entry, or the TCP peer. */
class ClientAddressTest {

    private static final ClientAddress BEHIND_THE_ALB = new ClientAddress("10.40.240.0/22, 2001:db8::/32");
    private static final ClientAddress DIRECT = new ClientAddress("");

    private static MockServerHttpRequest from(String peer, String... forwarded) {
        MockServerHttpRequest.BaseBuilder<?> request = MockServerHttpRequest.get("/")
                .remoteAddress(new InetSocketAddress(peer, 40000));
        for (String value : forwarded) {
            request.header(ClientAddress.HEADER, value);
        }
        return request.build();
    }

    @Test
    void fromTheLoadBalancerTheLastEntryIsTheClient() {
        assertThat(BEHIND_THE_ALB.of(from("10.40.241.17", "203.0.113.7"))).isEqualTo("203.0.113.7");
    }

    @Test
    void whatTheClientPutInTheHeaderItselfIsIgnored() {
        // The client wrote "198.51.100.1"; the balancer appended the address it really came from.
        assertThat(BEHIND_THE_ALB.of(from("10.40.241.17", "198.51.100.1, 203.0.113.7"))).isEqualTo("203.0.113.7");
        assertThat(BEHIND_THE_ALB.of(from("10.40.241.17", "198.51.100.1", "203.0.113.7"))).isEqualTo("203.0.113.7");
    }

    @Test
    void fromAnyOtherPeerTheHeaderIsNotBelieved() {
        assertThat(BEHIND_THE_ALB.of(from("192.0.2.10", "203.0.113.7"))).isEqualTo("192.0.2.10");
        assertThat(DIRECT.of(from("127.0.0.1", "203.0.113.7"))).isEqualTo("127.0.0.1");
    }

    @Test
    void withoutAHeaderOrWithAnEntryThatIsNotAnAddressThePeerIsTheClient() {
        assertThat(BEHIND_THE_ALB.of(from("10.40.241.17"))).isEqualTo("10.40.241.17");
        assertThat(BEHIND_THE_ALB.of(from("10.40.241.17", "203.0.113.7, unknown"))).isEqualTo("10.40.241.17");
        // A host name is never looked up: it would let a client make the gateway query DNS.
        assertThat(BEHIND_THE_ALB.of(from("10.40.241.17", "dead.beef"))).isEqualTo("10.40.241.17");
        assertThat(BEHIND_THE_ALB.of(from("10.40.241.17", "203.0.113.300"))).isEqualTo("10.40.241.17");
    }

    @Test
    void ipv6PeersAndClientsAreUnderstood() {
        assertThat(BEHIND_THE_ALB.of(from("2001:db8::5", "2001:db8:ffff::1"))).isEqualTo("2001:db8:ffff:0:0:0:0:1");
        assertThat(BEHIND_THE_ALB.of(from("2001:db9::5", "203.0.113.7"))).isEqualTo("2001:db9:0:0:0:0:0:5");
    }

    @Test
    void rangesMatchOnTheirPrefixOnly() {
        assertThat(BEHIND_THE_ALB.of(from("10.40.243.255", "203.0.113.7"))).isEqualTo("203.0.113.7");
        assertThat(BEHIND_THE_ALB.of(from("10.40.244.0", "203.0.113.7"))).isEqualTo("10.40.244.0");
    }

    @Test
    void aMisconfiguredRangeStopsTheStart() {
        assertThatThrownBy(() -> new ClientAddress("alb.internal/24")).isInstanceOf(IllegalArgumentException.class);
        assertThatThrownBy(() -> new ClientAddress("10.0.0.0/33")).isInstanceOf(IllegalArgumentException.class);
    }
}
