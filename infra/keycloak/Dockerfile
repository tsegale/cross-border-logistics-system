# Keycloak built for this deployment, the way its container guide recommends: the build step runs here, so the server
# starts with --optimized and skips it at every start. https://www.keycloak.org/server/containers
# Organizations are a supported feature in Keycloak 26 and are switched on per realm (organizationsEnabled), not here.
FROM quay.io/keycloak/keycloak:26.8.2@sha256:7e66a96e4739239070aeaf72e4c5decf0f7f682cfc725b9f7ea2b336eaba38b3 AS builder
ENV KC_DB=postgres
ENV KC_HEALTH_ENABLED=true
ENV KC_METRICS_ENABLED=true
RUN ["/opt/keycloak/bin/kc.sh", "build"]

# The healthcheck's HTTPS client (HealthCheck.java): the image's JRE has no compiler, so it is compiled here, for the
# image's Java 21, and only the class file is copied.
FROM maven:3.10.2-eclipse-temurin-21@sha256:cb4a3b073836d89b4d9d5589abac7d3d4bf1fc68fb748a8aae5c5b31ae877f9c AS healthcheck
COPY HealthCheck.java /src/
RUN ["javac", "--release", "21", "-d", "/out", "/src/HealthCheck.java"]

FROM quay.io/keycloak/keycloak:26.8.2@sha256:7e66a96e4739239070aeaf72e4c5decf0f7f682cfc725b9f7ea2b336eaba38b3
COPY --from=builder /opt/keycloak/ /opt/keycloak/
# The build options again at run time: any kc.sh run without them (the Keycloak Operator's realm import Job) would see
# a changed configuration and rebuild into /opt/keycloak/lib, which the read-only root forbids.
ENV KC_DB=postgres KC_HEALTH_ENABLED=true KC_METRICS_ENABLED=true
COPY --from=healthcheck /out/HealthCheck.class /opt/freightflow/
ENTRYPOINT ["/opt/keycloak/bin/kc.sh"]
