package com.freightflow.banking.support;

import com.freightflow.banking.migration.DatabaseMigration;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.testcontainers.containers.Container;
import org.testcontainers.images.builder.Transferable;
import org.testcontainers.postgresql.PostgreSQLContainer;
import org.testcontainers.utility.DockerImageName;
import org.testcontainers.utility.MountableFile;

import java.io.IOException;
import java.time.Duration;

/**
 * PostgreSQL 17 container started once per JVM and shared across every integration test class
 * (and cached Spring contexts) via {@code @ImportTestcontainers}.
 */
public final class SharedContainers {

    private static final Duration STARTUP_TIMEOUT = Duration.ofMinutes(2);

    /** The owner: owns the schema and migrates it, never a superuser (ADR 0048). */
    public static final String OWNER = "banking";
    public static final String OWNER_PASSWORD = "banking-owner-test-password";
    private static final String OWNER_PASSWORD_FILE = "/run/secrets/banking_db_password";
    private static final String ROLES_SCRIPT = "/etc/freightflow/postgres/roles.sh";

    /**
     * Compose's roles (ADR 0048): the superuser postgres, and an owner that is not one, set up by the database image's
     * own infra/postgres/roles.sh; the schema migrated by the image's migrate mode, {@link DatabaseMigration}.
     */
    public static final PostgreSQLContainer POSTGRES = new PostgreSQLContainer(
            DockerImageName.parse("postgres:17-alpine"))
            .withDatabaseName("banking")
            .withUsername("postgres")
            .withEnv("FREIGHTFLOW_DB_OWNER", OWNER)
            .withEnv("FREIGHTFLOW_DB_OWNER_PASSWORD_FILE", OWNER_PASSWORD_FILE)
            .withEnv("FREIGHTFLOW_DB_OWNER_MANAGES_ROLES", "true")
            .withCopyToContainer(Transferable.of(OWNER_PASSWORD), OWNER_PASSWORD_FILE)
            .withCopyFileToContainer(MountableFile.forHostPath("../infra/postgres/roles.sh"), ROLES_SCRIPT)
            // Several cached Spring contexts (one per posting mode, ADR 0010) each keep a pool open.
            .withCommand("postgres", "-c", "max_connections=400")
            .withStartupTimeout(STARTUP_TIMEOUT);

    /** The broker as compose runs it, SCRAM and ACLs included (ADR 0022); banking logs in as its own user. */
    public static final KafkaBroker KAFKA = new KafkaBroker();

    static {
        POSTGRES.start();
        setUpRoles(POSTGRES);
        migrate(POSTGRES.getJdbcUrl());
        KAFKA.start();
    }

    /** Runs infra/postgres/roles.sh in the container, as the database image's start.sh does (ADR 0048). */
    public static void setUpRoles(org.testcontainers.containers.GenericContainer<?> container) {
        try {
            Container.ExecResult result = container.execInContainer("sh", ROLES_SCRIPT);
            if (result.getExitCode() != 0) {
                throw new IllegalStateException("roles.sh failed: " + result.getStdout() + result.getStderr());
            }
        } catch (IOException ex) {
            throw new IllegalStateException("Could not run roles.sh", ex);
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException("Interrupted running roles.sh", ex);
        }
    }

    /** Migrates a database of this container as the owner, as the migrate container does. */
    public static void migrate(String jdbcUrl) {
        DatabaseMigration.migrate(new DatabaseMigration.Settings(jdbcUrl, OWNER, OWNER_PASSWORD, APP_PASSWORD, ""));
    }

    @DynamicPropertySource
    static void kafka(DynamicPropertyRegistry registry) {
        database(registry);
        registry.add("spring.kafka.bootstrap-servers", KAFKA::bootstrapServers);
        // Every internal TLS peer (the broker, KafkaBroker) is verified against this JVM's test CA.
        registry.add("spring.ssl.bundle.pem.internal.truststore.certificate", TestCertificates::caPem);
        // This service's identity from the test CA: its bundle holds a certificate wherever it runs (ADR 0040).
        registry.add("spring.ssl.bundle.pem.internal.keystore.certificate",
                () -> TestCertificates.of("banking-service").certificatePem());
        registry.add("spring.ssl.bundle.pem.internal.keystore.private-key",
                () -> TestCertificates.of("banking-service").privateKeyPem());
        // Boot reloads only files; these are PEM content.
        registry.add("spring.ssl.bundle.pem.internal.reload-on-update", () -> "false");
        registry.add("KAFKA_USERNAME", () -> "banking");
        registry.add("freightflow.kafka.password", () -> KAFKA.password("banking"));
    }

    /** The runtime role's password in the tests. */
    public static final String APP_PASSWORD = "banking-app-test-password";

    /**
     * The service connects as its runtime role, banking_app, as in compose (ADR 0041), on a schema the static
     * initialiser migrated as the owner (ADR 0048): a grant the code needs and the migration forgot fails a
     * test, not production. Not a service connection, which would log the service in as the container's
     * superuser.
     */
    public static void database(DynamicPropertyRegistry registry) {
        registry.add("spring.datasource.url", POSTGRES::getJdbcUrl);
        registry.add("spring.datasource.username", () -> "banking_app");
        registry.add("spring.datasource.password", () -> APP_PASSWORD);
    }

    /** The owner's connection, for what the runtime role may not do: a test's setup, or a check of a trigger. */
    public static org.springframework.jdbc.core.JdbcTemplate owner() {
        return new org.springframework.jdbc.core.JdbcTemplate(new org.springframework.jdbc.datasource.DriverManagerDataSource(
                POSTGRES.getJdbcUrl(), OWNER, OWNER_PASSWORD));
    }

    private SharedContainers() {
    }
}
