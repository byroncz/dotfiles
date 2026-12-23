#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  devkit: arranque del contenedor. Idempotente: se puede ejecutar mil veces.
#
#  Fases, en este orden y por esta razón:
#    1. Secretos       -> todo lo demás los necesita.
#    2. Identidad git  -> antes de clonar.
#    3. Template       -> las skills y AGENTS.md salen de aquí.
#    4. Workspace      -> clonar el proyecto si no existe.
#       Credenciales   -> restaurar desde GCS las de Claude que falten
#                         (DEVKIT-479), antes de que Claude arranque.
#       Arranque       -> `.devkit/setup.sh` del proyecto, si existe (DEVKIT-451).
#                         Bajo timeout; un fallo avisa y el arranque sigue.
#    5. Template       -> avisa si el repo pide otra versión que la de la imagen.
#    6. Sandbox        -> restaurar desde Dropbox ANTES de sincronizar hacia
#                         Dropbox. Un sync desde un directorio vacío borraría
#                         el respaldo. El marcador .restored lo impide.
#    7. Claude         -> settings y plugins por proyecto. El editor VS Code
#                         está apagado (DEVKIT-461).
#    8. Bucles         -> sync del sandbox y vigilancia de PRs mergeados.
#
#  Variables (vienen de devkit.env vía compose):
#    DEVKIT_PROJECT        nombre corto del proyecto (ej. devkit)
#    DEVKIT_REPO           URL del repo del proyecto (https://github.com/...)
#    DEVKIT_REPO_REF       rama a clonar (opcional; por defecto la principal)
#    DEVKIT_VERSION        etiqueta de imagen que trajo compose (ej. 0.1.0).
#                          "dev" = usar el workspace como template (solo para
#                          DEVKIT). El repo declara su propio destino en
#                          .devkit/devkit.toml (clave `template`); si difieren, se
#                          avisa para correr `devkit update`.
#    GIT_USER_NAME / GIT_USER_EMAIL
#    DEVKIT_SANDBOX_REMOTE ruta en Dropbox (ej. dropbox:devkit/sandbox.local)
#
#  .devkit/devkit.toml (en el repo del proyecto, no en devkit.env): declara
#  `template`, `project` (código de Notion), y opcionalmente `apt`,
#  `domains`, `extensions` (extensiones del editor, id de Open VSX con
#  @versión opcional, ej. `extensions = ["GitHub.vscode-github-actions"]`; se
#  suman a las del template) y `reviewer` (usuario de GitHub que aprueba los
#  PRs; lo lee la skill pr-review). Es la única fuente de esos valores; ver la
#  entrada de Documentación "Arquitectura del devkit" (Notion), sección 5.2.
# ---------------------------------------------------------------------------
set -euo pipefail

log()  { printf '\033[1;34m[devkit]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[devkit] aviso:\033[0m %s\n' "$*" >&2; }

RUN_DIR=/run/devkit
ENV_FILE="$RUN_DIR/env"
TEMPLATE_DIR=/opt/devkit/template
TEMPLATE_REPO="${DEVKIT_TEMPLATE_REPO:-https://github.com/byroncz/dotfiles.git}"
WS=/workspace
mkdir -p "$RUN_DIR"; chmod 700 "$RUN_DIR"
: > "$ENV_FILE"; chmod 600 "$ENV_FILE"

# --- 1. Secretos -------------------------------------------------------------
# El secreto cero llega como archivo (secrets: de compose). Sin él, el
# contenedor arranca en "modo sin secretos": sirve para probar la imagen.
if [ -s /run/secrets/bws_token ]; then
  export BWS_ACCESS_TOKEN
  BWS_ACCESS_TOKEN="$(tr -d '[:space:]' < /run/secrets/bws_token)"
  log "leyendo secretos de Bitwarden"
  if secrets_json="$(bws secret list -o json 2>"$RUN_DIR/bws.err")"; then
    # Cada secreto se guarda como archivo $RUN_DIR/<clave> (600). Los que son
    # variables de entorno se exportan además en $ENV_FILE.
    printf '%s' "$secrets_json" | jq -r '.[] | "\(.key)\t\(.value|@base64)"' \
    | while IFS=$'\t' read -r key b64; do
        printf '%s' "$b64" | base64 -d > "$RUN_DIR/$key"; chmod 600 "$RUN_DIR/$key"
      done
    for pair in "claude_oauth_token:CLAUDE_CODE_OAUTH_TOKEN" "github_token:GH_TOKEN"; do
      key="${pair%%:*}"; var="${pair##*:}"
      # Tokens de una línea: se eliminan espacios y saltos pegados por error.
      [ -r "$RUN_DIR/$key" ] && printf 'export %s=%q\n' "$var" "$(tr -d '[:space:]' < "$RUN_DIR/$key")" >> "$ENV_FILE"
    done
    # notion_token (DEVKIT-55): conexión interna de Notion, tipo Access Token,
    # con acceso a la página "Ingeniería". Lo usan task-close.sh, task-block.sh
    # y notion.sh. Se queda como archivo 600 y no se exporta: una variable de
    # entorno la heredan todos los procesos, incluidos los `claude -p`, y se
    # lee en /proc/<pid>/environ (regla de DEVKIT-51). Solo se avisa si falta;
    # su contenido nunca se imprime.
    if [ -s "$RUN_DIR/notion_token" ]; then
      log "token de Notion disponible para los scripts de cierre y bloqueo"
    else
      warn "falta el secreto notion_token en Bitwarden: task-close.sh y task-block.sh no podrán escribir en Notion"
    fi
    # rclone.conf viaja en base64 en una sola línea (ver scripts/dropbox-setup.sh).
    if [ -r "$RUN_DIR/rclone_conf_b64" ]; then
      mkdir -p "$HOME/.config/rclone"
      tr -d '[:space:]' < "$RUN_DIR/rclone_conf_b64" | base64 -d > "$HOME/.config/rclone/rclone.conf"
      chmod 600 "$HOME/.config/rclone/rclone.conf"
    fi
  else
    warn "bws falló: $(cat "$RUN_DIR/bws.err")"
  fi
else
  warn "token de Bitwarden ausente o vacío: modo sin secretos"
fi
# shellcheck disable=SC1090
. "$ENV_FILE"

# --- 2. Identidad git ----------------------------------------------------------
git config --global user.name  "${GIT_USER_NAME:-devkit}"
git config --global user.email "${GIT_USER_EMAIL:-devkit@localhost}"
git config --global init.defaultBranch main
git config --global pull.rebase false
git config --global core.excludesFile "$HOME/.config/git/ignore"
mkdir -p "$HOME/.config/git"
printf '%s\n' '*.local' '*.local.*' '.DS_Store' '.env' '.env.*' '!.env.example' '.ipynb_checkpoints/' '__pycache__/' '.venv/' '.claude/' '.devkit/costos.log' '.devkit/pr-body.md' '.devkit/review-*.md' > "$HOME/.config/git/ignore"
if [ -n "${GH_TOKEN:-}" ]; then
  gh auth setup-git >/dev/null 2>&1 && log "gh autenticado como $(gh api user -q .login 2>/dev/null || echo '?')"
  # X-OAuth-Scopes solo la manda un token clásico; un fine-grained la manda
  # vacía y ahí no hay forma de saber los permisos sin llamar a la API de
  # permisos del token (DEVKIT-180).
  scopes_linea=$(gh api -i user 2>/dev/null | grep -i '^X-OAuth-Scopes:' || true)
  scopes="$(printf '%s' "${scopes_linea#*:}" | tr -d '\r' | sed 's/^ *//')"
  if [ -n "$scopes" ] && ! printf '%s' "$scopes" | grep -qw workflow; then
    warn "el token de GitHub no tiene el scope workflow: los PRs que toquen .github/workflows/ fallarán al push"
  fi
fi

# --- 3. Template ---------------------------------------------------------------
if [ "${DEVKIT_VERSION:-dev}" = "dev" ]; then
  # El proyecto DEVKIT: el workspace es el propio template.
  ln -sfn "$WS/devkit" "$TEMPLATE_DIR"
  log "template en modo dev -> $WS/devkit"
elif [ ! -d "$TEMPLATE_DIR/.git" ]; then
  log "clonando template v${DEVKIT_VERSION}"
  rm -rf "$TEMPLATE_DIR.tmp"
  git clone --quiet --depth 1 --branch "v${DEVKIT_VERSION}" "$TEMPLATE_REPO" "$TEMPLATE_DIR.tmp"
  rm -rf "$TEMPLATE_DIR"; mv "$TEMPLATE_DIR.tmp/devkit" "$TEMPLATE_DIR"; rm -rf "$TEMPLATE_DIR.tmp"
fi

# --- 4. Workspace --------------------------------------------------------------
if [ ! -d "$WS/.git" ]; then
  if [ -n "${DEVKIT_REPO:-}" ]; then
    log "clonando $DEVKIT_REPO${DEVKIT_REPO_REF:+ (rama $DEVKIT_REPO_REF)}"
    # Se clona en un temporal del usuario y se copia: /workspace puede no
    # estar vacío (sandbox.local) y git rehúsa clonar sobre un directorio con
    # contenido.
    clone_tmp="$(mktemp -d)"
    if git clone --quiet ${DEVKIT_REPO_REF:+--branch "$DEVKIT_REPO_REF"} "$DEVKIT_REPO" "$clone_tmp/repo"; then
      cp -a "$clone_tmp/repo/." "$WS/"
    else
      warn "clon falló; workspace vacío"
    fi
    rm -rf "$clone_tmp"
  else
    warn "sin DEVKIT_REPO y sin repo en $WS: workspace vacío"
  fi
fi
cd "$WS"
# DEVKIT-478: .git/worktrees sobrevive en el volumen y /tmp no. Sin podar, un
# recrear a mitad de un task-fix hace fallar el siguiente `git worktree add`.
git -C "$WS" worktree prune 2>/dev/null || true
# Igual con index.lock, si un recrear mató un git a medias. Aquí aún no corren
# bucles ni agentes: cualquier candado es huérfano.
rm -f "$WS/.git/index.lock" 2>/dev/null || true

# Modo dev: el arranque y los scripts del workspace mandan sobre los de la
# imagen, para que un cambio en devkit/ se pruebe con `devkit recreate` sin
# reconstruir. El guardián DEVKIT_REEXEC evita un bucle.
if [ "${DEVKIT_VERSION:-dev}" = "dev" ] && [ -z "${DEVKIT_REEXEC:-}" ] \
   && [ -f "$WS/devkit/entrypoint.sh" ] && ! cmp -s "$WS/devkit/entrypoint.sh" /opt/devkit/entrypoint.sh; then
  log "modo dev: reiniciando con el arranque del workspace"
  DEVKIT_REEXEC=1 exec bash "$WS/devkit/entrypoint.sh" "$@"
fi
SCRIPTS_DIR=/opt/devkit/scripts
if [ "${DEVKIT_VERSION:-dev}" = "dev" ] && [ -d "$WS/devkit/scripts" ]; then
  SCRIPTS_DIR="$WS/devkit/scripts"
fi
# El alias devkit-run de zshrc lee esto para apuntar al mismo SCRIPTS_DIR que
# usa watch.sh: sin esto, en modo dev un cambio en devkit-run.sh corría en el
# bucle pero no en el lanzamiento manual, hasta el próximo `devkit recreate`
# (DEVKIT-50, hallazgo H2 de pr-review).
printf 'export DEVKIT_SCRIPTS_DIR=%q\n' "$SCRIPTS_DIR" >> "$ENV_FILE"
# Y en el entorno de este mismo proceso, que es el que lanza watch.sh: el
# archivo de arriba ya se cargó en la fase 1, así que sin este export ni el
# bucle ni los `claude -p` que lanza tenían la variable, y una skill que
# invocaba `${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/devkit-run.sh` caía a
# la copia de la imagen, vieja en modo dev (DEVKIT-55).
export DEVKIT_SCRIPTS_DIR="$SCRIPTS_DIR"

# Credenciales de Claude (DEVKIT-479). Aquí y no en una skill: un `claude` ya
# abierto no puede reemplazar el directorio que está usando. Antes de setup.sh,
# de `claude plugin list` (crea un .claude.json vacío) y de los bucles. Solo
# escribe lo que falta: con los archivos en el volumen no toca ni la red.
if [ -f "$SCRIPTS_DIR/claude-respaldo.sh" ]; then
  bash "$SCRIPTS_DIR/claude-respaldo.sh" restaurar \
    || warn "credenciales de Claude sin restaurar; el contenedor arranca igual"
fi

# /opt/devkit/image es la copia del template con la que se construyó la imagen.
# Lo que está ahí (Dockerfile, zsh, proxy, vscode) no se refresca al
# arrancar, a diferencia de entrypoint.sh y scripts/: si difiere del workspace,
# lo que está mergeado todavía no está activo (DEVKIT-30). La lista y la
# comparación viven en image-drift.sh, con su propia autoprueba.
IMAGE_REF=/opt/devkit/image
if [ "${DEVKIT_VERSION:-dev}" = "dev" ] && [ -d "$IMAGE_REF" ] && [ -f "$SCRIPTS_DIR/image-drift.sh" ]; then
  stale="$(sh "$SCRIPTS_DIR/image-drift.sh" "$WS/devkit" "$IMAGE_REF" | tr '\n' ' ' | sed 's/ *$//')"
  if [ -n "$stale" ]; then
    warn "hay cambios que requieren devkit recreate: $stale"
  fi
fi

# Enlaces del template hacia el workspace (solo si el template existe).
if [ -d "$TEMPLATE_DIR/agents" ]; then
  mkdir -p "$WS/.claude" "$WS/.devkit"
  ln -sfn "$TEMPLATE_DIR/agents/skills" "$WS/.claude/skills"
  ln -sfn "$TEMPLATE_DIR/agents/notion.json" "$WS/.claude/devkit-notion.json"
  if [ ! -f "$WS/.devkit/devkit.toml" ]; then
    # Migración: si existe el archivo viejo en raíz y el nuevo no, moverlo.
    if [ -f "$WS/devkit.toml" ]; then
      mv "$WS/devkit.toml" "$WS/.devkit/devkit.toml"
      log "migración: devkit.toml movido de raíz a .devkit/"
    else
      # Proyecto nuevo sin .devkit/devkit.toml: se crea con placeholders.
      # project-init corrige `project`; template-update corrige `template`.
      {
        echo "[devkit]"
        printf 'template = "%s"\n' "${DEVKIT_VERSION:-dev}"
        echo 'project  = "PROJ"'
      } > "$WS/.devkit/devkit.toml"
      # Y su verificación por defecto (DEVKIT-447): un proyecto nuevo nace con
      # un piso (`bash -n`) que desde aquí es del proyecto. Solo en este
      # camino, nunca en un repo que ya existía: ahí `.devkit/verify.sh` es
      # decisión del proyecto, y crearlo sin que nadie lo pida dejaría el
      # workspace sucio.
      bash "$SCRIPTS_DIR/verify-seed.sh" "$WS" "$TEMPLATE_DIR" \
        || warn "no se pudo dejar .devkit/verify.sh por defecto"
      # Y su arranque comentado (DEVKIT-451), por el mismo camino y por la
      # misma razón: solo en un proyecto nuevo.
      bash "$SCRIPTS_DIR/setup-seed.sh" "$WS" "$TEMPLATE_DIR" \
        || warn "no se pudo dejar .devkit/setup.sh comentado"
    fi
  fi
  [ -f "$WS/AGENTS.md" ] || sed "s/{{PROJECT}}/${DEVKIT_PROJECT:-proyecto}/g" "$TEMPLATE_DIR/agents/AGENTS.template.md" > "$WS/AGENTS.md"
  if [ -f "$WS/CLAUDE.md" ]; then
    grep -qx '@AGENTS.md' "$WS/CLAUDE.md" || warn "$WS/CLAUDE.md existe sin la línea @AGENTS.md"
  else
    printf '@AGENTS.md\n' > "$WS/CLAUDE.md"
  fi
fi

# Arranque del proyecto (DEVKIT-451): `.devkit/setup.sh` instala su lenguaje y
# herramientas. Corre aquí, con el workspace ya clonado y antes de los bucles
# (que lanzan `claude -p` y necesitan las herramientas), como el usuario dev y
# bajo timeout. Un fallo o un timeout avisa y el arranque sigue: un contenedor
# que no levanta deja al humano sin forma de arreglarlo. Sin el archivo,
# `setup-run.sh` no imprime nada.
if [ -f "$SCRIPTS_DIR/setup-run.sh" ]; then
  # Una línea [devkit] para que `devkit shell` muestre en qué va mientras corre
  # (H3, PR 167); solo si el proyecto tiene el archivo, sin ruido si no.
  [ ! -f "$WS/.devkit/setup.sh" ] || log "corriendo .devkit/setup.sh del proyecto"
  DEVKIT_WS="$WS" bash "$SCRIPTS_DIR/setup-run.sh" \
    || warn "el arranque del proyecto (.devkit/setup.sh) no terminó bien; el contenedor sigue sin sus herramientas"
fi

# --- 5. Versión del template -------------------------------------------------
# devkit.toml es plano (una tabla [devkit], valores de una línea): se lee con
# expresiones regulares, no con un parser de TOML.
TOML="$WS/.devkit/devkit.toml"
if [ -f "$TOML" ]; then
  toml_template="$(sed -n 's/^template[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$TOML" | head -1)"
  if [ -n "$toml_template" ] && [ "$toml_template" != "${DEVKIT_VERSION:-dev}" ]; then
    # DEVKIT-478: con /workspace en un volumen, tras `devkit update` el
    # checkout conserva el `template` viejo hasta el `git pull`. Si pide menos
    # que la imagen, lo atrasado es el checkout: `devkit update` no lo arregla.
    if [[ "$toml_template" == [0-9]* && "${DEVKIT_VERSION:-dev}" == [0-9]* ]] \
       && printf '%s\n' "$toml_template" "$DEVKIT_VERSION" | sort -V -C; then
      warn "el checkout de $WS pide template ${toml_template} y la imagen es ${DEVKIT_VERSION}; haz \`git pull\` en $WS"
    else
      warn "el repo pide template ${toml_template}; ejecuta \`devkit update ${DEVKIT_PROJECT:-<proyecto>}\`"
    fi
  fi
fi

# --- 6. Sandbox ----------------------------------------------------------------
SANDBOX="$WS/sandbox.local"
mkdir -p "$SANDBOX"
if [ -n "${DEVKIT_SANDBOX_REMOTE:-}" ] && [ -r "$HOME/.config/rclone/rclone.conf" ]; then
  if [ ! -f "$SANDBOX/.restored" ]; then
    log "restaurando sandbox desde $DEVKIT_SANDBOX_REMOTE"
    if rclone mkdir "$DEVKIT_SANDBOX_REMOTE" && rclone copy --quiet "$DEVKIT_SANDBOX_REMOTE" "$SANDBOX"; then
      date +%FT%T%:z > "$SANDBOX/.restored"
    else
      warn "restauración falló; NO se iniciará el sync para proteger el respaldo"
    fi
  fi
  if [ -f "$SANDBOX/.restored" ]; then
    nohup bash "$SCRIPTS_DIR/sync-sandbox.sh" "$SANDBOX" "$DEVKIT_SANDBOX_REMOTE" >"$RUN_DIR/sync.log" 2>&1 &
    log "sync del sandbox activo (cada 60 s)"
  fi
else
  warn "sandbox sin respaldo: falta DEVKIT_SANDBOX_REMOTE o el secreto rclone_conf_b64"
fi

# --- 7. Claude -----------------------------------------------------------------
# settings.json lo gobierna el template: se sobrescribe en cada arranque para
# que un cambio de permisos llegue sin borrar el volumen. Lo que el humano
# permita durante una sesión va a .claude/settings.local.json del workspace.
if [ -d "$TEMPLATE_DIR/agents" ]; then
  mkdir -p "$HOME/.claude"
  cp -f "$TEMPLATE_DIR/agents/settings.json" "$HOME/.claude/settings.json"
fi
# Reenvío del retorno OAuth: Docker entrega en la IP del contenedor (45454,
# puerto fijo ajeno a la familia 54545/54546/... de DEVKIT_OAUTH_PORT) y
# Claude Code escucha en 127.0.0.1:$MCP_OAUTH_CALLBACK_PORT (mismo número que
# DEVKIT_OAUTH_PORT: ver compose.yaml). socat une ambos extremos (DEVKIT-155,
# H5: con el relé también en la familia 54545, un DEVKIT_OAUTH_PORT como
# 54546 lo hacía reenviarse a sí mismo).
nohup socat TCP-LISTEN:45454,fork,reuseaddr,bind=0.0.0.0 TCP:127.0.0.1:"${MCP_OAUTH_CALLBACK_PORT:-54545}" >/dev/null 2>&1 &
# Plugin oficial de Notion, por proyecto (queda en el volumen ~/.claude).
if [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
  if claude plugin list 2>/dev/null | grep -q '^notion@'; then
    log "plugin de Notion ya instalado"
  else
    { claude plugin marketplace update claude-plugins-official \
        || claude plugin marketplace add anthropics/claude-plugins-official; } >"$RUN_DIR/plugin.log" 2>&1 || true
    claude plugin install notion@claude-plugins-official >>"$RUN_DIR/plugin.log" 2>&1 \
      && log "plugin de Notion instalado" \
      || warn "no se pudo instalar el plugin de Notion: $(tail -1 "$RUN_DIR/plugin.log")"
  fi
fi
# Editor VS Code (openvscode-server), gateado por token de conexión. El
# secreto vive en Bitwarden (clave vscode-token) y llega como archivo, nunca
# como variable de entorno (ver la entrada de Documentación "Arquitectura del
# devkit" (Notion), sección 8.1). Sin él no se inventa un token: el editor
# simplemente no arranca.
#
# DEVKIT-461: el editor se retiró del template y ya no se lanza. Su código sigue
# aquí hasta que lo borren las cards siguientes. Con EDITOR_ACTIVO=1 vuelve a
# arrancar; para alcanzarlo desde el Mac hay que descomentar además su puerto en
# compose.yaml.
EDITOR_ACTIVO=0
VSCODE_TOKEN="$RUN_DIR/vscode-token"
if [ "$EDITOR_ACTIVO" != 1 ]; then
  :
elif [ -s "$VSCODE_TOKEN" ]; then
  # Sin volumen editor (DEVKIT-259 lo retiró): este directorio nace en cada
  # contenedor con los permisos que ya fija el Dockerfile, así que el chmod
  # es defensivo, no correctivo. Por la misma razón, los logs de
  # openvscode-server tampoco se acumulan entre arranques y no hace falta
  # recortarlos.
  chmod 700 "$HOME/.openvscode-server/data"
  # vscode.log nace en 600 antes de arrancar el servidor: openvscode-server
  # imprime "Web UI available at ...?tkn=<token>" al levantar, y ese grep -v
  # lo saca del log para que un tail no filtre el token (ver DEVKIT-51).
  # --line-buffered es obligatorio: sin él, grep escribe en bloques de 4096
  # bytes al no ser una terminal, y la salida del servidor nunca llena el
  # buffer, así que el log queda vacío toda la vida del contenedor.
  : > "$RUN_DIR/vscode.log"; chmod 600 "$RUN_DIR/vscode.log"
  # --disable-workspace-trust: el contenedor es de una sola persona, la
  # confianza por carpeta no protege nada aquí. Sin esto, /workspace abre en
  # modo restringido y la extensión devkit.cheatsheet nunca activa (DEVKIT-139).
  nohup bash -c "openvscode-server \
    --host 127.0.0.1 --port 3000 \
    --connection-token-file '$VSCODE_TOKEN' \
    --server-data-dir '$HOME/.openvscode-server/data' \
    --extensions-dir '$HOME/.openvscode-server/extensions' \
    --default-folder /workspace \
    --disable-workspace-trust 2>&1 | grep --line-buffered -v 'tkn='" \
    >"$RUN_DIR/vscode.log" &
  # Mismo patrón que el retorno OAuth: el servidor solo escucha en loopback y
  # socat une ambos extremos hacia el puerto que ve el resto de la red interna.
  nohup socat TCP-LISTEN:3001,fork,reuseaddr,bind=0.0.0.0 TCP:127.0.0.1:3000 >/dev/null 2>&1 &
  # Almacén persistente de secretos del workbench web (DEVKIT-259): el shim
  # del proxy necesita el SHA-256 del token para responder POST
  # /devkit/secret-key, pero el token vive solo en este contenedor (tmpfs
  # $RUN_DIR, nunca en un volumen). En vez de compartir un volumen nuevo, este
  # puerto -solo en la red `internal`, nunca publicado al host- recalcula y
  # sirve el dígesto en cada conexión: se deriva, no se guarda en ningún lado.
  # El shim reenvía la cookie vscode-tkn (sesión de openvscode-server) como
  # cuerpo de la conexión; vscode-secret-digest.sh solo entrega el dígesto si
  # coincide con el token real, para que el endpoint no filtre el secreto a
  # quien no tenga ya una sesión válida en el editor (DEVKIT-259, H4). La
  # comparación vive acá: el proxy ve el token de paso en la petición, pero
  # nunca lo guarda.
  nohup socat TCP-LISTEN:3002,fork,reuseaddr,bind=0.0.0.0 \
    EXEC:"$SCRIPTS_DIR/vscode-secret-digest.sh $VSCODE_TOKEN" >/dev/null 2>&1 &
  log "editor VS Code activo en el puerto 3000"
else
  warn "falta el secreto vscode-token en Bitwarden: el editor VS Code no arranca"
fi

# --- 8. Bucles -----------------------------------------------------------------
if [ -n "${GH_TOKEN:-}" ] && [ -f "$SCRIPTS_DIR/watch.sh" ]; then
  nohup bash "$SCRIPTS_DIR/watch.sh" >>"$RUN_DIR/watch.log" 2>&1 &
  log "bucle de PRs activo (cada 5 min): revisión, corrección y cierre"
fi

log "listo. Proyecto: ${DEVKIT_PROJECT:-?}  Template: ${DEVKIT_VERSION:-dev}"
# Marcador que espera el comando devkit del host antes de abrir la sesión.
date +%FT%T%:z > "$RUN_DIR/ready"
exec "$@"
