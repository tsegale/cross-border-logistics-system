# syntax=docker/dockerfile:1
# ---- build ----
# Maven as the wrapper pins it (.mvn/wrapper/maven-wrapper.properties; change both together). The image carries
# Maven, so a build never downloads it: the wrapper's one unretried fetch from Maven Central kept failing CI.
FROM maven:3.10.2-eclipse-temurin-21@sha256:cb4a3b073836d89b4d9d5589abac7d3d4bf1fc68fb748a8aae5c5b31ae877f9c AS build
WORKDIR /src
# Maven Central answers a burst of parallel CI builds with 429s: retry them 3 s apart (the fallback repository below
# covers what still fails). Both property prefixes: Resolver 1.9 reads aether.connector.*, 2.x aether.transport.*.
ENV RETRY_RESOLVER_1="-Daether.connector.http.retryHandler.count=3 -Daether.connector.http.retryHandler.interval=3000"
ENV MAVEN_ARGS="$RETRY_RESOLVER_1 -Daether.transport.http.retryHandler.count=3 -Daether.transport.http.retryHandler.interval=3000"
# And a stalled download gives up and is retried instead of waiting out the resolver's 30-minute request timeout,
# which held two CI jobs to their limits (2026-12-03, 2026-12-04).
ENV MAVEN_ARGS="$MAVEN_ARGS -Daether.connector.connectTimeout=10000 -Daether.connector.requestTimeout=60000 -Daether.transport.http.connectTimeout=10000 -Daether.transport.http.requestTimeout=60000"
# Maven Central's CDN has answered 404 for artifacts it holds (spring-boot-starter-parent 4.1.2, several CI runs), and
# a 404 is never retried. Google's mirror of Maven Central is a second repository, asked for what Central does not
# return; Central stays first. A checksum mismatch fails the build on both (Maven's default only warns).
COPY <<'SETTINGS' /usr/share/maven/conf/settings.xml
<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0">
  <profiles>
    <profile>
      <id>central-fallback</id>
      <repositories>
        <repository>
          <id>central</id>
          <url>https://repo.maven.apache.org/maven2</url>
          <releases><enabled>true</enabled><checksumPolicy>fail</checksumPolicy></releases>
          <snapshots><enabled>false</enabled></snapshots>
        </repository>
        <repository>
          <id>google-maven-central</id>
          <url>https://maven-central.storage-download.googleapis.com/maven2/</url>
          <releases><enabled>true</enabled><checksumPolicy>fail</checksumPolicy></releases>
          <snapshots><enabled>false</enabled></snapshots>
        </repository>
      </repositories>
      <pluginRepositories>
        <pluginRepository>
          <id>central</id>
          <url>https://repo.maven.apache.org/maven2</url>
          <releases><enabled>true</enabled><checksumPolicy>fail</checksumPolicy></releases>
          <snapshots><enabled>false</enabled></snapshots>
        </pluginRepository>
        <pluginRepository>
          <id>google-maven-central</id>
          <url>https://maven-central.storage-download.googleapis.com/maven2/</url>
          <releases><enabled>true</enabled><checksumPolicy>fail</checksumPolicy></releases>
          <snapshots><enabled>false</enabled></snapshots>
        </pluginRepository>
      </pluginRepositories>
    </profile>
  </profiles>
  <activeProfiles>
    <activeProfile>central-fallback</activeProfile>
  </activeProfiles>
</settings>
SETTINGS
# The mirror under Central's own id, so what either one served counts as Central's in the local repository.
COPY <<'MIRROR' /usr/share/maven/conf/mirror.xml
<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0">
  <mirrors>
    <mirror>
      <id>central</id>
      <mirrorOf>central</mirrorOf>
      <url>https://maven-central.storage-download.googleapis.com/maven2/</url>
    </mirror>
  </mirrors>
</settings>
MIRROR
COPY pom.xml .
# One Maven cache per service: compose builds them in parallel, and parallel writers to one cache can collide.
# Normally under a minute, but on some CI runners it stalled for as long as it was let (2026-12-09), the next attempt
# from Maven Central too. So each attempt has 5 minutes, then prints the JVM's threads (SIGQUIT) and is killed; what it
# downloaded stays in the cache, and the next attempts ask Google's mirror in Central's place.
RUN --mount=type=cache,id=m2-notification-service,target=/root/.m2 \
    settings=""; \
    for attempt in 1 2 3 4; do \
      timeout -s QUIT -k 5 300 mvn -B -q $settings dependency:go-offline && exit 0; \
      echo "dependency:go-offline: attempt $attempt failed or took over 5 minutes"; \
      settings="-s /usr/share/maven/conf/mirror.xml"; \
    done; \
    exit 1
COPY src ./src
RUN --mount=type=cache,id=m2-notification-service,target=/root/.m2 mvn -B -q package -DskipTests \
 && java -Djarmode=tools -jar target/*.jar extract --layers --launcher --destination target/extracted

# ---- runtime ----
FROM eclipse-temurin:21-jre-alpine@sha256:5d7689f47d670aca766b9503a70bccc2d73b4eb9221ae8f714ae958313c4ce70
# A fixed uid and gid (10001): the certificate agent gives this group its key (ADR 0039).
RUN addgroup -S -g 10001 app && adduser -S -u 10001 -G app app
# curl for the healthcheck: HTTPS verified against the internal CA, with a client certificate where the port
# asks for one (ADR 0039). BusyBox wget checks no certificate.
RUN apk add --no-cache curl
WORKDIR /app
# Layered jar: dependencies change rarely, so they get their own cached image layers.
COPY --from=build /src/target/extracted/dependencies/ ./
COPY --from=build /src/target/extracted/spring-boot-loader/ ./
COPY --from=build /src/target/extracted/snapshot-dependencies/ ./
COPY --from=build /src/target/extracted/application/ ./
USER app
EXPOSE 8083
# JVM sizing comes from the container's memory limit and is set in docker-compose.yml (ADR 0029); JAVA_OPTS replaces
# this default as a whole. exec: the JVM is PID 1 and gets compose's SIGTERM for a graceful shutdown. Arguments pass
# through: `migrate` runs the migrations and exits (ADR 0048).
ENV JAVA_OPTS="-XX:MaxRAMPercentage=75 -XX:+ExitOnOutOfMemoryError"
ENTRYPOINT ["sh", "-c", "exec java $JAVA_OPTS org.springframework.boot.loader.launch.JarLauncher \"$@\"", "java"]
