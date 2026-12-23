#!/usr/bin/env bash
# Apagado automático de la VM de devkit (DEVKIT-460). Lo corre como root el
# temporizador `devkit-apagado.timer` del host; startup.sh instala los dos.
# Cada corrida es una lectura: con varias lecturas ociosas seguidas, apaga.
# Ante cualquier duda (SSH abierto, trabajo, fallo al consultar) no apaga y
# vuelve a contar desde cero. El motivo queda en el journal.
set -u

conf="${DEVKIT_APAGADO_CONF:-/etc/default/devkit-apagado}"
# En /run: un reinicio de la VM empieza a contar de cero.
estado="${DEVKIT_APAGADO_ESTADO:-/run/devkit-apagado.lecturas}"
tope="${DEVKIT_APAGADO_TOPE:-120}"

decir() { echo "devkit-apagado: $*"; }
no_apagar() {
  rm -f "$estado"
  decir "no apago: $*"
  exit 0
}

DEVKIT_APAGADO=on
DEVKIT_APAGADO_LECTURAS=3
if [ -f "$conf" ]; then
  # shellcheck disable=SC1090
  . "$conf" || no_apagar "no pude leer $conf"
fi

[ "$DEVKIT_APAGADO" = on ] || no_apagar "desactivado en $conf"
[[ "$DEVKIT_APAGADO_LECTURAS" =~ ^[0-9]+$ ]] ||
  no_apagar "DEVKIT_APAGADO_LECTURAS no es un número: $DEVKIT_APAGADO_LECTURAS"
lecturas=$((10#$DEVKIT_APAGADO_LECTURAS))
# Nunca con una sola: entre una card y la siguiente hay un hueco sin trabajo.
[ "$lecturas" -ge 2 ] || lecturas=2

# Una conexión SSH establecida es trabajo: cubre la sesión interactiva, scp y
# los reenvíos de puertos. `who` no sirve: Debian 13 ya no lleva utmp.
sin_ssh() {
  local conexiones
  conexiones="$(ss -Htn state established '( sport = :22 )')" ||
    no_apagar "no pude listar las conexiones SSH"
  [ -z "$conexiones" ] || no_apagar "hay una conexión SSH abierta"
}

# Solo un 0 con su línea `ocioso:` cuenta como ocioso (DEVKIT-459).
preguntar() {
  local contenedor="$1" salida rc
  # shellcheck disable=SC2016  # se expande dentro del contenedor
  salida="$(timeout "$tope" docker exec "$contenedor" sh -c \
    '. /run/devkit/env 2>/dev/null; "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/devkit-run.sh" --ocioso' 2>&1)"
  rc=$?
  salida="$(printf '%s' "$salida" | tr '\n' ' ')"
  case "$rc" in
    0) [[ "$salida" == *"ocioso: "* ]] ||
         no_apagar "$contenedor salió con 0 sin decir que está ocioso: $salida" ;;
    1) no_apagar "$contenedor: $salida" ;;
    2) no_apagar "$contenedor no pudo consultar (rc=2): $salida" ;;
    *) no_apagar "no pude preguntar a $contenedor (rc=$rc): $salida" ;;
  esac
}

sin_ssh

# El proyecto configurado se pregunta siempre (caído es "no sé", no "ocioso"), y
# además todo otro `dev` en marcha: apagar la VM también lo apagaría a él.
en_marcha="$(timeout "$tope" docker ps \
  --filter label=com.docker.compose.service=dev --format '{{.Names}}')" ||
  no_apagar "Docker no respondió"
for c in $(printf '%s\n' "devkit-${DEVKIT_PROJECT:-devkit}" "$en_marcha" |
  grep '^devkit-' | sort -u); do
  preguntar "$c"
done

n=0
[ ! -f "$estado" ] || read -r n < "$estado" || n=0
[[ "$n" =~ ^[0-9]+$ ]] || n=0
n=$((n + 1))
if [ "$n" -lt "$lecturas" ]; then
  echo "$n" > "$estado"
  decir "ocioso, lectura $n de $lecturas"
  exit 0
fi

# Preguntar tarda: alguien pudo entrar mientras tanto.
sin_ssh
rm -f "$estado"
decir "ocioso en $n lecturas seguidas: apago la VM"
shutdown -h now
