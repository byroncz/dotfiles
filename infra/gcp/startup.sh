# Arranque de la VM de devkit (DEVKIT-457): levanta los contenedores sin que
# nadie entre por SSH. Lo corre el agente invitado de Google como root en cada
# arranque. No se ejecuta suelto: main.tf le antepone el shebang,
# DEVKIT_USER, DEVKIT_PROJECT, DEVKIT_VERSION, DEVKIT_REPO y
# DEVKIT_APAGADO_B64 (apagado.sh en base64).
set -eu

fallar() {
  echo "devkit-startup: $*" >&2
  exit 1
}

# Cierto si el archivo sigue byte a byte como lo escribió DEVKIT-460, con sus 3
# lecturas. No edites este texto: es la huella de esa versión.
conf_de_devkit_460() {
  cmp -s "$1" - <<'FIN'
# Apagado automático de la VM de devkit (ver infra/gcp/README.md).
# on apaga la VM cuando no hay trabajo; cualquier otro valor lo desactiva.
DEVKIT_APAGADO=on
# Lecturas ociosas seguidas antes de apagar (mínimo 2).
DEVKIT_APAGADO_LECTURAS=3
# Minutos entre lecturas. Para aplicar un cambio:
# sudo google_metadata_script_runner startup
DEVKIT_APAGADO_MINUTOS=5
FIN
}

# Apagado automático (DEVKIT-460): instala apagado.sh y su temporizador. Va
# antes que todo para que exista aunque devkit no levante; sin contenedor,
# apagado.sh no apaga. DEVKIT_RAIZ solo la usan las pruebas.
instalar_apagado() {
  local raiz="${DEVKIT_RAIZ:-}"
  local bin="$raiz/usr/local/sbin/devkit-apagado"
  local conf="$raiz/etc/default/devkit-apagado"
  local unidades="$raiz/etc/systemd/system"
  local revisada="$raiz/var/lib/devkit-apagado.conf-revisada"
  local minutos

  mkdir -p "${bin%/*}" "${conf%/*}" "${revisada%/*}" "$unidades" &&
    echo "$DEVKIT_APAGADO_B64" | base64 -d > "$bin" &&
    chmod 755 "$bin" || return 1

  # La configuración se escribe si falta. Una que ya existe solo se reemplaza si
  # nadie la tocó desde DEVKIT-460: es la regla de dpkg para sus archivos de
  # configuración (DEVKIT-514). Se compara una sola vez, y la marca lo recuerda:
  # después, lo que escriba el humano se conserva aunque repita el archivo viejo.
  # El archivo no fija valores, así el próximo cambio de fábrica llega solo.
  if [ ! -f "$conf" ] || { [ ! -f "$revisada" ] && conf_de_devkit_460 "$conf"; }; then
    cat > "$conf" <<'FIN' || return 1
# Apagado automático de la VM de devkit (ver infra/gcp/README.md).
# Para fijar un valor, quita el # de su línea. Con el #, rige el de fábrica.
# on apaga la VM cuando no hay trabajo; cualquier otro valor lo desactiva.
#DEVKIT_APAGADO=on
# Lecturas ociosas seguidas antes de apagar (mínimo 2).
#DEVKIT_APAGADO_LECTURAS=2
# Minutos entre lecturas. Para aplicar un cambio:
# sudo google_metadata_script_runner startup
#DEVKIT_APAGADO_MINUTOS=5
FIN
  fi
  : > "$revisada" || return 1

  minutos="$(. "$conf" >/dev/null 2>&1; echo "${DEVKIT_APAGADO_MINUTOS:-5}")"
  [[ "$minutos" =~ ^[1-9][0-9]*$ ]] || minutos=5

  cat > "$unidades/devkit-apagado.service" <<FIN || return 1
[Unit]
Description=Apaga la VM si devkit no tiene trabajo

[Service]
Type=oneshot
Environment=DEVKIT_PROJECT=$DEVKIT_PROJECT
ExecStart=$bin
FIN
  cat > "$unidades/devkit-apagado.timer" <<FIN || return 1
[Unit]
Description=Pregunta cada $minutos min si devkit tiene trabajo

[Timer]
OnBootSec=${minutos}min
OnUnitActiveSec=${minutos}min
AccuracySec=30s

[Install]
WantedBy=timers.target
FIN
  systemctl daemon-reload &&
    systemctl enable devkit-apagado.timer &&
    systemctl restart devkit-apagado.timer
}
instalar_apagado || echo "devkit-startup: no se pudo instalar el apagado automático" >&2

# Recolector y tope de la caché de build (DEVKIT-525): sin tope crece sin límite.
# Va antes de esperar a Docker para que una VM nueva lo tenga al instalarlo.
# Un archivo con otro contenido es del humano y no se pisa (como DEVKIT-514).
configurar_docker() {
  local conf="${DEVKIT_RAIZ:-}/etc/docker/daemon.json"
  local json='{
  "builder": {
    "gc": {
      "enabled": true,
      "defaultKeepStorage": "512MB"
    }
  }
}'

  if [ -e "$conf" ]; then
    # Con el tope ya puesto, sea nuestro o del humano, no hay nada que avisar.
    grep -q defaultKeepStorage "$conf" && return 0
    echo "devkit-startup: $conf tiene otro contenido y no se modifica; debe incluir este bloque:" >&2
    printf '%s\n' "$json" >&2
    return 0
  fi

  # Se escribe aparte y se renombra: un archivo a medias pasaría por ajeno.
  mkdir -p "${conf%/*}" && printf '%s\n' "$json" > "$conf.tmp" &&
    mv "$conf.tmp" "$conf" || return 1

  # Con Docker ya instalado, systemd pudo levantarlo antes y sin el archivo.
  command -v docker >/dev/null 2>&1 || return 0
  systemctl restart docker
}
configurar_docker || echo "devkit-startup: no se pudo configurar la caché de build de Docker" >&2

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

# Borra las imágenes sin etiqueta que deja cada reconstrucción (DEVKIT-526).
# Sin `-a`: las imágenes con etiqueta y las que usa un contenedor, corra o no,
# se conservan. Va antes del `exec` de `devkit up`.
docker image prune -f ||
  echo "devkit-startup: no se pudieron limpiar las imágenes huérfanas de Docker" >&2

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
