package com.freightflow.notification.notify;

import com.freightflow.notification.support.TestCertificates;
import java.io.IOException;
import java.util.Properties;
import org.junit.jupiter.api.Test;
import org.springframework.boot.autoconfigure.AutoConfigurations;
import org.springframework.boot.autoconfigure.ssl.SslAutoConfiguration;
import org.springframework.boot.env.YamlPropertySourceLoader;
import org.springframework.boot.mail.autoconfigure.MailSenderAutoConfiguration;
import org.springframework.boot.test.context.runner.ApplicationContextRunner;
import org.springframework.core.io.ClassPathResource;
import org.springframework.mail.javamail.JavaMailSenderImpl;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Whom the SMTP connection trusts, from application.yml as packaged (ADR 0040, ADR 0060): the internal root by default
 * (Mailpit on compose and kind), the JVM's public roots when SMTP_SSL_BUNDLE is blank (Amazon SES on AWS). Either way
 * STARTTLS is required and the server's name is checked, so the login never goes out in clear or to the wrong host.
 */
class MailTrustTest {

    private final ApplicationContextRunner runner = new ApplicationContextRunner()
            .withInitializer(context -> {
                try {
                    new YamlPropertySourceLoader().load("application", new ClassPathResource("application.yml"))
                            .forEach(context.getEnvironment().getPropertySources()::addLast);
                } catch (IOException ex) {
                    throw new IllegalStateException(ex);
                }
            })
            .withConfiguration(AutoConfigurations.of(SslAutoConfiguration.class, MailSenderAutoConfiguration.class))
            .withPropertyValues(
                    "SMTP_STARTTLS=true",
                    "spring.ssl.bundle.pem.internal.reload-on-update=false",
                    "spring.ssl.bundle.pem.internal.truststore.certificate=" + TestCertificates.caPem(),
                    "spring.ssl.bundle.pem.internal.keystore.certificate="
                            + TestCertificates.of("notification-service").certificatePem(),
                    "spring.ssl.bundle.pem.internal.keystore.private-key="
                            + TestCertificates.of("notification-service").privateKeyPem());

    @Test
    void byDefaultTheServerIsVerifiedAgainstTheInternalRoot() {
        runner.run(context -> {
            Properties mail = context.getBean(JavaMailSenderImpl.class).getJavaMailProperties();
            assertThat(mail.get("mail.smtp.ssl.socketFactory")).isNotNull();
            assertStartTlsRequiredAndNameChecked(mail);
        });
    }

    @Test
    void aBlankBundleLeavesTheJvmsPublicRootsAndStillRequiresStartTls() {
        runner.withPropertyValues("SMTP_SSL_BUNDLE=").run(context -> {
            Properties mail = context.getBean(JavaMailSenderImpl.class).getJavaMailProperties();
            assertThat(mail.get("mail.smtp.ssl.socketFactory")).isNull();
            assertStartTlsRequiredAndNameChecked(mail);
        });
    }

    private static void assertStartTlsRequiredAndNameChecked(Properties mail) {
        assertThat(mail.getProperty("mail.smtp.starttls.enable")).isEqualTo("true");
        assertThat(mail.getProperty("mail.smtp.starttls.required")).isEqualTo("true");
        assertThat(mail.getProperty("mail.smtp.ssl.checkserveridentity")).isEqualTo("true");
        assertThat(mail.getProperty("mail.smtp.auth")).isEqualTo("true");
    }
}
