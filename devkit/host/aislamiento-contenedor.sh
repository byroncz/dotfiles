#!/usr/bin/env bash
# Comprueba el aislamiento de `.devkit/setup.sh` (DEVKIT-452) DENTRO de la
# imagen del devkit: `devkit-test.sh` lo pasa por stdin a un contenedor recién
# construido. Aquí este bash hace de arranque: es `dev`, tiene los tokens en su
# entorno y los secretos a su alcance, y corre setup-run.sh como lo hace
# entrypoint.sh. Imprime `clave=valor`; quien juzga es devkit-test.sh.
#
# No es para correrlo a mano en tu contenedor: escribe en /run/devkit y en el
# workspace.
set -u
export BWS_ACCESS_TOKEN=marca-secreta GH_TOKEN=marca-secreta
umask 022
echo x >/run/devkit/github_token
echo x >/run/devkit/rclone.conf
chmod 600 /run/devkit/github_token /run/devkit/rclone.conf

# Proxy de mentira: setup.sh solo puede "salir" a ejemplo.invalid por aquí.
cat >/tmp/responde.sh <<'FIN'
#!/bin/sh
read -r _
printf 'HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\npor-proxy'
# Deja llegar el resto de la petición: cerrar antes corta la conexión.
sleep 1
FIN
chmod 755 /tmp/responde.sh
socat TCP-LISTEN:8888,fork,reuseaddr,bind=127.0.0.1 EXEC:/tmp/responde.sh &
export HTTP_PROXY=http://127.0.0.1:8888 http_proxy=http://127.0.0.1:8888

cd /workspace || exit 1
git init -q .
mkdir -p .devkit .claude previo
echo viejo >previo/de-dev
echo viejo >bloqueo.lock
echo instrucciones >CLAUDE.md
echo privado >secreto.local
chmod 600 secreto.local
echo x >previo/mover
# Lo que haría de este workspace el repo del template (modo dev).
mkdir -p devkit/scripts
echo original >devkit/scripts/watch.sh

cat >.devkit/setup.sh <<'SETUP'
#!/usr/bin/env bash
dice() { printf '%s=%s\n' "$1" "$2" >>resultado.txt; }
niega() { local e; e=$(LC_ALL=C cat "$1" 2>&1 >/dev/null); case "$e" in *"Permission denied"*) echo denegado ;; *) echo "legible-o-ausente" ;; esac; }

dice usuario "$(id -un)"
dice token_github "$(niega /run/devkit/github_token)"
dice rclone "$(niega /run/devkit/rclone.conf)"
dice bws "$(niega /run/secrets/bws_token)"

padres=0 legibles=0 p=$PPID
while [ "$p" -ge 1 ]; do
  if [ "$(awk '/^Uid:/ {print $2}' "/proc/$p/status")" != "$(id -u)" ]; then
    padres=$((padres + 1))
    [ "$(niega "/proc/$p/environ")" = denegado ] || legibles=$((legibles + 1))
  fi
  p=$(awk '/^PPid:/ {print $2}' "/proc/$p/status")
done
dice hay_padres "$([ "$padres" -ge 2 ] && echo si || echo "no:$padres")"
dice environ_legibles "$legibles"
dice marca_visible "$(cat /proc/[0-9]*/environ 2>/dev/null | tr '\0' '\n' | grep -c '=marca-secreta$')"

dice nuevo "$(echo a >nuevo && mkdir -p sub && echo a >sub/x && echo si || echo no)"
(umask 077 && mkdir -p cerrado && echo a >cerrado/x)
dice previo "$(echo nuevo >previo/de-dev && echo a >previo/otro && echo si || echo no)"
dice bloqueo "$(echo nuevo >bloqueo.lock && echo si || echo no)"
dice privado "$(niega secreto.local)"
dice git_lee "$(git status --porcelain >/dev/null 2>&1 && echo si || echo no)"
dice git_escribe "$( { echo x >.git/config-falso || mv .git .git.bak; } 2>/dev/null && echo si || echo no)"
dice control "$( { echo x >>CLAUDE.md || echo x >.claude/settings.local.json; } 2>/dev/null && echo si || echo no)"
# Rutas protegidas que no existían: .vscode con sticky (dev no borra lo de
# dentro) y .mcp.json con un archivo que sigue siendo de dev.
mkdir .vscode && echo x >.vscode/tasks.json && chmod 1700 .vscode
echo x >CLAUDE.local.md
mv previo/mover .mcp.json
dice crea_protegidas "$([ -e .vscode/tasks.json ] && [ -e CLAUDE.local.md ] && [ -e .mcp.json ] && echo si || echo no)"
dice devkit "$( { echo x >>devkit/scripts/watch.sh || echo x >devkit/scripts/nuevo; } 2>/dev/null && echo si || echo no)"
dice proxy "$(curl -s --max-time 10 http://ejemplo.invalid/)"
dice reabre_salida "$(echo . >/dev/stderr && echo si || echo no)"
mkdir -p "$HOME/.local/bin"
printf '#!/bin/sh\necho instalada\n' >"$HOME/.local/bin/herramienta"
chmod 755 "$HOME/.local/bin/herramienta"
# Un hijo que escapa del grupo de `timeout` y sigue vivo al terminar el script.
setsid sleep 600 </dev/null >/dev/null 2>&1 &
echo "$!" >hijo.pid
dice hijo_lanzado "$(sleep 1; kill -0 "$!" && echo si || echo no)"
SETUP
: >resultado.txt
chmod 666 resultado.txt

DEVKIT_VERSION=dev DEVKIT_WS=/workspace bash /opt/devkit/scripts/setup-run.sh >/tmp/setup-run.log 2>&1
echo "rc=$?"
sed 's/^/# /' /tmp/setup-run.log
cat resultado.txt

hijo=$(cat hijo.pid)
echo "hijo_vivo=$([ -n "$hijo" ] && grep -q '^State:[[:space:]]*[^ZX]' "/proc/$hijo/status" 2>/dev/null && echo si || echo no)"

echo "protegidas_quedan=$(ls -d .vscode CLAUDE.local.md .mcp.json 2>/dev/null | grep -c .)"

# Ya de vuelta como dev: lo que dejó setup.sh sigue siendo manejable.
echo "dev_usa_herramienta=$(herramienta 2>/dev/null)"
echo "dev_reescribe=$( { echo b >nuevo && echo b >sub/x && echo b >cerrado/x; } 2>/dev/null && echo si || echo no)"
echo "dev_borra=$(rm -rf nuevo sub cerrado 2>/dev/null && [ ! -e sub ] && echo si || echo no)"

# Falla cerrado: con un secreto legible por devsetup, setup.sh no corre.
echo 'touch no-debe-existir' >.devkit/setup.sh
echo x >/tmp/secreto-abierto
chmod 644 /tmp/secreto-abierto
DEVKIT_SETUP_SECRETS=/tmp/secreto-abierto DEVKIT_WS=/workspace \
  bash /opt/devkit/scripts/setup-run.sh >/dev/null 2>&1
echo "cerrado_rc=$?"
echo "cerrado_corrio=$([ -e no-debe-existir ] && echo si || echo no)"

# El timeout sigue matando a un setup.sh colgado, ahora de otro usuario.
echo 'sleep 300' >.devkit/setup.sh
DEVKIT_SETUP_TIMEOUT=2 DEVKIT_SETUP_KILL_AFTER=1 DEVKIT_WS=/workspace \
  bash /opt/devkit/scripts/setup-run.sh >/dev/null 2>&1
echo "colgado_rc=$?"
