package com.freightflow.banking.migration;

import com.freightflow.banking.support.SharedContainers;
import org.flywaydb.core.Flyway;
import org.flywaydb.core.api.output.MigrateResult;
import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.datasource.DriverManagerDataSource;
import org.testcontainers.images.builder.Transferable;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.postgresql.PostgreSQLContainer;
import org.testcontainers.utility.DockerImageName;
import org.testcontainers.utility.MountableFile;

import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * A volume from before ADR 0048, whose owner is the image's bootstrap superuser, is converted in place by the database
 * image's infra/postgres/roles.sh: the superuser renamed postgres, the owner a role without superuser that owns every
 * object, sets the runtime role's password, and gives later tables the same grants.
 */
@Testcontainers(disabledWithoutDocker = true)
class OwnerRoleConversionIntegrationTest {

    private static final String OLD_PASSWORD = "the-old-owner-password";
    private static final String APP_PASSWORD = "converted-app-password";

    @Test
    void anOwnerThatWasTheBootstrapSuperuserLosesTheAttributeAndKeepsTheSchema() throws Exception {
        try (PostgreSQLContainer old = new PostgreSQLContainer(DockerImageName.parse("postgres:17-alpine"))
                .withDatabaseName("banking")
                .withUsername("banking")
                .withPassword(OLD_PASSWORD)
                .withEnv("FREIGHTFLOW_DB_OWNER", "banking")
                .withEnv("FREIGHTFLOW_DB_OWNER_PASSWORD_FILE", "/run/secrets/banking_db_password")
                .withEnv("FREIGHTFLOW_DB_OWNER_MANAGES_ROLES", "true")
                .withCopyToContainer(Transferable.of(OLD_PASSWORD), "/run/secrets/banking_db_password")
                .withCopyFileToContainer(MountableFile.forHostPath("../infra/postgres/roles.sh"),
                        "/etc/freightflow/postgres/roles.sh")) {
            old.start();
            // As every service started before ADR 0048: Flyway inside it, as the bootstrap superuser.
            Flyway.configure().dataSource(old.getJdbcUrl(), "banking", OLD_PASSWORD)
                    .placeholders(Map.of("app-password", "before", "monitoring-password", ""))
                    .load().migrate();

            SharedContainers.setUpRoles(old);
            SharedContainers.setUpRoles(old);

            JdbcTemplate owner = new JdbcTemplate(new DriverManagerDataSource(old.getJdbcUrl(), "banking", OLD_PASSWORD));
            assertThat(owner.queryForObject("SELECT rolname || ' ' || rolsuper FROM pg_roles WHERE oid = 10",
                    String.class)).isEqualTo("postgres true");
            assertThat(owner.queryForObject(
                    "SELECT rolsuper OR rolcreatedb OR rolbypassrls OR rolreplication FROM pg_roles WHERE rolname = 'banking'",
                    Boolean.class)).isFalse();
            assertThat(owner.queryForObject("SELECT count(*) FROM pg_roles WHERE rolname = 'freightflow_setup'",
                    Integer.class)).isZero();
            assertThat(owner.queryForList("""
                    SELECT c.relname FROM pg_class c
                    WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'S')
                      AND c.relowner <> 'banking'::regrole
                    UNION ALL
                    SELECT p.proname FROM pg_proc p
                    WHERE p.pronamespace = 'public'::regnamespace AND p.proowner <> 'banking'::regrole
                    """, String.class)).as("objects the owner does not own").isEmpty();

            // The migrate mode runs on it: nothing to apply, and the runtime role's password set by the new owner.
            MigrateResult result = DatabaseMigration.migrate(new DatabaseMigration.Settings(old.getJdbcUrl(), "banking",
                    OLD_PASSWORD, APP_PASSWORD, ""));
            assertThat(result.migrationsExecuted).isZero();
            JdbcTemplate runtime = new JdbcTemplate(new DriverManagerDataSource(old.getJdbcUrl(), "banking_app",
                    APP_PASSWORD));
            assertThat(runtime.queryForObject("SELECT count(*) FROM accounts", Integer.class)).isPositive();

            // A table a later migration creates gets the runtime role's grants, as V13's default privileges said.
            owner.execute("CREATE TABLE later_table (id int)");
            assertThat(owner.queryForObject("SELECT has_table_privilege('banking_app', 'later_table', 'INSERT')",
                    Boolean.class)).isTrue();
        }
    }
}
