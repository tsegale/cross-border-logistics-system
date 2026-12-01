package com.freightflow.logistics.payment;

import com.freightflow.logistics.telemetry.BoundedGauge;
import com.freightflow.logistics.common.RequestIdFilter;
import com.freightflow.logistics.outbox.OutboxClaims;
import com.freightflow.logistics.outbox.OutboxMetrics;
import com.freightflow.logistics.telemetry.TraceContext;
import io.micrometer.core.instrument.Gauge;
import jakarta.annotation.PreDestroy;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.tracing.Span;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.slf4j.MDC;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

import java.time.Clock;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

/**
 * Sends due payment commands to banking-service (ADR 0012). Safe on several instances: commands are claimed with
 * {@code FOR UPDATE SKIP LOCKED} and a lease, the HTTP call runs outside any database transaction, and the outcome
 * is recorded in its own transaction. Disable with {@code freightflow.logistics.payments.relay-enabled=false}
 * (tests drive {@link #relayOnce()} themselves).
 */
@Component
public class PaymentCommandRelay {

    private static final Logger log = LoggerFactory.getLogger(PaymentCommandRelay.class);

    private final PaymentCommands outbox;
    private final PaymentCommandRepository commands;
    private final BankingPayments banking;
    private final PaymentOutcomeRecorder recorder;
    private final PaymentProperties properties;
    private final Clock clock;
    private final boolean enabled;
    private final ExecutorService executor;
    private final TraceContext traces;

    public PaymentCommandRelay(PaymentCommands outbox, PaymentCommandRepository commands, BankingPayments banking,
                               PaymentOutcomeRecorder recorder, PaymentProperties properties, Clock clock,
                               MeterRegistry meters, OutboxClaims claims, TraceContext traces,
                               @Value("${freightflow.logistics.payments.relay-enabled:true}") boolean enabled) {
        this.outbox = outbox;
        this.traces = traces;
        this.commands = commands;
        this.banking = banking;
        this.recorder = recorder;
        this.properties = properties;
        this.clock = clock;
        this.enabled = enabled;
        this.executor = Executors.newFixedThreadPool(properties.parallelism(),
                Thread.ofPlatform().name("payment-relay-", 0).daemon(true).factory());
        OutboxMetrics.register(meters, claims, "payment-commands", PaymentCommands.TABLE, "created_at");
        Gauge.builder("freightflow.payment.commands.parked", new BoundedGauge(outbox::countParked), BoundedGauge::value)
                .strongReference(true)
                .description("Payment commands out of attempts, waiting for an operator")
                .register(meters);
    }

    @Scheduled(fixedDelayString = "${freightflow.logistics.payments.relay-interval:500ms}")
    public void scheduledRelay() {
        if (enabled) {
            relayDue();
        }
    }

    /**
     * Runs rounds until a round claims less than a full batch, a command gets no answer from banking, or
     * {@code payments.max-rounds} is reached, as the event relay does. One batch per run would cap payments at
     * {@code batch-size} per {@code relay-interval} however fast banking answers (ADR 0045). Returns how many
     * commands it claimed.
     */
    public int relayDue() {
        int claimed = 0;
        for (int round = 0; round < properties.maxRounds(); round++) {
            Round result = round();
            claimed += result.claimed();
            if (result.claimed() < properties.batchSize() || !result.allAnswered()) {
                break;
            }
        }
        return claimed;
    }

    /**
     * Claims one batch and sends its commands in parallel, at most {@code payments.parallelism} at a time (the same
     * as the payments bulkhead, ADR 0013). Returns when every command of the batch has an outcome recorded, so a run
     * never overlaps the next one. Returns how many commands it claimed.
     */
    public int relayOnce() {
        return round().claimed();
    }

    private Round round() {
        List<UUID> claimed = outbox.claimDue(properties.batchSize(), properties.lease());
        List<Callable<Boolean>> sends = claimed.stream().<Callable<Boolean>>map(id -> () -> sendOne(id)).toList();
        boolean allAnswered = true;
        try {
            for (Future<Boolean> done : executor.invokeAll(sends)) {
                allAnswered &= done.get();
            }
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
            allAnswered = false;
        } catch (ExecutionException ex) {
            // sendOne handles its own failures; anything here is a bug, and the lease brings the command back.
            log.error("Payment relay task failed", ex.getCause());
            allAnswered = false;
        }
        return new Round(claimed.size(), allAnswered);
    }

    /** How many commands a round claimed, and whether banking answered every one of them. */
    private record Round(int claimed, boolean allAnswered) {
    }

    @PreDestroy
    void stop() {
        executor.shutdown();
    }

    /** Sends one command and records its outcome. Returns false when banking gave no answer. */
    private boolean sendOne(UUID id) {
        PaymentCommand command = commands.findById(id).orElse(null);
        if (command == null || command.getStatus() != PaymentCommandStatus.PENDING) {
            return true;
        }
        // The command's idempotency key is its request id in both services' logs (ADR 0015), and in the events its
        // outcome causes. The call to banking continues the trace that enqueued the command (ADR 0030).
        Span span = traces.continueFrom(command.getTraceparent(), "payment-command send")
                .tag("freightflow.payment_command.type", command.getCommand().name())
                .tag("freightflow.payment_command.id", id.toString())
                .tag("freightflow.shipment.id", command.getShipmentId().toString())
                .tag("freightflow.payment_command.attempt", Integer.toString(command.getAttempts()));
        if (command.getHoldId() != null) {
            span.tag("freightflow.hold.id", command.getHoldId().toString());
        }
        try {
            try (MDC.MDCCloseable ignored = MDC.putCloseable(RequestIdFilter.MDC_KEY, command.getIdempotencyKey());
                 var scope = traces.inScope(span)) {
                PaymentOutcome outcome = banking.send(command);
                span.tag("freightflow.payment_command.outcome", outcome.getClass().getSimpleName());
                if (outcome instanceof PaymentOutcome.Unknown unknown && !unknown.reachedBanking()) {
                    // Circuit open, bulkhead full or no token: nothing was sent, so this does not count as an attempt.
                    log.warn("{} for shipment {} not sent, retrying later: {}", command.getCommand(),
                            command.getShipmentId(), unknown.reason());
                    outbox.refundAttempt(id, clock.instant().plus(properties.retryBackoff()));
                    return false;
                }
                try {
                    recorder.record(id, outcome);
                } catch (RuntimeException ex) {
                    // The lease runs out and the command is sent again with the same key: banking replays its answer.
                    log.error("Could not record the outcome of payment command {}; it will be retried", id, ex);
                    return false;
                }
                return !(outcome instanceof PaymentOutcome.Unknown);
            }
        } finally {
            span.end();
        }
    }
}
