package com.freightflow.banking.migration;

import com.freightflow.banking.support.IsolatedDatabase;
import com.freightflow.banking.support.SharedContainers;
import org.flywaydb.core.api.output.MigrateResult;
import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.datasource.DriverManagerDataSource;
import org.testcontainers.junit.jupiter.Testcontainers;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/** The image's migrate mode (ADR 0048): as the owner only, repeatable, and the roles' passwords set on every run. */
@Testcontainers(disabledWithoutDocker = true)
class DatabaseMigrationIntegrationTest {

    @Test
    void aSuperuserIsRefusedBeforeAnythingChanges() {
        IsolatedDatabase database = IsolatedDatabase.create("migration_superuser");
        DatabaseMigration.Settings asSuperuser = new DatabaseMigration.Settings(database.url(),
                SharedContainers.POSTGRES.getUsername(), SharedContainers.POSTGRES.getPassword(),
                SharedContainers.APP_PASSWORD, "");

        assertThatThrownBy(() -> DatabaseMigration.migrate(asSuperuser))
                .isInstanceOf(IllegalStateException.class)
                .hasMessageContaining("must not be a superuser");
    }

    @Test
    void aSecondRunAppliesNothingAndSetsTheRuntimeRolesPasswordAgain() {
        IsolatedDatabase database = IsolatedDatabase.create("migration_rerun");
        String rotated = "banking-app-rotated-password";

        try {
            MigrateResult again = DatabaseMigration.migrate(new DatabaseMigration.Settings(database.url(),
                    SharedContainers.OWNER, SharedContainers.OWNER_PASSWORD, rotated, ""));

            assertThat(again.migrationsExecuted).isZero();
            JdbcTemplate runtime = new JdbcTemplate(new DriverManagerDataSource(database.url(), "banking_app", rotated));
            assertThat(runtime.queryForObject("SELECT current_user", String.class)).isEqualTo("banking_app");
        } finally {
            // The role is the cluster's: every other test logs in with the original password.
            SharedContainers.migrate(database.url());
        }
    }

    @Test
    void settingsComeFromTheSecretFilesBeforeTheEnvironment(@org.junit.jupiter.api.io.TempDir Path secrets)
            throws Exception {
        Files.writeString(secrets.resolve("banking_db_password"), "owner-from-file\n");
        Files.writeString(secrets.resolve("banking_db_app_password"), "app-from-file\n");
        Map<String, String> environment = Map.of(
                "FREIGHTFLOW_SECRETS_DIR", secrets.toString(),
                "BANKING_DB_URL", "jdbc:postgresql://banking-db:5432/banking",
                "BANKING_DB_PASSWORD", "owner-from-environment",
                "DB_MONITORING_PASSWORD", "monitoring-from-environment");

        DatabaseMigration.Settings settings = DatabaseMigration.Settings.from(environment::get);

        assertThat(settings.url()).isEqualTo("jdbc:postgresql://banking-db:5432/banking");
        assertThat(settings.owner()).isEqualTo("banking");
        assertThat(settings.ownerPassword()).isEqualTo("owner-from-file");
        assertThat(settings.appPassword()).isEqualTo("app-from-file");
        assertThat(settings.monitoringPassword()).isEqualTo("monitoring-from-environment");
        assertThat(settings.toString()).doesNotContain("from-file", "from-environment");
    }

    @Test
    void withoutTheOwnersPasswordNothingRuns(@org.junit.jupiter.api.io.TempDir Path empty) {
        Map<String, String> environment = Map.of("FREIGHTFLOW_SECRETS_DIR", empty.toString(),
                "BANKING_DB_APP_PASSWORD", "app");

        assertThatThrownBy(() -> DatabaseMigration.Settings.from(environment::get))
                .isInstanceOf(IllegalArgumentException.class)
                .hasMessageContaining("the owner's password");
    }
}
