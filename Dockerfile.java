ARG BASE_IMAGE
FROM ${BASE_IMAGE}

ARG JAVA_VERSION
USER root
COPY adoptium.gpg /etc/apt/keyrings/adoptium.gpg
COPY install-java-cas.sh /usr/local/lib/odfin/install-java-cas.sh
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN set -eux; \
    export DEBIAN_FRONTEND=noninteractive; \
    . /etc/os-release; \
    echo "deb [signed-by=/etc/apt/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb ${VERSION_CODENAME} main" > /etc/apt/sources.list.d/adoptium.list; \
    apt-get -o APT::Update::Error-Mode=any update; \
    apt-get install -y --no-install-recommends "temurin-${JAVA_VERSION}-jdk"; \
    set -- /usr/lib/jvm/temurin-"${JAVA_VERSION}"-jdk-*; \
    test "$#" -eq 1; \
    test -x "$1/bin/java"; \
    mkdir -p /opt/java; \
    ln -s "$1" /opt/java/openjdk; \
    bash /usr/local/lib/odfin/install-java-cas.sh /opt/java/openjdk /usr/local/share/ca-certificates/odfin; \
    rm /usr/local/lib/odfin/install-java-cas.sh; \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb
ENV JAVA_HOME=/opt/java/openjdk
ENV PATH="/opt/java/openjdk/bin:${PATH}"
USER 10001:10001
WORKDIR /app
CMD ["java", "-version"]
