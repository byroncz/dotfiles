#!/usr/bin/env bash
# Corre `.devkit/setup.sh` del proyecto bajo un timeout obligatorio
# (DEVKIT-451). Lo usa `entrypoint.sh` en cada arranque del contenedor, tras
# clonar el workspace y antes de lanzar los bucles: es la forma en que el
# proyecto instala su propio lenguaje y herramientas (Python, uv, Node...),
# que desde 2.0.0 ya no vienen en la imagen.
#
# Uso: setup-run.sh        (desde cualquier directorio; usa DEVKIT_WS)
#
# Corre como el usuario `devsetup`, distinto del que arranca el contenedor, sin
# sudo, desde la raíz del workspace (DEVKIT-452). No instala paquetes de
# sistema: esos se declaran en `apt` de `.devkit/devkit.toml` y entran en el
# build de la imagen.
#
# Salida (el arranque la traduce a un aviso y sigue siempre):
#   0    el script pasó, o el proyecto no define `.devkit/setup.sh` (en ese
#        caso no imprime nada: el arranque sigue sin ruido).
#   1    el script falló: terminó con salida distinta de cero antes del
#        límite (imprime el final de su salida), no se corrió porque no hay
#        cómo aislarlo, o dejó procesos o rutas protegidas que no se pudieron
#        quitar (imprime el motivo).
#   124  TIMEOUT: no terminó en el límite y se detuvo. Un contenedor que no
#        arranca deja al humano sin forma de entrar a arreglarlo, así que un
#        script colgado nunca puede retener el arranque.
#
# Al revés que verify.sh, un fallo aquí NO corta nada: si el proyecto queda sin
# sus herramientas, lo caza su `verify.sh` en la primera entrega, con un
# mensaje propio.
#
# El script corre sin stdin (un prompt no puede quedarse esperando), con su
# salida en un archivo (un hijo huérfano que conserve la tubería no puede
# colgar este script) y todo su grupo de procesos bajo el timeout: al vencer,
# SIGTERM al grupo y, si sigue vivo tras DEVKIT_SETUP_KILL_AFTER segundos,
# SIGKILL.
#
# El tope va por debajo de la espera de `wait_ready` en `devkit.sh` (600 s,
# DEVKIT_TEST_WAIT_MAX), que además cubre bws, clon y plugin: con 300 s más
# 10 s de gracia queda holgura para que `devkit shell` entre
# a arreglar un `setup.sh` colgado en vez de rendirse antes de que exista
# /run/devkit/ready (H1 de la revisión del PR 167).
#
# Entorno (H2 de la revisión del PR 167): `setup.sh` es código del proyecto que
# corre instaladores de terceros (`uv sync`, `npm ci`), así que NO hereda el
# entorno del entrypoint, que trae `BWS_ACCESS_TOKEN` (la llave de todos los
# secretos), `CLAUDE_CODE_OAUTH_TOKEN` y `GH_TOKEN`. Corre con `env -i` y una
# lista blanca (la idea de ENV_HEREDABLE en devkit-run.sh, sin los dos tokens
# de Claude y GitHub): lo mínimo para ejecutar y salir por el proxy. `GH_TOKEN`
# queda fuera a propósito: que un setup.sh baje algo privado de GitHub es una
# decisión del proyecto que hoy nadie ha pedido.
#
# Aislamiento (DEVKIT-452): `env -i` no basta, porque con el mismo uid
# `setup.sh` leería /run/devkit, /run/secrets/bws_token y el
# /proc/<pid>/environ del arranque. Por eso corre como `devsetup`. El cambio de
# usuario lo hace `devkit-setpriv`, una copia de `setpriv` con el bit setuid de
# `devsetup` (no de root) que crea el Dockerfile: desde `dev` solo permite pasar
# a ese usuario sin privilegios. `timeout` corre ya como `devsetup`, porque
# `dev` no puede enviar señales a procesos de otro usuario. Falla cerrado: sin
# el ayudante, o si `devsetup` puede leer un secreto, `setup.sh` no corre. Al
# terminar se mata todo lo que quede de `devsetup`, incluido lo que `setup.sh`
# haya dejado en segundo plano.
#
# Escritura: `devsetup` tiene el grupo de `dev`. Antes de correr, se da
# escritura de grupo a lo del workspace que el grupo ya podía leer (un archivo
# 600 sigue privado), salvo las rutas que mandan sobre lo que `dev` ejecuta
# (la lista `protegidas`, más abajo). El bit sticky de la raíz impide además
# renombrarlas o borrarlas, y las que `setup.sh` cree en la raíz se borran al
# terminar.
#
# Lo que esto NO cubre: lo que `setup.sh` instala (dependencias, binarios) lo
# ejecuta después `dev`, con los secretos a su alcance. El aislamiento protege
# el momento de la instalación (`postinstall`, builds), no hace confiable lo
# instalado: sigue haciendo falta la revisión del PR y un lockfile con hash.
#
# Variables, pensadas para las pruebas (no las usa el flujo normal):
#   DEVKIT_WS                    raíz del workspace (por defecto /workspace)
#   DEVKIT_SETUP_TIMEOUT         límite en segundos (300)
#   DEVKIT_SETUP_KILL_AFTER      gracia entre SIGTERM y SIGKILL (10)
#   DEVKIT_SETUP_HELPER          ayudante que cambia de usuario
#   DEVKIT_SETUP_USER            usuario que corre setup.sh (devsetup)
#   DEVKIT_SETUP_SECRETS         rutas que ese usuario no debe poder leer
set -u
WS="${DEVKIT_WS:-/workspace}"
SETUP_SCRIPT=.devkit/setup.sh

err() { printf 'setup-run: %s\n' "$*" >&2; }
say() { printf 'setup-run: %s\n' "$*"; }

entero_positivo() { [[ "${1:-}" =~ ^[1-9][0-9]*$ ]]; }

limite=${DEVKIT_SETUP_TIMEOUT:-300}
gracia=${DEVKIT_SETUP_KILL_AFTER:-10}
for v in "$limite" "$gracia"; do
  entero_positivo "$v" || { err "configuración interna inválida (\"$v\"): se esperaba un entero positivo de segundos"; exit 1; }
done

[ -f "$WS/$SETUP_SCRIPT" ] || exit 0

ayudante=${DEVKIT_SETUP_HELPER:-/usr/local/bin/devkit-setpriv}
usuario=${DEVKIT_SETUP_USER:-devsetup}
secretos=${DEVKIT_SETUP_SECRETS:-/run/devkit /run/secrets/bws_token}

sin_aislar() {
  err "no corro $SETUP_SCRIPT: $1"
  exit 1
}
[ -x "$ayudante" ] && uid=$(id -u "$usuario" 2>/dev/null) && [ "$uid" != "$(id -u)" ] \
  || sin_aislar "la imagen no trae el usuario $usuario o $ayudante. Corre 'devkit rebuild'."
# Siempre con el entorno vacío: lo que corre como `devsetup` deja su environ
# al alcance de `devsetup`, y el de este script trae los tokens.
como_setup() { env -i PATH=/usr/local/bin:/usr/bin:/bin "$ayudante" --reuid="$uid" -- "$@"; }
[ "$(como_setup id -u 2>/dev/null)" = "$uid" ] \
  || sin_aislar "$ayudante no logra cambiar al usuario $usuario."
for secreto in $secretos; do
  ! como_setup test -r "$secreto" -o -x "$secreto" \
    || sin_aislar "el usuario $usuario puede leer $secreto. Revisa sus permisos (en el host, el archivo del token va con modo 600)."
done

casa=$(getent passwd "$usuario" | cut -d: -f6)
# El PATH de dev sin lo que vive en su HOME, que `devsetup` no puede leer.
ruta="$casa/.local/bin"
IFS=: read -ra partes <<<"$PATH"
for p in "${partes[@]}"; do
  case "$p" in "$HOME"/*) ;; *) ruta="$ruta:$p" ;; esac
done

# `safe.directory`: el repo es de dev, y git se niega a usarlo desde otro
# usuario.
entorno=("HOME=$casa" "PATH=$ruta" "USER=$usuario" "LOGNAME=$usuario"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory "GIT_CONFIG_VALUE_0=$WS")
ENV_SETUP="LANG LC_ALL TZ HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy"
for nombre in $ENV_SETUP; do
  [ -z "${!nombre:-}" ] || entorno+=("$nombre=${!nombre}")
done

# El archivo de salida va en un directorio propio, no suelto en /tmp: así
# `devsetup` puede reabrirlo (`>/dev/stderr`) pese a fs.protected_regular.
tmp=$(mktemp -d) || { err "no pude crear un directorio temporal"; exit 1; }
trap 'rm -rf "$tmp"' EXIT
salida="$tmp/salida"
: >"$salida"
chmod 750 "$tmp"
chmod 660 "$salida"

# Rutas de la raíz que mandan sobre lo que `dev` ejecuta: `devsetup` no las
# escribe y, si `setup.sh` las crea, se borran. En el repo del template (modo
# dev) entra también devkit/: de ahí salen los scripts que `dev` corre con los
# secretos, este incluido.
protegidas=(.git .claude .devkit .vscode .mcp.json CLAUDE.md CLAUDE.local.md AGENTS.md)
[ "${DEVKIT_VERSION:-dev}" != dev ] || [ ! -d "$WS/devkit/scripts" ] || protegidas+=(devkit)
poda=(-name .git)
ausentes=()
for p in "${protegidas[@]}"; do
  poda+=(-o -path "$WS/$p")
  [ -e "$WS/$p" ] || [ -L "$WS/$p" ] || ausentes+=("$p")
done

chmod g+w,+t "$WS" || sin_aislar "no pude dar a $usuario escritura en $WS."
find "$WS" -mindepth 1 \( "${poda[@]}" \) -prune \
  -o -user "$(id -u)" \( -type f -o -type d \) -perm -g+r ! -perm -g+w -exec chmod g+w {} + \
  2>/dev/null || true

say "corriendo $SETUP_SCRIPT (límite $limite s)"
inicio=$SECONDS
(cd "$WS" && umask 002 && exec env -i "${entorno[@]}" "$ayudante" --reuid="$uid" -- \
  timeout --kill-after="$gracia" "$limite" bash "$SETUP_SCRIPT" </dev/null >"$salida" 2>&1)
rc=$?
dur=$((SECONDS - inicio))

# Nada de lo que sigue toca el workspace como `dev` con procesos de `devsetup`
# vivos: un hijo en segundo plano podría cambiar un archivo por un enlace entre
# un paso y el siguiente (H1 de la revisión del PR 291). `kill -1` alcanza a
# todo lo que el usuario que lo corre puede señalar: la comprobación del uid es
# su seguro, porque sin cambio real de usuario (el doble de las pruebas)
# mataría los procesos de quien llama. Se lee /proc sin crear subprocesos, para
# no contarse a sí mismo.
# shellcheck disable=SC2016
matar_setup='
[ "$UID" = "$1" ] && [ "$EUID" = "$1" ] || exit 0
for intento in 1 2 3 4 5; do
  kill -KILL -1 2>/dev/null
  vivos=0
  for s in /proc/[0-9]*/status; do
    [ "$s" != "/proc/$$/status" ] || continue
    estado=
    { while read -r clave valor resto; do
        case "$clave" in
          State:) estado=$valor ;;
          Uid:) [ "$valor" != "$1" ] || [ "$estado" = Z ] || [ "$estado" = X ] || vivos=1 ;;
        esac
      done <"$s"; } 2>/dev/null
  done
  [ "$vivos" = 1 ] || exit 0
  sleep 1
done
exit 1'
limpio=si
como_setup bash -c "$matar_setup" _ "$uid" >/dev/null 2>&1 || limpio=no

# Lo que creó `devsetup` queda legible y escribible para `dev`, aunque el
# instalador haya usado modos cerrados.
como_setup timeout 60 find "$WS" "$casa" -user "$uid" ! -type l ! -perm -g+rw \
  -exec chmod g+rwX {} + >/dev/null 2>&1 || true
# Vedar la escritura solo cubre las rutas protegidas que ya existían (H2 de la
# revisión del PR 291). Se borra la que no estaba antes, sea de quien sea: con
# un `mv`, `setup.sh` puede poner ahí un archivo de `dev`. Primero como
# `devsetup`, porque en un directorio suyo con sticky `dev` no puede borrar.
borrado=si
for p in "${protegidas[@]}"; do
  ruta_p="$WS/$p"
  [ -e "$ruta_p" ] || [ -L "$ruta_p" ] || continue
  [[ " ${ausentes[*]} " == *" $p "* ]] || [ "$(stat -c %u "$ruta_p" 2>/dev/null)" = "$uid" ] || continue
  como_setup chmod -R u+rwX -- "$ruta_p" >/dev/null 2>&1
  como_setup rm -rf -- "$ruta_p" >/dev/null 2>&1
  rm -rf -- "$ruta_p" 2>/dev/null
  if [ -e "$ruta_p" ] || [ -L "$ruta_p" ]; then
    err "$SETUP_SCRIPT creó $p, que manda sobre lo que dev ejecuta, y no pude borrarlo: revísalo a mano."
    borrado=no
  else
    err "$SETUP_SCRIPT creó $p, que manda sobre lo que dev ejecuta: lo borré."
  fi
done
# En la raíz sticky, fs.protected_regular impide a `dev` reescribir un archivo
# de otro usuario: se reemplaza por una copia suya. La copia va a un archivo
# nuevo que se mueve encima, sin seguir enlaces ni en el origen ni en el
# destino.
if [ "$limpio" = si ]; then
  for f in "$WS"/* "$WS"/.[!.]*; do
    [ -f "$f" ] && [ ! -L "$f" ] && [ ! -O "$f" ] || continue
    nuevo=$(mktemp "$WS/.setup-run.XXXXXX") || continue
    cp -pP -- "$f" "$nuevo" && [ ! -L "$nuevo" ] && mv -fT -- "$nuevo" "$f" || rm -f -- "$nuevo"
  done
else
  err "quedan procesos de $usuario vivos: no copio los archivos de la raíz que dejó $SETUP_SCRIPT. Reinicia el contenedor."
fi

# 124 es la señal de `timeout`; 137 es SIGKILL tras la gracia. Que el script
# haya salido con 124 por su cuenta no es nuestro timeout: solo cuenta si
# además agotó el tiempo.
if { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; } && [ "$dur" -ge "$limite" ]; then
  err "TIMEOUT: $SETUP_SCRIPT no terminó en el límite de $limite s y se detuvo a los $dur s."
  err "Revisa si espera red, git o un prompt. El contenedor sigue arrancando sin sus herramientas."
  if [ -s "$salida" ]; then
    err "Final de la salida hasta el corte:"
    tail -n 40 "$salida" >&2
  else
    err "El script no escribió nada antes del corte."
  fi
  exit 124
fi

if [ "$rc" -ne 0 ]; then
  err "$SETUP_SCRIPT falló (salida $rc tras $dur s). El contenedor sigue arrancando; si faltan herramientas, lo dirá verify.sh. Final de la salida:"
  tail -n 40 "$salida" >&2
  exit 1
fi

[ "$limpio" = si ] && [ "$borrado" = si ] || exit 1

say "$SETUP_SCRIPT pasó en $dur s"
exit 0
