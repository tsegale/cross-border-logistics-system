package com.freightflow.gateway.edge;

import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.UnknownHostException;
import java.util.Arrays;
import java.util.List;
import java.util.Optional;
import java.util.regex.Pattern;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.server.reactive.ServerHttpRequest;
import org.springframework.stereotype.Component;

/**
 * The client's address (ADR 0057). Behind AWS's load balancer the TCP peer is the balancer, which appends the address
 * it received the connection from as the last entry of {@code X-Forwarded-For}. So: when the peer is one of the
 * trusted proxies ({@code freightflow.edge.trusted-proxies}, the VPC's public subnets on AWS, none on the laptop), the
 * last entry is the client; every earlier entry is whatever the client sent and is ignored. From any other peer, or
 * with an entry that is not an IP literal, the peer itself is the client. A forged header therefore never chooses
 * another client's rate-limit bucket.
 */
@Component
public class ClientAddress {

    static final String HEADER = "X-Forwarded-For";
    // An IP literal only, never a name, which InetAddress would look up in DNS: dotted-quad IPv4, or IPv6 (a colon,
    // which no host name contains, so InetAddress parses it without a lookup).
    private static final Pattern IPV4 = Pattern.compile("((25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)\\.){3}(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)");
    private static final Pattern IPV6 = Pattern.compile("[0-9a-fA-F:.]{2,45}");

    private final List<Cidr> trusted;

    public ClientAddress(@Value("${freightflow.edge.trusted-proxies:}") String trustedProxies) {
        this.trusted = Arrays.stream(trustedProxies.split(","))
                .map(String::strip).filter(cidr -> !cidr.isEmpty()).map(Cidr::parse).toList();
    }

    /** The client's address as text, or "unknown" when the connection has none. */
    public String of(ServerHttpRequest request) {
        Optional<InetAddress> peer = Optional.ofNullable(request.getRemoteAddress()).map(InetSocketAddress::getAddress);
        if (peer.isEmpty()) {
            return "unknown";
        }
        if (trusted.stream().anyMatch(cidr -> cidr.contains(peer.get()))) {
            Optional<InetAddress> forwarded = lastForwarded(request);
            if (forwarded.isPresent()) {
                return forwarded.get().getHostAddress();
            }
        }
        return peer.get().getHostAddress();
    }

    private static Optional<InetAddress> lastForwarded(ServerHttpRequest request) {
        List<String> values = request.getHeaders().getOrEmpty(HEADER);
        if (values.isEmpty()) {
            return Optional.empty();
        }
        String last = values.getLast();
        String entry = last.substring(last.lastIndexOf(',') + 1).strip();
        return literal(entry);
    }

    static Optional<InetAddress> literal(String text) {
        boolean ipv4 = IPV4.matcher(text).matches();
        boolean ipv6 = text.contains(":") && IPV6.matcher(text).matches();
        if (!ipv4 && !ipv6) {
            return Optional.empty();
        }
        try {
            return Optional.of(InetAddress.getByName(text));
        } catch (UnknownHostException notAnAddress) {
            return Optional.empty();
        }
    }

    /** An address range: the network's bytes and how many leading bits must match. */
    record Cidr(byte[] network, int bits) {

        static Cidr parse(String text) {
            String[] parts = text.split("/", 2);
            InetAddress address = literal(parts[0]).orElseThrow(
                    () -> new IllegalArgumentException("freightflow.edge.trusted-proxies: not an address: " + text));
            int max = address.getAddress().length * 8;
            int bits = parts.length == 2 ? Integer.parseInt(parts[1]) : max;
            if (bits < 0 || bits > max) {
                throw new IllegalArgumentException("freightflow.edge.trusted-proxies: bad prefix length: " + text);
            }
            return new Cidr(address.getAddress(), bits);
        }

        boolean contains(InetAddress address) {
            byte[] candidate = address.getAddress();
            if (candidate.length != network.length) {
                return false;
            }
            int whole = bits / 8;
            for (int i = 0; i < whole; i++) {
                if (candidate[i] != network[i]) {
                    return false;
                }
            }
            int rest = bits % 8;
            if (rest == 0) {
                return true;
            }
            int mask = 0xFF << (8 - rest) & 0xFF;
            return (candidate[whole] & mask) == (network[whole] & mask);
        }
    }
}
