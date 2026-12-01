package com.freightflow.notification.migration;

import org.flywaydb.core.Flyway;
import org.flywaydb.core.api.output.MigrateResult;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.Map;
import java.util.function.UnaryOperator;

/**
 * The image's migrate mode (ADR 0048): {@code JarLauncher migrate} applies the Flyway migrations as the database's
 * owner and exits, 0 when the schema is current. A one-shot container in compose and a Job before each rollout on
 * Kubernetes run it; the service itself never migrates and never holds the owner's password.
 *
 * <p>No Spring context: the owner's password, the runtime role's and the monitoring role's (afterMigrate.sql sets
 * both on every run, ADR 0041) are read from the secret files and the environment here and nowhere else.
 */
public final class DatabaseMigration {

    static final String SERVICE = "notification";

    private DatabaseMigration() {
    }

    /** What a run needs; the monitoring role's password may be empty (no collector: the role cannot log in). */
    public record Settings(String url, String owner, String ownerPassword, String appPassword,
                           String monitoringPassword) {

        public Settings {
            require(url, "the database URL");
            require(owner, "the owner's name");
            require(ownerPassword, "the owner's password");
            require(appPassword, "the runtime role's password");
            monitoringPassword = monitoringPassword == null ? "" : monitoringPassword;
        }

        /**
         * As the service reads them: each password from its secret file under {@code FREIGHTFLOW_SECRETS_DIR}
         * (default {@code /run/secrets}), else from the environment; the URL and the owner from the environment.
         */
        static Settings from(UnaryOperator<String> environment) {
            Path secrets = Path.of(orDefault(environment.apply("FREIGHTFLOW_SECRETS_DIR"), "/run/secrets"));
            return new Settings(
                    orDefault(environment.apply("NOTIFICATION_DB_URL"), "jdbc:postgresql://127.0.0.1:5443/notification"),
                    orDefault(environment.apply("NOTIFICATION_DB_USER"), SERVICE),
                    secret(secrets, "notification_db_password", environment.apply("NOTIFICATION_DB_PASSWORD")),
                    secret(secrets, "notification_db_app_password", environment.apply("NOTIFICATION_DB_APP_PASSWORD")),
                    secret(secrets, "db_monitoring_password", environment.apply("DB_MONITORING_PASSWORD")));
        }

        @Override
        public String toString() {
            return "Settings[url=" + url + ", owner=" + owner + "]";
        }

        private static void require(String value, String what) {
            if (value == null || value.isBlank()) {
                throw new IllegalArgumentException("Missing " + what + ": mount secrets/notification_db_password and "
                        + "secrets/notification_db_app_password, or set NOTIFICATION_DB_PASSWORD and NOTIFICATION_DB_APP_PASSWORD. "
                        + "There are no defaults.");
            }
        }
    }

    public static void main(String[] args) {
        // Before the first logger: logback-spring.xml needs Spring, and logback's own default logs at DEBUG.
        System.setProperty("logback.configurationFile", "migration-logback.xml");
        Logger log = LoggerFactory.getLogger(DatabaseMigration.class);
        try {
            Settings settings = Settings.from(System::getenv);
            MigrateResult result = migrate(settings);
            log.info("{}: {} migration(s) applied, schema {}", settings.url(), result.migrationsExecuted,
                    result.targetSchemaVersion == null ? "already current" : "now at " + result.targetSchemaVersion);
        } catch (RuntimeException ex) {
            log.error("Migration failed; the service must not start on this schema", ex);
            System.exit(1);
        }
    }

    /** Refuses a superuser, then migrates: the schema current, the roles' passwords set. */
    public static MigrateResult migrate(Settings settings) {
        refuseSuperuser(settings);
        return Flyway.configure()
                .dataSource(settings.url(), settings.owner(), settings.ownerPassword())
                .locations("classpath:db/migration")
                .placeholders(Map.of(
                        "app-password", settings.appPassword(),
                        "monitoring-password", settings.monitoringPassword()))
                .load()
                .migrate();
    }

    /**
     * The owner must not be a superuser (ADR 0048): one could drop the ledger's triggers, and a migration that needs
     * superuser rights would pass here and fail on a managed database. Checked before anything changes.
     */
    static void refuseSuperuser(Settings settings) {
        try (Connection connection = DriverManager.getConnection(settings.url(), settings.owner(),
                settings.ownerPassword());
             Statement statement = connection.createStatement();
             ResultSet row = statement.executeQuery("SELECT rolsuper FROM pg_roles WHERE rolname = current_user")) {
            if (!row.next() || row.getBoolean(1)) {
                throw new IllegalStateException("Refusing to migrate as " + settings.owner()
                        + ": the owner must not be a superuser (ADR 0048)");
            }
        } catch (SQLException ex) {
            throw new IllegalStateException("Cannot log in to " + settings.url() + " as " + settings.owner(), ex);
        }
    }

    private static String secret(Path directory, String name, String fallback) {
        Path file = directory.resolve(name);
        if (!Files.isRegularFile(file)) {
            return fallback;
        }
        try {
            return Files.readString(file, StandardCharsets.UTF_8).strip();
        } catch (IOException ex) {
            throw new UncheckedIOException("Cannot read the secret " + file, ex);
        }
    }

    private static String orDefault(String value, String fallback) {
        return value == null || value.isBlank() ? fallback : value;
    }
}
