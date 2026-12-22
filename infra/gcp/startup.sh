# Arranque de la VM de devkit (DEVKIT-457): levanta los contenedores sin que
# nadie entre por SSH. Lo corre el agente invitado de Google como root en cada
# arranque. No se ejecuta suelto: main.tf le antepone el shebang,
# DEVKIT_USER y DEVKIT_PROJECT.
set -eu

fallar() {
  echo "devkit-startup: $*" >&2
  exit 1
}

home="$(getent passwd "$DEVKIT_USER" | cut -d: -f6)"
[ -n "$home" ] || fallar "no existe el usuario $DEVKIT_USER"
devkit="$home/.devkit/bin/devkit"
[ -x "$devkit" ] || fallar "no existe $devkit; instala el proyecto con new-project.sh"

# El agente invitado puede lanzar este script antes de que Docker termine de
# arrancar.
espera="${DEVKIT_DOCKER_WAIT:-300}"
limite=$((SECONDS + espera))
until docker info >/dev/null 2>&1; do
  [ "$SECONDS" -lt "$limite" ] || fallar "Docker no respondió en $espera s"
  sleep 2
done

# `devkit up` construye la imagen y recrea lo que haya cambiado: con los dos
# contenedores arriba no se llama, para no reiniciar nada.
arriba() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
if arriba "devkit-$DEVKIT_PROJECT" && arriba "devkit-$DEVKIT_PROJECT-proxy"; then
  echo "devkit-startup: $DEVKIT_PROJECT ya está arriba; no se toca"
  exit 0
fi

# runuser toma los grupos del usuario (docker); HOME apunta a su ~/.devkit.
exec runuser -u "$DEVKIT_USER" -- env HOME="$home" "$devkit" up "$DEVKIT_PROJECT"
