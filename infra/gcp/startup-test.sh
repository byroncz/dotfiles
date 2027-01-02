#!/usr/bin/env bash
# Prueba de startup.sh sin VM ni Docker: `docker`, `getent`, `runuser`,
# `apt-get`, `curl`, `usermod`, `id` y compañía son dobles que anotan cada
# llamada. `new-project.sh` es el del repo, con una descarga falsa del template.
# Uso: bash infra/gcp/startup-test.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
# startup-guardas-test.sh apunta la prueba a una copia alterada.
startup="${DEVKIT_STARTUP_SH:-$aqui/startup.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home/.devkit/bin" "$tmp/estado" "$tmp/raiz/etc"
export ESTADO="$tmp/estado" CONSULTAS="$tmp/consultas"
echo 'VERSION_CODENAME=trixie' > "$tmp/raiz/etc/os-release"

# EXISTEN: contenedores creados. NET_OPEN: valor con el que nació el proxy.
# PRUNE_SALIDA: código con el que sale `docker image prune`. En $ESTADO:
# `sin-docker` y `sin-compose` hacen fallar al cliente, y `sin-demonio`, a
# `docker info`.
cat > "$tmp/bin/docker" <<'FIN'
#!/usr/bin/env bash
case "$1 ${2:-}" in
  "info ") [ ! -e "$ESTADO/sin-demonio" ] ;;
  "--version ") [ ! -e "$ESTADO/sin-docker" ] ;;
  "compose version") [ ! -e "$ESTADO/sin-docker" ] && [ ! -e "$ESTADO/sin-compose" ] ;;
  "container inspect")
    nombre="${!#}"
    case " $EXISTEN " in *" $nombre "*) ;; *) exit 1 ;; esac
    [ "$3" != -f ] || echo "DEVKIT_NET_OPEN=${NET_OPEN:-0}" ;;
  *) echo "docker $*" >> "$LLAMADAS"
     [ "$1" != image ] || exit "${PRUNE_SALIDA:-0}" ;;
esac
FIN
printf '#!/bin/sh\necho "dev:x:1000:1000::%s:/bin/sh"\n' "$tmp/home" > "$tmp/bin/getent"
# El de `runuser` anota además con qué usuario se toca el `.bashrc`; con
# `$ESTADO/niega-bashrc` rechaza esa llamada y deja pasar las demás.
cat > "$tmp/bin/runuser" <<'FIN'
#!/bin/sh
echo "runuser $*" >> "$CONSULTAS"
case "$*" in
  *"/.bashrc "*)
    echo "$2" >> "$ESTADO/usuario-bashrc"
    [ ! -e "$ESTADO/niega-bashrc" ] || exit 1 ;;
esac
shift 3
exec "$@"
FIN
# El doble de `devkit` anota también el repositorio que ve al levantar.
cat > "$tmp/devkit-doble" <<'FIN'
#!/bin/sh
echo "devkit $*" >> "$LLAMADAS"
grep '^DEVKIT_REPO=' "$HOME/.devkit/$2/devkit.env" > "$ESTADO/repo-al-levantar"
FIN
# El proyecto ya instalado, del que parten los casos que no prueban instalarlo.
proyecto="$tmp/home/.devkit/p"
mkdir -p "$proyecto"
cp "$tmp/devkit-doble" "$tmp/home/.devkit/bin/devkit"
echo 'DEVKIT_REPO=https://github.com/otro/humano.git' > "$proyecto/devkit.env"
: > "$proyecto/compose.yaml"
# Lo que baja `new-project.sh`: un template mínimo con el `devkit.env.example` real.
mkdir -p "$tmp/fuente/dotfiles/devkit/host"
cp "$aqui/../../devkit/devkit.env.example" "$tmp/fuente/dotfiles/devkit/"
cp "$tmp/devkit-doble" "$tmp/fuente/dotfiles/devkit/host/devkit.sh"
: > "$tmp/fuente/dotfiles/devkit/compose.yaml"
tar -czf "$tmp/template.tar.gz" -C "$tmp/fuente" dotfiles
export INSTALADOR="$aqui/../../new-project.sh" TARBALL="$tmp/template.tar.gz"
# Lo que declara Terraform; el repositorio difiere del de ejemplo.
export DEVKIT_VERSION=1.2.3 DEVKIT_REPO='https://github.com/acme/datos.git?a=1&b=|2'
# `systemctl` se anota aparte: no es parte de levantar los contenedores. El
# reinicio de Docker se anota además con ellos, para probar que va antes.
printf '#!/bin/sh\necho "$*" >> "%s"\n[ "$*" != "restart docker" ] || echo "systemctl $*" >> "$LLAMADAS"\n' \
  "$tmp/systemctl" > "$tmp/bin/systemctl"
# Dobles de la instalación (DEVKIT-527). APT_FALLA: `update`, `install` (falla
# sin instalar nada) o `a-medias` (deja los clientes puestos, sin `docker-ce`, y
# falla). En $ESTADO: `sin-docker-ce`, y `sin-configurar` (`dpkg --audit` avisa).
# APT_CANDADO: números de los `update` que fallan, como con el candado tomado.
cat > "$tmp/bin/apt-get" <<'FIN'
#!/usr/bin/env bash
echo "apt-get $*" >> "$LLAMADAS"
[ "${DEBIAN_FRONTEND:-}" = noninteractive ] || exit 9
case "$*" in
  *" update")
    echo . >> "$ESTADO/updates"
    case " ${APT_CANDADO:-} " in *" $(grep -c . "$ESTADO/updates") "*) exit 100 ;; esac
    [ "${APT_FALLA:-}" != update ] || exit 100 ;;
  *docker-ce=*)
    [ "${APT_FALLA:-}" != install ] || exit 100
    rm -f "$ESTADO/sin-docker" "$ESTADO/sin-compose"
    [ "${APT_FALLA:-}" != a-medias ] || { : > "$ESTADO/sin-docker-ce"; exit 100; }
    rm -f "$ESTADO/sin-docker-ce" "$ESTADO/sin-configurar" ;;
esac
FIN
# Como el repositorio real, ofrece además versiones más nuevas y más viejas.
# SIN_CLI: docker-ce-cli no publica la versión fijada.
cat > "$tmp/bin/apt-cache" <<'FIN'
#!/usr/bin/env bash
echo "apt-cache $*" >> "$CONSULTAS"
case "$2" in
  containerd.io) epoca= versiones="2.5.0 2.4.3 2.4.2" ;;
  docker-compose-plugin) epoca= versiones="5.9.0 5.8.1 5.8.0" ;;
  *) epoca=5: versiones="29.11.0 29.10.20 29.10.2 29.10.1" ;;
esac
[ "$2" != docker-ce-cli ] || [ -z "${SIN_CLI:-}" ] || versiones=29.11.0
for v in $versiones; do
  echo " $2 | $epoca$v-1~debian.13~trixie | https://download.docker.com/linux/debian trixie/stable arm64 Packages"
done
FIN
# CURL_FALLA: sale como sin red; con la llave, deja además el archivo a medias.
# TARBALL_FALLA: falla la descarga del template que pide `new-project.sh`.
cat > "$tmp/bin/curl" <<'FIN'
#!/usr/bin/env bash
echo "curl $*" >> "$LLAMADAS"
case "${!#}" in
  */new-project.sh) [ -n "${CURL_FALLA:-}" ] || cat "$INSTALADOR" ;;
  *.tar.gz) [ -z "${TARBALL_FALLA:-}" ] || exit 22; cat "$TARBALL" ;;
  *) echo "llave" > "${!#}" ;;
esac
[ -z "${CURL_FALLA:-}" ] || exit 6
FIN
cat > "$tmp/bin/dpkg" <<'FIN'
#!/bin/sh
[ "$1" != --print-architecture ] || { echo arm64; exit 0; }
echo "dpkg $*" >> "$LLAMADAS"
[ "$1" != --audit ] || [ ! -e "$ESTADO/sin-configurar" ] || echo "a medio configurar"
FIN
cat > "$tmp/bin/dpkg-query" <<'FIN'
#!/bin/sh
[ -e "$ESTADO/sin-docker-ce" ] && echo not-installed || echo installed
FIN
# `$ESTADO/sin-grupo`: el usuario todavía no está en `docker`.
cat > "$tmp/bin/id" <<'FIN'
#!/bin/sh
echo "id $*" >> "$CONSULTAS"
[ -e "$ESTADO/sin-grupo" ] && echo "dev sudo docker-x" || echo "dev sudo docker"
FIN
cat > "$tmp/bin/usermod" <<'FIN'
#!/bin/sh
echo "usermod $*" >> "$LLAMADAS"
rm -f "$ESTADO/sin-grupo"
FIN
printf '#!/bin/sh\necho "sleep $*" >> "$CONSULTAS"\n' > "$tmp/bin/sleep"
chmod +x "$tmp/bin/"* "$tmp/home/.devkit/bin/devkit" "$tmp/fuente/dotfiles/devkit/host/devkit.sh"
apagado_b64="$(base64 < "$aqui/apagado.sh" | tr -d '\n')"

fallos=0
caso() {  # caso <nombre> <contenedores que existen> <net_open> <llamadas esperadas>
  : > "$tmp/llamadas"
  if ! PATH="$tmp/bin:$PATH" LLAMADAS="$tmp/llamadas" EXISTEN="$2" NET_OPEN="$3" \
       DEVKIT_USER=dev DEVKIT_PROJECT=p DEVKIT_RAIZ="$tmp/raiz" \
       DEVKIT_APAGADO_B64="$apagado_b64" bash "$startup" >"$tmp/salida" 2>&1; then
    echo "FALLA $1: salió con error"; cat "$tmp/salida"; fallos=1; return
  fi
  if [ "$(cat "$tmp/llamadas")" = "$4" ]; then
    echo "ok    $1"
  else
    echo "FALLA $1"; diff <(printf '%s\n' "$4") "$tmp/llamadas"; fallos=1
  fi
}

recrear_proxy="docker compose --project-directory $tmp/home/.devkit/p up -d --no-deps --force-recreate proxy"
# La limpieza de imágenes (DEVKIT-526) va en todo arranque que llega a Docker.
# La llamada es exacta: sin `-a`, sin `--all` y sin `docker system prune`.
limpiar="docker image prune -f"
levantar="$limpiar
devkit up p"
comprobar() {  # comprobar <nombre> <comando>...
  local nombre="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "ok    $nombre"; else echo "FALLA $nombre"; fallos=1; fi
}
daemon="$tmp/raiz/etc/docker/daemon.json"
cat > "$tmp/daemon-esperado" <<'FIN'
{
  "builder": {
    "gc": {
      "enabled": true,
      "defaultKeepStorage": "512MB"
    }
  }
}
FIN

# El primer arranque escribe daemon.json (DEVKIT-525); el segundo no lo toca.
caso "primer arranque: reinicia Docker antes de docker start" "devkit-p devkit-p-proxy" 0 \
  "systemctl restart docker
$limpiar
docker start devkit-p-proxy
docker start devkit-p"
comprobar "caché: crea daemon.json" cmp "$tmp/daemon-esperado" "$daemon"
touch -t 200001010000 "$daemon"
touch -t 200001020000 "$tmp/ref"
caso "los dos existen: solo docker start" "devkit-p devkit-p-proxy" 0 \
  "$limpiar
docker start devkit-p-proxy
docker start devkit-p"
sin_reescribir() { [ ! "$daemon" -nt "$tmp/ref" ]; }
comprobar "caché: el segundo arranque no reescribe daemon.json" sin_reescribir
un_reinicio() { [ "$(grep -cx 'restart docker' "$tmp/systemctl")" = 1 ]; }
comprobar "caché: reinicia Docker una sola vez" un_reinicio
caso "no existen: devkit up" "" 0 "$levantar"
caso "solo el proxy: devkit up" "devkit-p-proxy" 0 "$levantar"
caso "falta el proxy: se recrea solo el proxy" "devkit-p" 0 \
  "$limpiar
$recrear_proxy
docker start devkit-p"
caso "proxy en net-open: se recrea cerrado" "devkit-p devkit-p-proxy" 1 \
  "$limpiar
$recrear_proxy
docker start devkit-p"

# Si la limpieza falla, avisa y levanta los contenedores igual, por los dos
# caminos.
avisa_limpieza() {
  comprobar "$1: avisa en el log" \
    grep -q '^devkit-startup: no se pudieron limpiar las imágenes' "$tmp/salida"
}
PRUNE_SALIDA=1 caso "falla la limpieza con dev creado: levanta igual" "devkit-p devkit-p-proxy" 0 \
  "$limpiar
docker start devkit-p-proxy
docker start devkit-p"
avisa_limpieza "falla la limpieza con dev creado"
PRUNE_SALIDA=1 caso "falla la limpieza sin dev: devkit up igual" "" 0 "$levantar"
avisa_limpieza "falla la limpieza sin dev"

# Token de Bitwarden (DEVKIT-530): sin él se avisa y se levanta igual, por los
# dos caminos; con él no hay aviso.
token="$tmp/home/.devkit/bws-token"
arriba="$limpiar
docker start devkit-p-proxy
docker start devkit-p"
aviso_token="devkit-startup: $token falta o está vacío y devkit arranca sin secretos; escribe el token ahí y corre: $tmp/home/.devkit/bin/devkit stop p && $tmp/home/.devkit/bin/devkit up p"
con_aviso() { grep -qxF "$aviso_token" "$tmp/salida"; }
sin_aviso_token() { ! grep -qF bws-token "$tmp/salida"; }
for estado in "sin token" "token vacío"; do
  rm -f "$token"
  [ "$estado" = "sin token" ] || : > "$token"
  caso "$estado, dev creado: levanta igual" "devkit-p devkit-p-proxy" 0 "$arriba"
  comprobar "$estado, dev creado: avisa en el log" con_aviso
  caso "$estado, sin dev: devkit up igual" "" 0 "$levantar"
  comprobar "$estado, sin dev: avisa en el log" con_aviso
done
echo token-de-prueba > "$token"
caso "con token, dev creado: levanta" "devkit-p devkit-p-proxy" 0 "$arriba"
comprobar "con token, dev creado: no avisa" sin_aviso_token
caso "con token, sin dev: devkit up" "" 0 "$levantar"
comprobar "con token, sin dev: no avisa" sin_aviso_token
rm -f "$token"

# `devkit` en el PATH (DEVKIT-616): una línea al final del `.bashrc`, por los dos
# finales del arranque. Se compara el archivo byte a byte.
bashrc="$tmp/home/.bashrc"
linea_path='export PATH="$HOME/.devkit/bin:$PATH"'
bashrc_es() { printf '%s\n' "$@" | cmp - "$bashrc"; }

rm -f "$bashrc" "$ESTADO/usuario-bashrc"
caso "sin .bashrc, dev creado: levanta" "devkit-p devkit-p-proxy" 0 "$arriba"
comprobar "sin .bashrc: nace con la línea, sin expandir" bashrc_es "$linea_path"
comprobar "sin .bashrc: se escribe como el usuario" \
  test "$(cat "$ESTADO/usuario-bashrc")" = dev
caso "segundo arranque: levanta" "devkit-p devkit-p-proxy" 0 "$arriba"
caso "tercer arranque: levanta" "" 0 "$levantar"
comprobar "tres arranques: una sola línea" \
  test "$(grep -c '\.devkit/bin' "$bashrc")" = 1

printf '# mío\nalias ll="ls -l"' > "$bashrc"
caso ".bashrc sin salto de línea final, sin dev: devkit up" "" 0 "$levantar"
comprobar ".bashrc sin salto de línea final: conserva lo que había" \
  bashrc_es '# mío' 'alias ll="ls -l"' "$linea_path"

printf '# mío\n' > "$bashrc"
caso ".bashrc con salto de línea final: arranca" "" 0 "$levantar"
comprobar ".bashrc con salto de línea final: sin renglón vacío de más" \
  bashrc_es '# mío' "$linea_path"

# La línea que imprime el instalador y otra forma de nombrar la carpeta. Sin
# salto de línea final: tampoco se agrega.
for ya in "$linea_path" 'PATH=$PATH:~/.devkit/bin'; do
  printf '# mío\n%s' "$ya" > "$bashrc"
  cp "$bashrc" "$tmp/antes"
  caso "ya nombra .devkit/bin ($ya): arranca" "" 0 "$levantar"
  comprobar "ya nombra .devkit/bin ($ya): queda igual" cmp "$tmp/antes" "$bashrc"
done

# Root no escribe: si `runuser` rechaza la llamada, el archivo no cambia.
printf '# mío\n' > "$bashrc"
: > "$ESTADO/niega-bashrc"
caso "runuser rechaza la escritura: arranca igual" "" 0 "$levantar"
comprobar "runuser rechaza la escritura: el archivo queda igual" bashrc_es '# mío'
rm -f "$ESTADO/niega-bashrc"

# Sin poder escribir: `.bashrc` es un directorio. El comando del aviso, con el
# archivo ya reparado, tiene que poner la línea en un renglón propio.
aviso_path="devkit-startup: no se pudo poner devkit en el PATH; para hacerlo a mano corre como dev: "
avisa_path() { grep -q "^$aviso_path" "$tmp/salida"; }
rm -f "$bashrc"
mkdir "$bashrc"
caso "no puede escribir .bashrc, dev creado: levanta igual" "devkit-p devkit-p-proxy" 0 "$arriba"
comprobar "no puede escribir .bashrc, dev creado: avisa en el log" avisa_path
caso "no puede escribir .bashrc, sin dev: devkit up igual" "" 0 "$levantar"
comprobar "no puede escribir .bashrc, sin dev: avisa en el log" avisa_path
rmdir "$bashrc"
printf '# mío' > "$bashrc"
sed -n "s|^$aviso_path||p" "$tmp/salida" > "$tmp/a-mano"
sh "$tmp/a-mano"
comprobar "el comando del aviso pone la línea" bashrc_es '# mío' "$linea_path"

raiz="$tmp/raiz"
timer="$raiz/etc/systemd/system/devkit-apagado.timer"
conf="$raiz/etc/default/devkit-apagado"
comprobar "apagado: instala el script tal cual" cmp "$aqui/apagado.sh" "$raiz/usr/local/sbin/devkit-apagado"
comprobar "apagado: el script queda ejecutable" test -x "$raiz/usr/local/sbin/devkit-apagado"
comprobar "apagado: el servicio lleva el proyecto" \
  grep -qx 'Environment=DEVKIT_PROJECT=p' "$raiz/etc/systemd/system/devkit-apagado.service"
sin_valores() { ! grep -q '^DEVKIT_' "$conf"; }
comprobar "apagado: nace sin fijar valores" sin_valores
comprobar "apagado: cada 5 minutos por defecto" grep -qx 'OnUnitActiveSec=5min' "$timer"
comprobar "apagado: activa el temporizador" grep -qx 'restart devkit-apagado.timer' "$tmp/systemctl"

printf 'DEVKIT_APAGADO=off\nDEVKIT_APAGADO_MINUTOS=12\n' > "$conf"
caso "con configuración propia: arranca igual" "" 0 "$levantar"
comprobar "apagado: no pisa la configuración" grep -qx 'DEVKIT_APAGADO=off' "$conf"
comprobar "apagado: respeta el intervalo" grep -qx 'OnUnitActiveSec=12min' "$timer"

# VM ya desplegada (DEVKIT-514). Para saber cuántas lecturas pide se corre el
# apagado instalado, con un devkit ocioso y sin apagar nada.
mkdir -p "$tmp/ocioso"
printf '#!/bin/sh\n[ "$1" != exec ] || echo "ocioso: sin trabajo"\n' > "$tmp/ocioso/docker"
printf '#!/bin/sh\nshift\nexec "$@"\n' > "$tmp/ocioso/timeout"
printf '#!/bin/sh\nexit 0\n' > "$tmp/ocioso/shutdown"
chmod +x "$tmp/ocioso/"*
usa_lecturas() {  # usa_lecturas <n>: la primera lectura ociosa dice "1 de <n>"
  rm -f "$tmp/lecturas"
  PATH="$tmp/ocioso:$PATH" DEVKIT_APAGADO_CONF="$conf" DEVKIT_APAGADO_ESTADO="$tmp/lecturas" \
    bash "$raiz/usr/local/sbin/devkit-apagado" | grep -q "lectura 1 de $1\$"
}
# El archivo de DEVKIT-460, tal cual (git show b3005fa:infra/gcp/startup.sh).
cat > "$tmp/conf-460" <<'FIN'
# Apagado automático de la VM de devkit (ver infra/gcp/README.md).
# on apaga la VM cuando no hay trabajo; cualquier otro valor lo desactiva.
DEVKIT_APAGADO=on
# Lecturas ociosas seguidas antes de apagar (mínimo 2).
DEVKIT_APAGADO_LECTURAS=3
# Minutos entre lecturas. Para aplicar un cambio:
# sudo google_metadata_script_runner startup
DEVKIT_APAGADO_MINUTOS=5
FIN
desplegada() {  # desplegada <expresión sed>: VM aún sin revisar, con ese archivo
  rm -f "$raiz/var/lib/devkit-apagado.conf-revisada"
  sed "$1" "$tmp/conf-460" > "$conf"
  cp "$conf" "$tmp/antes"
}

desplegada ''
comprobar "desplegada: antes usa 3 lecturas" usa_lecturas 3
caso "desplegada sin editar: arranca" "" 0 "$levantar"
comprobar "desplegada sin editar: pasa a 2 lecturas" usa_lecturas 2
comprobar "desplegada sin editar: ya no fija valores" sin_valores

for ajuste in 's/^DEVKIT_APAGADO=on/DEVKIT_APAGADO=off/' 's/LECTURAS=3/LECTURAS=4/' \
  's/LECTURAS=3/LECTURAS=2/' 's/MINUTOS=5/MINUTOS=10/'; do
  desplegada "$ajuste"
  caso "ajuste $ajuste: arranca" "" 0 "$levantar"
  comprobar "ajuste $ajuste: el archivo queda igual" cmp "$tmp/antes" "$conf"
done

# Volver a 3 después de la actualización: editando el archivo nuevo o reponiendo
# entero el viejo.
desplegada ''
caso "actualizada: arranca" "" 0 "$levantar"
sed 's/^#DEVKIT_APAGADO_LECTURAS=2$/DEVKIT_APAGADO_LECTURAS=3/' "$conf" > "$tmp/antes"
cp "$tmp/antes" "$conf"
caso "vuelve a 3: arranca" "" 0 "$levantar"
caso "vuelve a 3: segundo arranque" "" 0 "$levantar"
comprobar "vuelve a 3: el archivo queda igual" cmp "$tmp/antes" "$conf"
comprobar "vuelve a 3: usa 3 lecturas" usa_lecturas 3
cp "$tmp/conf-460" "$conf"
caso "repone el archivo viejo: arranca" "" 0 "$levantar"
comprobar "repone el archivo viejo: queda igual" cmp "$tmp/conf-460" "$conf"

# Un daemon.json ajeno no se toca. Si ya trae el tope, tampoco se avisa.
sin_reinicio() { ! grep -qx 'restart docker' "$tmp/systemctl"; }
printf '{"data-root": "/datos", "builder": {"gc": {"defaultKeepStorage": "2GB"}}}\n' > "$daemon"
cp "$daemon" "$tmp/antes"
: > "$tmp/systemctl"
caso "daemon.json ajeno con el tope: arranca" "" 0 "$levantar"
comprobar "daemon.json ajeno con el tope: queda igual" cmp "$tmp/antes" "$daemon"
sin_aviso() { ! grep -q 'debe incluir este bloque' "$tmp/salida"; }
comprobar "daemon.json ajeno con el tope: no avisa" sin_aviso
comprobar "daemon.json ajeno con el tope: no reinicia Docker" sin_reinicio

printf '{"data-root": "/datos"}\n' > "$daemon"
cp "$daemon" "$tmp/antes"
: > "$tmp/systemctl"
caso "daemon.json ajeno: arranca" "" 0 "$levantar"
comprobar "daemon.json ajeno: queda igual" cmp "$tmp/antes" "$daemon"
comprobar "daemon.json ajeno: avisa qué bloque falta" \
  grep -q '"defaultKeepStorage": "512MB"' "$tmp/salida"
comprobar "daemon.json ajeno: el aviso sale en el log" \
  grep -q '^devkit-startup: .*debe incluir este bloque' "$tmp/salida"
comprobar "daemon.json ajeno: no reinicia Docker" sin_reinicio

# Sin poder escribirlo: /etc/docker es un archivo.
rm -rf "$raiz/etc/docker"
: > "$raiz/etc/docker"
caso "no puede escribir daemon.json: arranca igual" "" 0 "$levantar"
comprobar "no puede escribir daemon.json: avisa" \
  grep -q 'no se pudo configurar la caché' "$tmp/salida"
rm -f "$raiz/etc/docker"

# daemon.json se escribe aunque el arranque falle después. Cada caso parte de
# una VM sin él.
falla_con_daemon() {  # falla_con_daemon <nombre> <PATH> <mensaje del fallo>
  rm -rf "$raiz/etc/docker"
  : > "$tmp/systemctl"
  : > "$tmp/llamadas"
  if PATH="$2" LLAMADAS="$tmp/llamadas" EXISTEN="" DEVKIT_DOCKER_WAIT=0 \
       DEVKIT_USER=dev DEVKIT_PROJECT=p DEVKIT_RAIZ="$raiz" \
       DEVKIT_APAGADO_B64="$apagado_b64" "$BASH" "$startup" >"$tmp/salida" 2>&1; then
    echo "FALLA $1: debía salir con error"; fallos=1; return
  fi
  comprobar "$1: falla por lo esperado" grep -q "$3" "$tmp/salida"
  comprobar "$1: daemon.json queda escrito" cmp "$tmp/daemon-esperado" "$daemon"
}

mkdir -p "$tmp/sin-usuario"
printf '#!/bin/sh\nexit 2\n' > "$tmp/sin-usuario/getent"
chmod +x "$tmp/sin-usuario/getent"
falla_con_daemon "sin usuario" "$tmp/sin-usuario:$tmp/bin:$PATH" 'no existe el usuario'

# Sin Docker instalado: un PATH con solo lo que startup.sh usa y sin `apt-get`.
# Falla al instalar, así que prueba también que daemon.json se escribe antes.
mkdir -p "$tmp/sin-docker"
for c in base64 cat chmod cmp cut mkdir mv; do
  ln -s "$(command -v "$c")" "$tmp/sin-docker/$c"
done
cp "$tmp/bin/getent" "$tmp/bin/systemctl" "$tmp/bin/sleep" "$tmp/sin-docker/"
falla_con_daemon "sin Docker" "$tmp/sin-docker" 'no se pudo instalar Docker'
comprobar "sin Docker: no reinicia nada" sin_reinicio
rm -f "$raiz/var/lib/devkit-docker.pendiente"

: > "$ESTADO/sin-demonio"
falla_con_daemon "sin demonio" "$tmp/bin:$PATH" 'Docker no respondió'
rm -f "$ESTADO/sin-demonio"

# Instalación de Docker (DEVKIT-527).
apt="apt-get -o DPkg::Lock::Timeout=600"
actualizar="$apt -o APT::Update::Error-Mode=any update"
llave="$raiz/etc/apt/keyrings/docker.asc"
lista="$raiz/etc/apt/sources.list.d/docker.sources"
marca="$raiz/var/lib/devkit-docker.pendiente"
sufijo='-1~debian.13~trixie'
paquetes="docker-ce=5:29.10.2$sufijo docker-ce-cli=5:29.10.2$sufijo containerd.io=2.4.3$sufijo docker-buildx-plugin docker-compose-plugin=5.8.1$sufijo docker-ce-rootless-extras=5:29.10.2$sufijo"
instalar="dpkg --configure -a
$actualizar
$apt install -y ca-certificates curl
curl -fsSL --max-time 60 https://download.docker.com/linux/debian/gpg -o $llave.tmp
$actualizar
$apt install -y $paquetes"
alta="usermod -aG docker dev"
vm_nueva() {  # vm_nueva <estado>...: sin repositorio, marca ni estado anterior
  rm -rf "$ESTADO" "$raiz/etc/apt" "$marca"
  mkdir -p "$ESTADO"
  local e
  for e in "$@"; do : > "$ESTADO/$e"; done
}

vm_nueva sin-docker sin-grupo
caso "sin Docker: instala las versiones fijadas y da el alta" "" 0 "$instalar
$alta
$levantar"
printf '%s\n' 'Types: deb' 'URIs: https://download.docker.com/linux/debian' \
  'Suites: trixie' 'Components: stable' 'Architectures: arm64' \
  'Signed-By: /etc/apt/keyrings/docker.asc' > "$tmp/lista-esperada"
comprobar "sin Docker: escribe la lista de apt" cmp "$tmp/lista-esperada" "$lista"
comprobar "sin Docker: deja la llave" grep -qx llave "$llave"
comprobar "sin Docker: no deja la marca" test ! -e "$marca"
: > "$CONSULTAS"
caso "ya instalado y en el grupo: ni apt-get, ni usermod, ni descargas" "" 0 "$levantar"
sin_apt_cache() { ! grep -q '^apt-cache' "$CONSULTAS"; }
comprobar "ya instalado: no consulta versiones" sin_apt_cache
comprobar "ya instalado: pregunta los grupos del usuario" grep -qx 'id -nG dev' "$CONSULTAS"

vm_nueva sin-compose
caso "sin el plugin compose: instala" "" 0 "$instalar
$levantar"

vm_nueva sin-grupo
caso "instalado y fuera del grupo: solo usermod" "" 0 "$alta
$levantar"

vm_nueva sin-docker
SIN_CLI=1 caso "cli sin esa versión: va sin fijar" "" 0 \
  "${instalar/docker-ce-cli=5:29.10.2$sufijo/docker-ce-cli}
$levantar"

# Sin usuario todavía: instala igual y dice cómo seguir.
vm_nueva sin-docker
falla_con_daemon "sin Docker ni usuario" "$tmp/sin-usuario:$tmp/bin:$PATH" \
  'no existe el usuario dev; .*sudo google_metadata_script_runner startup'
# El reinicio es por daemon.json: el doble de `docker` siempre está en el PATH.
comprobar "sin Docker ni usuario: instala igual" \
  test "$(cat "$tmp/llamadas")" = "systemctl restart docker
$instalar"

# Un fallo dice el paso, deja el apagado instalado y el siguiente arranque
# termina bien.
falla_instalando() {  # falla_instalando <nombre> <paso>; las variables van antes
  rm -rf "$raiz/usr" "$raiz/etc/systemd"
  : > "$tmp/llamadas"
  if PATH="$tmp/bin:$PATH" LLAMADAS="$tmp/llamadas" EXISTEN="" DEVKIT_USER=dev \
       DEVKIT_PROJECT=p DEVKIT_RAIZ="$raiz" DEVKIT_APAGADO_B64="$apagado_b64" \
       bash "$startup" >"$tmp/salida" 2>&1; then
    echo "FALLA $1: debía salir con error"; fallos=1; return
  fi
  comprobar "$1: dice qué paso falló" \
    grep -q "^devkit-startup: no se pudo instalar Docker, falló al $2" "$tmp/salida"
  comprobar "$1: el apagado queda instalado" test -x "$raiz/usr/local/sbin/devkit-apagado"
  comprobar "$1: y su temporizador" test -f "$timer"
}

vm_nueva sin-docker
APT_FALLA=update falla_instalando "falla apt-get update" 'actualizar los índices'
comprobar "falla apt-get update: lo intenta 5 veces" \
  test "$(grep -c ' update$' "$tmp/llamadas")" = 5
caso "falla apt-get update: el reintento termina bien" "" 0 "$instalar
$levantar"

# Un candado pasajero en cualquiera de los dos `update` se resuelve sin reiniciar.
vm_nueva sin-docker
repetido="$actualizar
$actualizar"
APT_CANDADO="1 3" caso "update con el candado tomado: repite y termina" "" 0 \
  "${instalar//"$actualizar"/$repetido}
$levantar"

vm_nueva sin-docker
CURL_FALLA=1 falla_instalando "sin red para la llave" 'descargar la llave'
comprobar "sin red para la llave: no deja llave a medias" test ! -e "$llave"
comprobar "sin red para la llave: no escribe la lista" test ! -e "$lista"
caso "sin red para la llave: el reintento termina bien" "" 0 "$instalar
$levantar"

vm_nueva sin-docker
APT_FALLA=install falla_instalando "falla la instalación" 'instalar los paquetes'
caso "falla la instalación: el reintento termina bien" "" 0 "$instalar
$levantar"

# Los clientes ya responden pero la instalación no terminó: la marca la repite.
vm_nueva sin-docker
APT_FALLA=a-medias falla_instalando "instalación a medias" 'instalar los paquetes'
caso "instalación a medias: el reintento la termina" "" 0 "$instalar
$levantar"

# La marca con un paquete sin configurar también repite la instalación.
auditar="dpkg --configure -a
dpkg --audit"
vm_nueva sin-configurar
: > "$marca"
caso "paquete sin configurar: el reintento instala" "" 0 "${instalar/dpkg --configure -a/$auditar}
$levantar"

# Falló y alguien instaló Docker a mano: no se piden las versiones fijadas.
vm_nueva sin-docker
APT_FALLA=install falla_instalando "falla y se instala a mano" 'instalar los paquetes'
rm -f "$ESTADO/sin-docker"
caso "instalado a mano tras un fallo: no llama a apt-get" "" 0 "$auditar
$levantar"
comprobar "instalado a mano tras un fallo: quita la marca" test ! -e "$marca"
vm_nueva

# Instalación del proyecto (DEVKIT-529).
marca_p="$raiz/var/lib/devkit-proyecto-p.pendiente"
bajar="curl -fsSL --max-time 60 https://raw.githubusercontent.com/byroncz/dotfiles/main/new-project.sh"
etiqueta="curl -fsSL https://github.com/byroncz/dotfiles/archive/refs/tags/v1.2.3.tar.gz"
rama="curl -fsSL https://github.com/byroncz/dotfiles/archive/refs/heads/main.tar.gz"
instalar_p="$bajar
$etiqueta
$levantar"
sin_proyecto() { rm -rf "$tmp/home/.devkit" "$marca_p"; : > "$CONSULTAS"; }
como_usuario() {  # como_usuario <argumentos de new-project.sh>
  grep -qx "runuser -u dev -- env HOME=$tmp/home sh -s -- $1" "$CONSULTAS"
}
repo_declarado() {  # repo_declarado <archivo>
  [ "$(grep '^DEVKIT_REPO=' "$1")" = "DEVKIT_REPO=$DEVKIT_REPO" ]
}

sin_proyecto
caso "sin proyecto: instala la versión declarada y levanta" "" 0 "$instalar_p"
comprobar "sin proyecto: corre como el usuario con --version" como_usuario 'p --version 1.2.3'
comprobar "sin proyecto: devkit.env tiene el repositorio declarado" repo_declarado "$proyecto/devkit.env"
comprobar "sin proyecto: ya lo tenía al levantar" repo_declarado "$ESTADO/repo-al-levantar"
comprobar "sin proyecto: conserva el resto de devkit.env" grep -qx 'DEVKIT_PROJECT=p' "$proyecto/devkit.env"
comprobar "sin proyecto: no deja la marca" test ! -e "$marca_p"

sin_proyecto
DEVKIT_VERSION=dev caso "dev: instala desde main" "" 0 "$bajar
$rama
$levantar"
comprobar "dev: corre con --ref main" como_usuario 'p --ref main'
comprobar "dev: devkit.env sigue main" grep -qx 'DEVKIT_REPO_REF=main' "$proyecto/devkit.env"
comprobar "dev: devkit.env tiene el repositorio declarado" repo_declarado "$proyecto/devkit.env"

# Ya instalado: ni descargas ni cambios, aunque Terraform declare otro repo.
cp "$proyecto/devkit.env" "$tmp/antes"
: > "$CONSULTAS"
DEVKIT_REPO=https://github.com/acme/nuevo.git \
  caso "ya instalado: no descarga nada" "" 0 "$levantar"
comprobar "ya instalado: devkit.env queda igual" cmp "$tmp/antes" "$proyecto/devkit.env"
no_instala() { ! grep -q ' sh -s ' "$CONSULTAS"; }
comprobar "ya instalado: no llama a new-project.sh" no_instala

# Falta una pieza: reinstala, y el `devkit.env` que ya estaba no se toca.
for pieza in "$proyecto/compose.yaml" "$tmp/home/.devkit/bin/devkit"; do
  rm "$pieza"
  caso "sin ${pieza##*/}: reinstala" "" 0 "$instalar_p"
  comprobar "sin ${pieza##*/}: devkit.env queda igual" cmp "$tmp/antes" "$proyecto/devkit.env"
done
rm "$proyecto/devkit.env"
caso "sin devkit.env: reinstala" "" 0 "$instalar_p"
comprobar "sin devkit.env: nace con el repositorio declarado" repo_declarado "$proyecto/devkit.env"

falla_proyecto() {  # falla_proyecto <nombre> <paso>; las variables van antes
  : > "$tmp/llamadas"
  if PATH="$tmp/bin:$PATH" LLAMADAS="$tmp/llamadas" EXISTEN="" DEVKIT_USER=dev \
       DEVKIT_PROJECT=p DEVKIT_RAIZ="$raiz" DEVKIT_APAGADO_B64="$apagado_b64" \
       bash "$startup" >"$tmp/salida" 2>&1; then
    echo "FALLA $1: debía salir con error"; fallos=1; return
  fi
  comprobar "$1: dice qué paso falló" \
    grep -q "^devkit-startup: no se pudo instalar el proyecto p, falló al $2" "$tmp/salida"
  sin_levantar() { ! grep -q '^devkit up' "$tmp/llamadas"; }
  comprobar "$1: no levanta" sin_levantar
}

sin_proyecto
CURL_FALLA=1 falla_proyecto "falla la descarga del instalador" 'descargar new-project.sh'
caso "falla la descarga del instalador: el reintento termina bien" "" 0 "$instalar_p"
comprobar "falla la descarga del instalador: queda el repositorio" repo_declarado "$proyecto/devkit.env"

sin_proyecto
TARBALL_FALLA=1 falla_proyecto "falla new-project.sh" 'correr new-project.sh'
caso "falla new-project.sh: el reintento termina bien" "" 0 "$instalar_p"
comprobar "falla new-project.sh: queda el repositorio" repo_declarado "$proyecto/devkit.env"

# Falla después de escribir `devkit.env` (`.env` es un directorio): están las
# tres piezas y aun así el siguiente arranque termina el trabajo.
sin_proyecto
mkdir -p "$proyecto/.env"
falla_proyecto "falla tras crear devkit.env" 'correr new-project.sh'
comprobar "falla tras crear devkit.env: devkit.env ya existe" test -f "$proyecto/devkit.env"
rmdir "$proyecto/.env"
caso "falla tras crear devkit.env: el reintento termina bien" "" 0 "$instalar_p"
comprobar "falla tras crear devkit.env: queda el repositorio" repo_declarado "$proyecto/devkit.env"
comprobar "falla tras crear devkit.env: quita la marca" test ! -e "$marca_p"

# Falló y alguien lo instaló a mano, con su propio repositorio: la marca se
# quita sin descargar ni tocar nada.
sin_proyecto
CURL_FALLA=1 falla_proyecto "falla y se instala el proyecto a mano" 'descargar new-project.sh'
PATH="$tmp/bin:$PATH" LLAMADAS="$tmp/llamadas" HOME="$tmp/home" \
  sh "$INSTALADOR" p --version 1.2.3 >"$tmp/salida" 2>&1
sed 's|^DEVKIT_REPO=.*|DEVKIT_REPO=https://github.com/acme/a-mano.git|' \
  "$proyecto/devkit.env" > "$tmp/antes"
cp "$tmp/antes" "$proyecto/devkit.env"
: > "$CONSULTAS"
caso "proyecto a mano tras un fallo: no descarga nada" "" 0 "$levantar"
comprobar "proyecto a mano: devkit.env queda igual" cmp "$tmp/antes" "$proyecto/devkit.env"
comprobar "proyecto a mano: no llama a new-project.sh" no_instala
comprobar "proyecto a mano: quita la marca" test ! -e "$marca_p"

# Corte entre el instalador y la escritura del repositorio: están todas las
# piezas, pero `DEVKIT_REPO` sigue siendo el de ejemplo.
ejemplo="$(grep '^DEVKIT_REPO=' "$aqui/../../devkit/devkit.env.example")"
sed "s|^DEVKIT_REPO=.*|$ejemplo|" "$tmp/antes" > "$proyecto/devkit.env"
: > "$marca_p"
caso "corte antes de escribir el repositorio: reinstala" "" 0 "$instalar_p"
comprobar "corte antes de escribir el repositorio: queda el declarado" \
  repo_declarado "$proyecto/devkit.env"

# Corte mientras se escribía `devkit.env`: quedó vacío y con la marca puesta.
sin_proyecto
mkdir -p "$proyecto"
: > "$proyecto/devkit.env"
: > "$marca_p"
caso "devkit.env vacío con la marca: reinstala" "" 0 "$instalar_p"
comprobar "devkit.env vacío: nace con el repositorio declarado" repo_declarado "$proyecto/devkit.env"
comprobar "devkit.env vacío: nace completo" grep -qx 'DEVKIT_PROJECT=p' "$proyecto/devkit.env"
comprobar "devkit.env vacío: quita la marca" test ! -e "$marca_p"
comprobar "devkit.env vacío: no deja el temporal" test ! -e "$proyecto/devkit.env.tmp"

rm -rf "$raiz/etc/docker"
printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/systemctl"
caso "systemctl falla: devkit arranca igual" "" 0 "$levantar"
exit "$fallos"
