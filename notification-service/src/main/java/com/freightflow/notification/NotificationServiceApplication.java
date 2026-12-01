package com.freightflow.notification;

import com.freightflow.notification.migration.DatabaseMigration;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;

@SpringBootApplication
public class NotificationServiceApplication {

    /** {@code migrate} runs the migrations as the owner and exits (ADR 0048); anything else starts the service. */
    public static void main(String[] args) {
        if (args.length > 0 && "migrate".equals(args[0])) {
            DatabaseMigration.main(args);
            return;
        }
        SpringApplication.run(NotificationServiceApplication.class, args);
    }
}
