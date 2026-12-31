# La imagen del vigilante (DEVKIT-564): la usa el job de Cloud Run, que corre
# `bash /opt/vigilante/pasada.sh`, también la orden por defecto.
# Se construye y se prueba con `bash infra/gcp/vigilante/humo.sh` (necesita
# Docker; lo corre CI). El contexto de construcción es este directorio.
#
# La base es la imagen oficial de gcloud (Debian slim: trae bash, curl y git).
# Google borra del registro las etiquetas con más de un año: súbela antes.
ARG GCLOUD_VERSION=596.0.2

# Cloud Run solo corre linux/amd64, se construya donde se construya.
FROM --platform=linux/amd64 gcr.io/google.com/cloudsdktool/google-cloud-cli:${GCLOUD_VERSION}-slim

ARG GH_VERSION=2.100.0
ARG GH_SHA256=e4d4bb4498e8d007abe545b6568926793ace1b6447da598294a610018cb164be

# Lo que la base no trae: jq, y ps y flock para los scripts que la pasada corre
# desde su clon.
RUN apt-get update -qq \
 && apt-get install -qq -y --no-install-recommends jq procps util-linux \
 && rm -rf /var/lib/apt/lists/*

RUN curl -fsSLo /tmp/gh.tar.gz "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_amd64.tar.gz" \
 && echo "${GH_SHA256}  /tmp/gh.tar.gz" | sha256sum -c - \
 && tar -xzf /tmp/gh.tar.gz -C /tmp \
 && install -m 0755 "/tmp/gh_${GH_VERSION}_linux_amd64/bin/gh" /usr/local/bin/gh \
 && rm -rf /tmp/gh*

COPY pasada.sh /opt/vigilante/

ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

USER cloudsdk

CMD ["bash", "/opt/vigilante/pasada.sh"]
