package com.freightflow.banking.support;

import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.context.ApplicationContext;
import org.springframework.jdbc.core.JdbcTemplate;

import java.util.List;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * The service runs as banking_app, not as the owner (ADR 0041): it reads and writes rows, never the schema, and may
 * not even attempt to change the ledger's history; the collector's monitoring role reads statistics only. The service
 * cannot migrate, and the owner that does is no superuser (ADR 0048).
 */
class DatabaseRolesIntegrationTest extends IntegrationTest {

    private static final List<String> APPEND_ONLY = List.of("journal_entries", "postings", "hold_extensions",
            "system_balance_checkpoints", "customs_settlements");

    @Autowired
    private JdbcTemplate jdbcTemplate;

    @Autowired
    private ApplicationContext context;

    @Test
    void theServiceCannotSwitchOffTheLedgersTriggers() {
        assertThatThrownBy(() -> jdbcTemplate.execute("ALTER TABLE postings DISABLE TRIGGER trg_postings_append_only"))
                .hasStackTraceContaining("must be owner");
        assertThatThrownBy(() -> jdbcTemplate.execute("ALTER TABLE journal_entries DISABLE TRIGGER ALL"))
                .hasStackTraceContaining("must be owner");
        // Replica mode fires no ordinary trigger; only a superuser may set it.
        assertThatThrownBy(() -> jdbcTemplate.execute("SET session_replication_role = replica"))
                .hasStackTraceContaining("permission denied");
        assertThatThrownBy(() -> jdbcTemplate.execute("DROP TRIGGER trg_postings_append_only ON postings"))
                .hasStackTraceContaining("must be owner");
    }

    @Test
    void theServiceHasNoFlywayAndTheOwnerIsNoSuperuser() {
        assertThat(context.getBeanNamesForType(Flyway.class)).isEmpty();
        assertThat(jdbcTemplate.queryForObject(
                "SELECT rolsuper FROM pg_roles WHERE rolname = ?", Boolean.class, SharedContainers.OWNER)).isFalse();
        assertThat(jdbcTemplate.queryForObject(
                "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database()", String.class))
                .isEqualTo(SharedContainers.OWNER);
    }

    @Test
    void theServiceIsItsRuntimeRoleWithoutAnyPowerOverTheSchema() {
        assertThat(jdbcTemplate.queryForObject("SELECT current_user", String.class)).isEqualTo("banking_app");
        assertThat(jdbcTemplate.queryForObject(
                "SELECT rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls FROM pg_roles WHERE rolname = current_user",
                Boolean.class)).isFalse();
        assertThatThrownBy(() -> jdbcTemplate.execute("CREATE TABLE intruder (id int)"))
                .hasStackTraceContaining("permission denied");
        assertThatThrownBy(() -> jdbcTemplate.execute("ALTER TABLE accounts ADD COLUMN intruder int"))
                .hasStackTraceContaining("must be owner");
        assertThatThrownBy(() -> jdbcTemplate.queryForList("SELECT * FROM flyway_schema_history"))
                .hasStackTraceContaining("permission denied");
    }

    @Test
    void theLedgerIsInsertOnlyForTheService() {
        for (String table : APPEND_ONLY) {
            assertThat(privileges("banking_app", table)).as(table).containsExactlyInAnyOrder("INSERT", "SELECT");
        }
        assertThat(privileges("banking_app", "reference_rates")).as("decided once, never deleted")
                .containsExactlyInAnyOrder("INSERT", "SELECT", "UPDATE");
        assertThat(privileges("banking_app", "accounts")).containsExactlyInAnyOrder("INSERT", "SELECT", "UPDATE",
                "DELETE");
    }

    @Test
    void monitoringReadsStatisticsAndNoRows() {
        assertThat(jdbcTemplate.queryForObject("SELECT pg_has_role('monitoring', 'pg_monitor', 'MEMBER')",
                Boolean.class)).isTrue();
        assertThat(privileges("monitoring", "postings")).isEmpty();
        assertThat(privileges("monitoring", "accounts")).isEmpty();
    }

    private List<String> privileges(String role, String table) {
        return jdbcTemplate.queryForList("""
                SELECT privilege_type FROM (VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE')) AS p(privilege_type)
                WHERE has_table_privilege(?, ?, privilege_type)
                """, String.class, role, table);
    }
}
