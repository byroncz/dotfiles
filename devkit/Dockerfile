# syntax=docker/dockerfile:1.7
# ---------------------------------------------------------------------------
#  devkit: imagen de trabajo.
#
#  Principios (entrada de Documentación "Arquitectura del devkit", Notion):
#    - Base sin lenguaje: ni Python ni uv. Un proyecto que los necesite los
#      declara en `apt` o los instala en su propio arranque (DEVKIT-447).
#    - Todo binario se elige por arquitectura (arm64 en Apple Silicon, amd64
#      en el resto). Las versiones van fijadas en ARG y se suben a propósito.
#    - Usuario sin sudo. Lo que el contenedor necesita viene de esta imagen.
#    - Nada de secretos aquí. Entran al arrancar (entrypoint.sh).
# ---------------------------------------------------------------------------
ARG BASE_IMAGE=debian:trixie-slim

FROM ${BASE_IMAGE}

ARG GH_VERSION=2.100.0
ARG BWS_VERSION=2.1.0
ARG STARSHIP_VERSION=1.24.2
ARG USERNAME=dev
ARG USER_UID=1000
ARG USER_GID=1000
ARG EXTRA_APT=""

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TERM=xterm-256color

# --- Paquetes de sistema ---------------------------------------------------
# ncurses-base trae la base terminfo (evita el fallo de borrado en el REPL de
# un intérprete que el proyecto instale). ripgrep y fd-find van en la lista de permisos de
# los agentes. tzdata trae la base de zonas horarias que usa TZ (DEVKIT-64,
# la zona del Mac que pasa compose.yaml); sin ella, TZ con una zona con
# nombre (no un offset fijo) no cambia nada y el contenedor se queda en UTC.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git gnupg unzip zip jq less procps \
      ncurses-base ncurses-term zsh ripgrep fd-find openssh-client socat \
      tzdata \
      ${EXTRA_APT} \
 && ln -s /usr/bin/fdfind /usr/local/bin/fd \
 && rm -rf /var/lib/apt/lists/*

# --- Binarios por arquitectura --------------------------------------------
# uname -m devuelve x86_64 o aarch64. Cada proyecto nombra sus assets a su
# manera; el case traduce.
RUN set -eux; \
    arch="$(uname -m)"; \
    case "$arch" in \
      x86_64)  gh_arch=amd64; triple=x86_64-unknown-linux-gnu; st_triple=x86_64-unknown-linux-musl ;; \
      aarch64) gh_arch=arm64; triple=aarch64-unknown-linux-gnu; st_triple=aarch64-unknown-linux-musl ;; \
      *) echo "arquitectura no soportada: $arch" >&2; exit 1 ;; \
    esac; \
    tmp="$(mktemp -d)"; cd "$tmp"; \
    \
    # GitHub CLI
    curl -fsSLo gh.tar.gz "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${gh_arch}.tar.gz"; \
    tar -xzf gh.tar.gz; install -m 0755 "gh_${GH_VERSION}_linux_${gh_arch}/bin/gh" /usr/local/bin/gh; \
    \
    # Bitwarden Secrets Manager CLI
    curl -fsSLo bws.zip "https://github.com/bitwarden/sdk-sm/releases/download/bws-v${BWS_VERSION}/bws-${triple}-${BWS_VERSION}.zip"; \
    unzip -q bws.zip; install -m 0755 bws /usr/local/bin/bws; \
    \
    # starship
    curl -fsSLo starship.tar.gz "https://github.com/starship/starship/releases/download/v${STARSHIP_VERSION}/starship-${st_triple}.tar.gz"; \
    tar -xzf starship.tar.gz; install -m 0755 starship /usr/local/bin/starship; \
    \
    cd /; rm -rf "$tmp"; \
    gh --version | head -1; \
    bws --version; starship --version | head -1

# --- Plugins de zsh (en la imagen, no en el home) --------------------------
RUN git clone --depth 1 https://github.com/zsh-users/zsh-autosuggestions /opt/zsh/zsh-autosuggestions \
 && git clone --depth 1 https://github.com/zsh-users/zsh-syntax-highlighting /opt/zsh/zsh-syntax-highlighting

# --- Usuario sin sudo -------------------------------------------------------
RUN groupadd --gid "$USER_GID" "$USERNAME" \
 && useradd --uid "$USER_UID" --gid "$USER_GID" -m --shell /usr/bin/zsh "$USERNAME"

# Usuario que corre `.devkit/setup.sh` (DEVKIT-452), sin acceso a los secretos
# de `dev`. Comparte su grupo para poder escribir en el workspace. El cambio de
# usuario lo hace una copia de setpriv con el setuid de `devsetup`, no de root:
# desde `dev` solo sirve para pasar a ese usuario. Su HOME es legible para
# `dev`, que usa lo que setup.sh instale ahí.
RUN useradd --system --gid "$USER_GID" -m --home-dir /home/devsetup --shell /usr/sbin/nologin devsetup \
 && chmod 755 /home/devsetup \
 && cp /usr/bin/setpriv /usr/local/bin/devkit-setpriv \
 && chown devsetup /usr/local/bin/devkit-setpriv \
 && chmod 4755 /usr/local/bin/devkit-setpriv

# Puntos de montaje pre-creados con el owner correcto. Docker los crearía
# como root si no existieran en la imagen.
RUN mkdir -p "/home/$USERNAME/.claude" /commandhistory /workspace /opt/devkit /run/devkit \
 && touch /commandhistory/.zsh_history \
 && chown -R "$USER_UID:$USER_GID" "/home/$USERNAME" /commandhistory /workspace /opt/devkit /run/devkit \
 && chmod 700 "/home/$USERNAME/.claude" /run/devkit

USER $USERNAME
ENV HOME="/home/${USERNAME}" \
    PATH="/home/${USERNAME}/.local/bin:${PATH}:/home/devsetup/.local/bin" \
    CLAUDE_CONFIG_DIR="/home/${USERNAME}/.claude" \
    DISABLE_AUTOUPDATER=1 \
    HISTFILE=/commandhistory/.zsh_history
WORKDIR /workspace

# --- Claude Code CLI (binario nativo, sin Node) ---------------------------
# El instalador deja un .claude.json de fábrica y un volumen nuevo lo copiaría.
# Se borra (DEVKIT-479): el arranque restaura el respaldo solo de lo que falta.
RUN curl -fsSL https://claude.ai/install.sh | bash \
 && claude --version \
 && rm -f "$CLAUDE_CONFIG_DIR/.claude.json"

# --- Configuración de shell ------------------------------------------------
COPY --chown=${USER_UID}:${USER_GID} zsh/zshrc      /home/${USERNAME}/.zshrc
COPY --chown=${USER_UID}:${USER_GID} zsh/starship.toml /home/${USERNAME}/.config/starship.toml
COPY --chown=${USER_UID}:${USER_GID} entrypoint.sh /opt/devkit/entrypoint.sh
COPY --chown=${USER_UID}:${USER_GID} scripts/      /opt/devkit/scripts/

# Copia de referencia de lo que solo entra por imagen. `entrypoint.sh` la
# compara en modo dev con el devkit/ del workspace para avisar cuándo hace
# falta un `devkit recreate` (DEVKIT-30): a diferencia de entrypoint.sh y
# scripts/, que el arranque lee del workspace, estos archivos se congelan en la
# imagen. Son los mismos del contexto de build y de los COPY de arriba, no otra
# fuente. Va al final para no invalidar las capas anteriores.
COPY --chown=${USER_UID}:${USER_GID} Dockerfile /opt/devkit/image/Dockerfile
COPY --chown=${USER_UID}:${USER_GID} zsh/       /opt/devkit/image/zsh/
COPY --chown=${USER_UID}:${USER_GID} proxy/     /opt/devkit/image/proxy/

ENTRYPOINT ["/opt/devkit/entrypoint.sh"]
CMD ["sleep", "infinity"]
