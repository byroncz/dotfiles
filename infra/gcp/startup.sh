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

# Con `dev` ya creado no se llama `devkit up` (DEVKIT-458): reconstruye la
# imagen y, si cambió, recrea `dev`. Con /workspace en un volumen (DEVKIT-478)
# ya no borra nada, pero `docker start` es más rápido y predecible. Cuenta que
# exista, no que corra: tras apagar la VM los contenedores quedan en `exited`.
# `docker start` no hace nada con uno que ya está arriba.
dev="devkit-$DEVKIT_PROJECT"
proxy="$dev-proxy"
existe() { docker container inspect "$1" >/dev/null 2>&1; }
# `devkit net-open` vale por una sesión: ese proxy no se vuelve a levantar.
red_abierta() {
  docker container inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$proxy" |
    grep -qx 'DEVKIT_NET_OPEN=1'
}

if existe "$dev"; then
  if ! existe "$proxy" || red_abierta; then
    # Solo el proxy: `--no-deps` deja `dev` fuera.
    runuser -u "$DEVKIT_USER" -- env HOME="$home" docker compose \
      --project-directory "$home/.devkit/$DEVKIT_PROJECT" \
      up -d --no-deps --force-recreate proxy
  else
    docker start "$proxy" >/dev/null
  fi
  docker start "$dev" >/dev/null
  echo "devkit-startup: $DEVKIT_PROJECT arriba sin reconstruir"
  exit 0
fi

# runuser toma los grupos del usuario (docker); HOME apunta a su ~/.devkit.
exec runuser -u "$DEVKIT_USER" -- env HOME="$home" "$devkit" up "$DEVKIT_PROJECT"
