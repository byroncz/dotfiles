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

# Docker del repositorio oficial de Docker Inc. (DEVKIT-527). Versiones medidas
# en la VM de devkit-dcz el 24 de diciembre de 2026; solo se fijan aquí.
# docker-buildx-plugin va sin fijar: su versión no se midió.
version_docker=29.10.2
version_compose=5.8.1
version_containerd=2.4.3

# La marca queda si la instalación no terminó: los clientes pueden responder ya
# y aun así faltar la configuración de los paquetes.
marca_docker="${DEVKIT_RAIZ:-}/var/lib/devkit-docker.pendiente"

# Pregunta a los clientes, que no necesitan al demonio.
clientes_docker() {
  docker --version >/dev/null 2>&1 && docker compose version >/dev/null 2>&1
}
docker_instalado() { [ ! -e "$marca_docker" ] && clientes_docker; }

# Con la marca puesta, la instalación pudo terminarse a mano, quizá con versiones
# más nuevas, que apt no baja. Los clientes solos no bastan: un corte puede
# dejarlos puestos y a `docker-ce` sin desempaquetar.
instalacion_completa() {
  local pendientes
  clientes_docker &&
    [ "$(dpkg-query -W -f='${db:Status-Status}' docker-ce 2>/dev/null)" = installed ] &&
    pendientes="$(dpkg --audit)" && [ -z "$pendientes" ]
}

# En el primer arranque otro proceso puede tener el candado de dpkg: se espera.
apt_get() { DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 "$@"; }

# Ese tiempo es para el candado de dpkg; otro apt puede tener el de las listas.
# Por eso `update` se repite antes de darlo por fallido. Sin `Error-Mode=any`,
# `update` sale con 0 aunque no haya podido bajar un índice.
actualizar_indices() {
  local intento
  for intento in 1 2 3 4; do
    apt_get -o APT::Update::Error-Mode=any update && return 0
    sleep 15
  done
  apt_get -o APT::Update::Error-Mode=any update
}

fallar_docker() {
  fallar "no se pudo instalar Docker, falló al $1; el próximo arranque reintenta"
}

# Cadena completa de apt (época y sufijo de la distribución) de una versión.
version_apt() {  # version_apt <paquete> <versión>
  local cadena
  apt-cache madison "$1" | while read -r _ _ cadena _; do
    case "${cadena#*:}" in "$2"-*) echo "$cadena"; break ;; esac
  done
}

instalar_docker() {
  local raiz="${DEVKIT_RAIZ:-}"
  local url=https://download.docker.com/linux/debian
  local llave=/etc/apt/keyrings/docker.asc
  local lista="$raiz/etc/apt/sources.list.d/docker.sources"
  local codigo arquitectura docker cli containerd compose extras

  mkdir -p "${marca_docker%/*}" "$raiz${llave%/*}" "${lista%/*}" &&
    : > "$marca_docker" || fallar_docker "preparar los directorios"
  # Un apagado a media instalación deja a dpkg interrumpido y apt no sigue.
  dpkg --configure -a ||
    echo "devkit-startup: falló dpkg --configure -a; se intenta instalar igual" >&2
  if instalacion_completa; then
    rm -f "$marca_docker"
    return 0
  fi
  actualizar_indices || fallar_docker "actualizar los índices de apt"
  apt_get install -y ca-certificates curl ||
    fallar_docker "instalar ca-certificates y curl"

  # Llave y lista se escriben aparte y se renombran: a medias romperían todo
  # `apt-get update` posterior.
  curl -fsSL --max-time 60 "$url/gpg" -o "$raiz$llave.tmp" &&
    chmod 644 "$raiz$llave.tmp" && mv "$raiz$llave.tmp" "$raiz$llave" ||
    fallar_docker "descargar la llave del repositorio"
  codigo="$(. "$raiz/etc/os-release" && echo "$VERSION_CODENAME")" &&
    arquitectura="$(dpkg --print-architecture)" &&
    printf '%s\n' 'Types: deb' "URIs: $url" "Suites: $codigo" 'Components: stable' \
      "Architectures: $arquitectura" "Signed-By: $llave" > "$lista.tmp" &&
    mv "$lista.tmp" "$lista" || fallar_docker "escribir la lista de apt"
  actualizar_indices || fallar_docker "leer el repositorio de Docker"

  docker="$(version_apt docker-ce "$version_docker")"
  [ -n "$docker" ] || fallar_docker "buscar docker-ce $version_docker en el repositorio"
  containerd="$(version_apt containerd.io "$version_containerd")"
  [ -n "$containerd" ] ||
    fallar_docker "buscar containerd.io $version_containerd en el repositorio"
  compose="$(version_apt docker-compose-plugin "$version_compose")"
  [ -n "$compose" ] ||
    fallar_docker "buscar docker-compose-plugin $version_compose en el repositorio"
  # Se publican con docker-ce; si el repositorio no ofrece esa versión, sin fijar.
  cli="$(version_apt docker-ce-cli "$version_docker")"
  extras="$(version_apt docker-ce-rootless-extras "$version_docker")"

  apt_get install -y "docker-ce=$docker" "docker-ce-cli${cli:+=$cli}" \
    "containerd.io=$containerd" docker-buildx-plugin \
    "docker-compose-plugin=$compose" "docker-ce-rootless-extras${extras:+=$extras}" ||
    fallar_docker "instalar los paquetes de Docker"
  rm -f "$marca_docker"
}
docker_instalado || instalar_docker

home="$(getent passwd "$DEVKIT_USER" | cut -d: -f6)"
[ -n "$home" ] || fallar "no existe el usuario $DEVKIT_USER; entra una vez por SSH con ese usuario y repite el arranque con: sudo google_metadata_script_runner startup"
# El grupo lo crea el paquete. `runuser` toma los grupos al lanzarse, así que el
# alta vale en este mismo arranque.
case " $(id -nG "$DEVKIT_USER") " in
  *" docker "*) ;;
  *) usermod -aG docker "$DEVKIT_USER" ||
    fallar "no se pudo agregar a $DEVKIT_USER al grupo docker" ;;
esac
devkit="$home/.devkit/bin/devkit"

# El token de Bitwarden es el único paso manual (DEVKIT-530). Sin él, devkit
# arranca en «modo sin secretos»: se avisa y se sigue. No se lee el archivo.
token="$home/.devkit/bws-token"
[ -s "$token" ] ||
  echo "devkit-startup: $token falta o está vacío y devkit arranca sin secretos; escribe el token ahí y corre: $devkit stop $DEVKIT_PROJECT && $devkit up $DEVKIT_PROJECT" >&2

# `devkit` en el PATH de las sesiones interactivas (DEVKIT-616): si el
# `.bashrc` no nombra `.devkit/bin`, se le agrega la línea al final, en un
# renglón propio. Como el usuario, para que el archivo siga siendo suyo. `$HOME`
# y `$PATH` van sin expandir: los resuelve cada sesión.
linea_path='export PATH="$HOME/.devkit/bin:$PATH"'
runuser -u "$DEVKIT_USER" -- sh -c '
  grep -qF .devkit/bin "$1" 2>/dev/null && exit 0
  [ ! -s "$1" ] || [ -z "$(tail -c 1 "$1")" ] || echo >> "$1" || exit 1
  printf "%s\n" "$2" >> "$1"' sh "$home/.bashrc" "$linea_path" ||
  echo "devkit-startup: no se pudo poner devkit en el PATH; para hacerlo a mano corre como $DEVKIT_USER: printf '\n%s\n' '$linea_path' >> $home/.bashrc" >&2

# Proyecto devkit (DEVKIT-529): si falta, se instala con lo que declara
# Terraform. La marca queda desde que este script va a crear `devkit.env` hasta
# que le pone el repositorio: sin ella, un corte entre ambos pasos dejaría el de
# ejemplo para siempre. Un `devkit.env` que ya estaba es del humano.
proyecto="$home/.devkit/$DEVKIT_PROJECT"
marca_proyecto="${DEVKIT_RAIZ:-}/var/lib/devkit-proyecto-$DEVKIT_PROJECT.pendiente"

# `devkit.env` es de lo último que escribe el instalador: que exista solo el
# directorio no dice que haya terminado.
archivos_del_proyecto() {
  [ -f "$proyecto/devkit.env" ] && [ -f "$proyecto/compose.yaml" ] && [ -x "$devkit" ]
}

# Con la marca puesta, la instalación pudo terminarse a mano (como
# `instalacion_completa` con Docker). `.env` es lo último que escribe el
# instalador, y un `DEVKIT_REPO` igual al de ejemplo es que nadie lo cambió.
proyecto_completo() {
  local repo ejemplo
  archivos_del_proyecto && [ -f "$proyecto/.env" ] && [ -s "$proyecto/.env" ] ||
    return 1
  repo="$(sed -n 's/^DEVKIT_REPO=//p' "$proyecto/devkit.env")"
  ejemplo="$(sed -n 's/^DEVKIT_REPO=//p' "$proyecto/template/devkit.env.example")"
  [ -n "$repo" ] && { [ "$repo" != "$ejemplo" ] || [ "$repo" = "$DEVKIT_REPO" ]; }
}

fallar_proyecto() {
  fallar "no se pudo instalar el proyecto $DEVKIT_PROJECT, falló al $1; el próximo arranque reintenta"
}

instalar_proyecto() {
  local url=https://raw.githubusercontent.com/byroncz/dotfiles/main/new-project.sh
  local origen=(--version "$DEVKIT_VERSION")
  local instalador
  [ "$DEVKIT_VERSION" != dev ] || origen=(--ref main)

  # Un corte mientras el instalador escribía `devkit.env` lo deja vacío o a
  # medias, y el instalador no rehace uno que existe. Con la marca puesta es de
  # este script: se borra para que nazca completo.
  if [ -e "$marca_proyecto" ] && [ -f "$proyecto/devkit.env" ] &&
     ! grep -q '^DEVKIT_REPO=' "$proyecto/devkit.env"; then
    rm -f "$proyecto/devkit.env" || fallar_proyecto "borrar el devkit.env incompleto"
  fi
  if [ ! -f "$proyecto/devkit.env" ]; then
    mkdir -p "${marca_proyecto%/*}" && : > "$marca_proyecto" ||
      fallar_proyecto "anotar la instalación pendiente"
  fi
  # A una variable y no `curl | sh`: el pipe ocultaría una descarga fallida.
  instalador="$(curl -fsSL --max-time 60 "$url")" ||
    fallar_proyecto "descargar new-project.sh"
  printf '%s\n' "$instalador" |
    runuser -u "$DEVKIT_USER" -- env HOME="$home" \
      sh -s -- "$DEVKIT_PROJECT" "${origen[@]}" &&
    archivos_del_proyecto || fallar_proyecto "correr new-project.sh"

  [ -e "$marca_proyecto" ] || return 0
  # Como el usuario, dueño del archivo. La URL va como argumento: dentro de un
  # `sed`, sus caracteres se leerían como parte de la expresión. Se escribe
  # aparte y se renombra: un corte no puede dejarlo vacío ni a medias.
  runuser -u "$DEVKIT_USER" -- sh -c '
    resto="$(grep -v "^DEVKIT_REPO=" "$1")" || exit 1
    printf "%s\n" "$resto" "DEVKIT_REPO=$2" > "$1.tmp" && mv "$1.tmp" "$1"' \
    sh "$proyecto/devkit.env" "$DEVKIT_REPO" ||
    fallar_proyecto "escribir DEVKIT_REPO en devkit.env"
  rm -f "$marca_proyecto"
}
if [ -e "$marca_proyecto" ] && proyecto_completo; then rm -f "$marca_proyecto"; fi
[ ! -e "$marca_proyecto" ] && archivos_del_proyecto || instalar_proyecto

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
