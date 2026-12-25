#!/usr/bin/env bash
# Prueba de startup.sh sin VM ni Docker: `docker`, `getent` y `runuser` son
# dobles que anotan cada llamada. Uso: bash infra/gcp/startup-test.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home/.devkit/bin"

# EXISTEN: contenedores creados. NET_OPEN: valor con el que nació el proxy.
cat > "$tmp/bin/docker" <<'FIN'
#!/usr/bin/env bash
case "$1 ${2:-}" in
  "info ") exit 0 ;;
  "container inspect")
    nombre="${!#}"
    case " $EXISTEN " in *" $nombre "*) ;; *) exit 1 ;; esac
    [ "$3" != -f ] || echo "DEVKIT_NET_OPEN=${NET_OPEN:-0}" ;;
  *) echo "docker $*" >> "$LLAMADAS" ;;
esac
FIN
printf '#!/bin/sh\necho "dev:x:1000:1000::%s:/bin/sh"\n' "$tmp/home" > "$tmp/bin/getent"
printf '#!/bin/sh\nshift 3\nexec "$@"\n' > "$tmp/bin/runuser"
printf '#!/bin/sh\necho "devkit $*" >> "$LLAMADAS"\n' > "$tmp/home/.devkit/bin/devkit"
# `systemctl` se anota aparte: no es parte de levantar los contenedores.
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$tmp/systemctl" > "$tmp/bin/systemctl"
chmod +x "$tmp/bin/"* "$tmp/home/.devkit/bin/devkit"
apagado_b64="$(base64 < "$aqui/apagado.sh" | tr -d '\n')"

fallos=0
caso() {  # caso <nombre> <contenedores que existen> <net_open> <llamadas esperadas>
  : > "$tmp/llamadas"
  if ! PATH="$tmp/bin:$PATH" LLAMADAS="$tmp/llamadas" EXISTEN="$2" NET_OPEN="$3" \
       DEVKIT_USER=dev DEVKIT_PROJECT=p DEVKIT_RAIZ="$tmp/raiz" \
       DEVKIT_APAGADO_B64="$apagado_b64" bash "$aqui/startup.sh" >"$tmp/salida" 2>&1; then
    echo "FALLA $1: salió con error"; cat "$tmp/salida"; fallos=1; return
  fi
  if [ "$(cat "$tmp/llamadas")" = "$4" ]; then
    echo "ok    $1"
  else
    echo "FALLA $1"; diff <(printf '%s\n' "$4") "$tmp/llamadas"; fallos=1
  fi
}

recrear_proxy="docker compose --project-directory $tmp/home/.devkit/p up -d --no-deps --force-recreate proxy"
caso "los dos existen: solo docker start" "devkit-p devkit-p-proxy" 0 \
  "docker start devkit-p-proxy
docker start devkit-p"
caso "no existen: devkit up" "" 0 "devkit up p"
caso "solo el proxy: devkit up" "devkit-p-proxy" 0 "devkit up p"
caso "falta el proxy: se recrea solo el proxy" "devkit-p" 0 \
  "$recrear_proxy
docker start devkit-p"
caso "proxy en net-open: se recrea cerrado" "devkit-p devkit-p-proxy" 1 \
  "$recrear_proxy
docker start devkit-p"

comprobar() {  # comprobar <nombre> <comando>...
  local nombre="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "ok    $nombre"; else echo "FALLA $nombre"; fallos=1; fi
}
raiz="$tmp/raiz"
timer="$raiz/etc/systemd/system/devkit-apagado.timer"
conf="$raiz/etc/default/devkit-apagado"
comprobar "apagado: instala el script tal cual" cmp "$aqui/apagado.sh" "$raiz/usr/local/sbin/devkit-apagado"
comprobar "apagado: el script queda ejecutable" test -x "$raiz/usr/local/sbin/devkit-apagado"
comprobar "apagado: el servicio lleva el proyecto" \
  grep -qx 'Environment=DEVKIT_PROJECT=p' "$raiz/etc/systemd/system/devkit-apagado.service"
comprobar "apagado: nace con 2 lecturas" grep -qx 'DEVKIT_APAGADO_LECTURAS=2' "$conf"
comprobar "apagado: cada 5 minutos por defecto" grep -qx 'OnUnitActiveSec=5min' "$timer"
comprobar "apagado: activa el temporizador" grep -qx 'restart devkit-apagado.timer' "$tmp/systemctl"

printf 'DEVKIT_APAGADO=off\nDEVKIT_APAGADO_MINUTOS=12\n' > "$conf"
caso "con configuración propia: arranca igual" "" 0 "devkit up p"
comprobar "apagado: no pisa la configuración" grep -qx 'DEVKIT_APAGADO=off' "$conf"
comprobar "apagado: respeta el intervalo" grep -qx 'OnUnitActiveSec=12min' "$timer"

printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/systemctl"
caso "systemctl falla: devkit arranca igual" "" 0 "devkit up p"
exit "$fallos"
