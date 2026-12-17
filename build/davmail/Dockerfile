# Adapted from mguessan/davmail src/docker/Dockerfile (vendored).
# Local change: fetch the upstream source tag in the builder stage so this
# repo's build context stays self-contained, use the vendored entrypoint, and
# fully-qualify the base image for podman short-name resolution.

ARG DAVMAIL_VERSION=7.2.0

FROM docker.io/library/debian:12 AS base
RUN apt-get update


# First we build the jar file
FROM base AS builder
ARG DAVMAIL_VERSION
WORKDIR /davmail

RUN apt-get install -y ant git git-svn libopenjfx-java
RUN git clone --depth 1 --branch "${DAVMAIL_VERSION}" \
    https://github.com/mguessan/davmail.git /davmail \
 && rm -rf /davmail/.git
ENV ANT_OPTS="--module-path /usr/share/java/javafx-base.jar:/usr/share/java/javafx-controls.jar:/usr/share/java/javafx-fxml.jar:/usr/share/java/javafx-graphics.jar:/usr/share/java/javafx-media.jar:/usr/share/java/javafx-swing.jar:/usr/share/java/javafx-web.jar --add-modules=javafx.base,javafx.controls,javafx.fxml,javafx.graphics,javafx.media,javafx.swing,javafx.web"
RUN ant -Dfile.encoding=UTF-8 jar


# Then we run the jar file
FROM base AS runner
WORKDIR /davmail

RUN apt-get install -y openjdk-17-jre libcommons-codec-java libcommons-logging-java libhtmlcleaner-java libhttpclient-java libjackrabbit-java libjcifs-java libjettison-java libjna-java liblog4j1.2-java libmail-java libopenjfx-java libslf4j-java libstax2-api-java libwoodstox-java && rm -rf /var/lib/apt/lists/*

# Copy jar file
COPY --from=builder /davmail/dist/davmail.jar /davmail/davmail.jar

# Copy template davmail.properties and set tokenFilePath
COPY --from=builder /davmail/src/etc/davmail.properties /etc/davmail.properties
RUN sed -i 's/#davmail.oauth.tokenFilePath=/davmail.oauth.tokenFilePath=\/config\/.env.oauth/' /etc/davmail.properties


VOLUME [ "/config" ]
EXPOSE 1110 1025 1143 1080 1389

COPY --chmod=0755 entrypoint.sh /davmail/entrypoint.sh
ENTRYPOINT [ "/davmail/entrypoint.sh" ]
