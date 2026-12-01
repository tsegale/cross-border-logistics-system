package com.freightflow.logistics.payment;

import com.freightflow.logistics.outbox.OutboxClaims;
import com.freightflow.logistics.telemetry.TraceContext;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import io.micrometer.tracing.Span;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import java.util.stream.IntStream;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyInt;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.RETURNS_SELF;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

/**
 * How many rounds one scheduled run of the payment relay makes (ADR 0045). One batch per run capped payments at
 * {@code batch-size} per {@code relay-interval}; a run now goes on while its rounds claim full batches and banking
 * answers, as the event relay does. The saga itself is in {@link PaymentSagaIntegrationTest}.
 */
class PaymentCommandRelayTest {

    private static final int BATCH = 4;
    private static final int MAX_ROUNDS = 3;

    private final PaymentCommands outbox = mock(PaymentCommands.class);
    private final PaymentCommandRepository commands = mock(PaymentCommandRepository.class);
    private final BankingPayments banking = mock(BankingPayments.class);
    private final PaymentOutcomeRecorder recorder = mock(PaymentOutcomeRecorder.class);
    private final TraceContext traces = mock(TraceContext.class);
    private final List<List<UUID>> batches = new ArrayList<>();
    private PaymentCommandRelay relay;

    @BeforeEach
    void relay() {
        PaymentProperties properties = new PaymentProperties(Duration.ofMillis(500), BATCH, MAX_ROUNDS,
                Duration.ofSeconds(30), 8, Duration.ofSeconds(1), Duration.ofMinutes(5), 2);
        when(traces.continueFrom(any(), anyString())).thenReturn(mock(Span.class, RETURNS_SELF));
        when(outbox.claimDue(eq(BATCH), any())).thenAnswer(call -> batches.isEmpty() ? List.of() : batches.removeFirst());
        relay = new PaymentCommandRelay(outbox, commands, banking, recorder, properties,
                Clock.fixed(Instant.parse("2026-12-01T00:00:00Z"), ZoneOffset.UTC), new SimpleMeterRegistry(),
                mock(OutboxClaims.class), traces, true);
    }

    @AfterEach
    void stop() {
        relay.stop();
    }

    @Test
    void runsRoundsWhileEachClaimsAFullBatch() {
        answered(BATCH, BATCH, 1);

        assertThat(relay.relayDue()).isEqualTo(2 * BATCH + 1);
        verify(banking, times(2 * BATCH + 1)).send(any());
    }

    @Test
    void stopsAtMaxRoundsWithWorkLeft() {
        answered(BATCH, BATCH, BATCH, BATCH);

        assertThat(relay.relayDue()).isEqualTo(MAX_ROUNDS * BATCH);
        assertThat(batches).as("the last batch waits for the next run").hasSize(1);
    }

    @Test
    void stopsAfterARoundThatBankingDidNotAnswer() {
        List<UUID> first = queue(BATCH);
        queue(BATCH);
        when(banking.send(any())).thenReturn(new PaymentOutcome.Unknown("503 from banking", true));

        assertThat(relay.relayDue()).isEqualTo(BATCH);
        verify(recorder, times(BATCH)).record(any(), any());
        first.forEach(id -> verify(recorder).record(eq(id), any()));
        assertThat(batches).as("an outage does not become a tight loop").hasSize(1);
    }

    @Test
    void stopsAfterARoundThatWasNotSent() {
        queue(BATCH);
        queue(BATCH);
        when(banking.send(any())).thenReturn(new PaymentOutcome.Unknown("circuit open", false));

        assertThat(relay.relayDue()).isEqualTo(BATCH);
        verify(outbox, times(BATCH)).refundAttempt(any(), any());
        verify(recorder, never()).record(any(), any());
    }

    @Test
    void relayOnceStillClaimsOneBatch() {
        answered(BATCH, BATCH);

        assertThat(relay.relayOnce()).isEqualTo(BATCH);
        verify(outbox, times(1)).claimDue(anyInt(), any());
    }

    /** Queues batches of these sizes, every command answered by banking. */
    private void answered(int... sizes) {
        for (int size : sizes) {
            queue(size);
        }
        when(banking.send(any())).thenReturn(new PaymentOutcome.Succeeded(UUID.randomUUID(), null));
    }

    private List<UUID> queue(int size) {
        List<UUID> ids = IntStream.range(0, size).mapToObj(i -> UUID.randomUUID()).toList();
        for (UUID id : ids) {
            PaymentCommand command = mock(PaymentCommand.class);
            when(command.getStatus()).thenReturn(PaymentCommandStatus.PENDING);
            when(command.getCommand()).thenReturn(PaymentCommandType.AUTHORISE);
            when(command.getShipmentId()).thenReturn(UUID.randomUUID());
            when(command.getIdempotencyKey()).thenReturn("shipment-" + id + "-authorise");
            when(commands.findById(id)).thenReturn(Optional.of(command));
        }
        batches.add(new ArrayList<>(ids));
        return ids;
    }
}
