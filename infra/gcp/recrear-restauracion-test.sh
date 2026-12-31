#!/usr/bin/env bash
# Prueba los bloques de «Recrear la VM» (README.md, junto a este archivo) sin
# VM, Docker ni root (DEVKIT-593): los extrae del texto y los ejecuta en un
# directorio temporal, con dobles de `sudo` y `devkit`.
#   - `bash -n` sobre cada bloque `sh` de la sección.
#   - El bucle del paso 2 que revisa el tamaño de cada copia (DEVKIT-571).
#   - El bloque del paso 4 que restaura `/workspace` (DEVKIT-572).
# No prueba los dueños de los archivos restaurados: eso exige root.
# Uso: bash infra/gcp/recrear-restauracion-test.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/bloques"

fallos=0
ok() { echo "ok    $1"; }
falla() { echo "FALLA $1"; [ ! -f "$tmp/salida" ] || sed 's/^/      /' "$tmp/salida"; fallos=1; }
igual() {  # igual <nombre> <obtenido> <esperado>
  if [ "$2" = "$3" ]; then ok "$1"; return; fi
  falla "$1"
  printf '      esperado:\n%s\n      obtenido:\n%s\n' "$3" "$2"
}

# Un archivo por bloque `sh` de la sección, llamado <paso>-<n>.sh. El paso es el
# número del último título `###` (0 si no tiene). Los `#` dentro de un bloque son
# comentarios de shell, no títulos.
awk -v d="$tmp/bloques" '
  /^[ \t]*```/ {
    if (cerca) { cerca = 0; bloque = 0 }
    else {
      cerca = 1
      if (seccion && $0 ~ /^[ \t]*```sh[ \t]*$/) {
        match($0, /^[ \t]*/); sangria = RLENGTH
        archivo = sprintf("%s/%d-%02d.sh", d, paso, ++n); bloque = 1
        printf "" > archivo
      }
    }
    next
  }
  !cerca && /^## / { seccion = ($0 == "## Recrear la VM"); paso = 0 }
  !cerca && /^### / { paso = $2 + 0 }
  bloque {
    linea = $0
    for (i = 0; i < sangria && linea ~ /^[ \t]/; i++) linea = substr(linea, 2)
    print linea > archivo
  }
  END { exit cerca }
' "$aqui/README.md" || falla "README.md: queda un bloque de código sin cerrar"

total=0
malos=0
for bloque in "$tmp/bloques"/*.sh; do
  [ -f "$bloque" ] || continue
  total=$((total + 1))
  if ! salida=$(bash -n "$bloque" 2>&1) || [ -n "$salida" ]; then
    falla "bash -n: bloque $(basename "$bloque" .sh)"
    printf '%s\n' "$salida" | sed 's/^/      /'
    malos=$((malos + 1))
  fi
done
if [ "$total" -eq 0 ]; then
  falla "bash -n: la sección «Recrear la VM» no tiene bloques sh"
elif [ "$malos" -eq 0 ]; then
  ok "bash -n: $total bloques sh"
fi

# bloque_con <paso> <texto>: el único bloque de ese paso que contiene el texto.
bloque_con() {
  local hallados
  hallados=$(grep -lF -- "$2" "$tmp/bloques/$1"-*.sh 2>/dev/null)
  [ -n "$hallados" ] && [ "$(printf '%s\n' "$hallados" | wc -l)" -eq 1 ] || return 1
  printf '%s\n' "$hallados"
}

# --- Paso 2: el bucle de tamaños ---------------------------------------------

# Copias fabricadas en $tmp/h2/respaldo, el `~/respaldo` de Cloud Shell.
r="$tmp/h2/respaldo"
mkdir -p "$r" "$tmp/vacio" "$tmp/corto" "$tmp/historial"
printf 'x\n' > "$tmp/corto/a"
: > "$tmp/historial/.zsh_history"
: > "$r/cero.tgz"
printf '' | gzip -c > "$r/veinte.tgz"
tar -czf "$r/cuarenta-y-cinco.tgz" -T /dev/null
tar -C "$tmp/vacio" -czf "$r/dir-vacio.tgz" .
tar -C "$tmp/corto" -czf "$r/corto.tgz" .
tar -C "$tmp/historial" -czf "$r/historial-sin-uso.tgz" .
printf '%0200d' 0 > "$r/ilegible.tgz"   # pasa el tamaño, pero `tar` no la lee
for par in cero:0 veinte:20 cuarenta-y-cinco:45; do
  igual "la copia «${par%:*}» pesa ${par#*:} bytes" "$(stat -c %s "$r/${par%:*}.tgz")" "${par#*:}"
done

if origen=$(bloque_con 2 'for f in ~/respaldo/*.tgz; do'); then
  sed -n '/^for f in ~\/respaldo\/\*\.tgz; do$/,/^done$/p' "$origen" > "$tmp/bucle.sh"
  HOME="$tmp/h2" bash "$tmp/bucle.sh" </dev/null >"$tmp/salida" 2>/dev/null
  # «<veredicto> <copia>» por línea, sin la ruta ni el tamaño.
  veredictos=$(sed -E 's|^([^ ]+) .*/([^/ ]+)\.tgz .*$|\1 \2|' "$tmp/salida" | LC_ALL=C sort -k2)
  igual "bucle de tamaños: veredicto de cada copia" "$veredictos" "SOSPECHOSA cero
ok corto
SOSPECHOSA cuarenta-y-cinco
SOSPECHOSA dir-vacio
ok historial-sin-uso
SOSPECHOSA ilegible
SOSPECHOSA veinte"
else
  falla "paso 2: no hay un único bloque con el bucle de tamaños"
fi

# --- Paso 4: la restauración de /workspace -----------------------------------

# `sudo` sin root: corre el comando tal cual. `cp` y `systemctl` escriben fuera
# del directorio temporal, así que no hacen nada.
cat > "$tmp/bin/sudo" <<'FIN'
#!/bin/sh
case $1 in cp|systemctl) exit 0 ;; esac
exec "$@"
FIN
chmod +x "$tmp/bin/sudo"

# El repo que se respalda: un archivo modificado y otro sin seguimiento.
repo="$tmp/origen/workspace"
git init -q -b main "$repo"
echo hola > "$repo/f"
git -C "$repo" add f
git -C "$repo" -c user.name=p -c user.email=p@p -c commit.gpgsign=false commit -qm x
echo cambio >> "$repo/f"
echo nuevo > "$repo/sin-commit"

# restaurar <caso>: arma la VM recién creada en $tmp/<caso> y corre el bloque.
# Deja en `vol` el volumen de /workspace.
restaurar() {
  local h="$tmp/$1" volumenes
  volumenes="$h/volumes"
  vol="$volumenes/workspace-devkit/_data"
  mkdir -p "$h/respaldo" "$h/.devkit/bin" "$h/.devkit/devkit" "$vol" \
    "$volumenes/claude-devkit/_data" "$volumenes/history-devkit/_data"
  echo clon > "$vol/clon-nuevo"
  printf '#!/bin/sh\necho "$*" >> "%s"\n' "$h/devkit.log" > "$h/.devkit/bin/devkit"
  chmod +x "$h/.devkit/bin/devkit"
  : > "$h/respaldo/devkit.env"
  : > "$h/respaldo/apagado.conf"
  for n in claude history home; do tar -czf "$h/respaldo/$n.tgz" -T /dev/null; done
  case $1 in
    volumen)   tar -C "$repo" -czf "$h/respaldo/workspace.tgz" . ;;
    docker-cp) tar -C "$tmp/origen" -cf - workspace | gzip -nc > "$h/respaldo/workspace-capa.tgz" ;;
  esac
  sed "s|/var/lib/docker/volumes|$volumenes|g" "$origen" > "$h/restaurar.sh"
  HOME="$h" PATH="$tmp/bin:$PATH" bash "$h/restaurar.sh" </dev/null >"$tmp/salida" 2>&1
}
contenido() { LC_ALL=C ls -A "$1" | tr '\n' ' '; }

# Sin la ruta de los volúmenes no habría a dónde redirigir el bloque.
if origen=$(bloque_con 4 'devkit stop devkit') && grep -qF '/var/lib/docker/volumes' "$origen"; then
  for caso in volumen docker-cp; do
    restaurar "$caso"
    igual "$caso: detiene devkit antes de restaurar" "$(cat "$tmp/$caso/devkit.log" 2>/dev/null)" "stop devkit"
    igual "$caso: el repo queda en la raíz del volumen" "$(contenido "$vol")" ".git f sin-commit "
    igual "$caso: conserva los cambios sin commit" "$(git -C "$vol" status -sb 2>&1)" "## main
 M f
?? sin-commit"
  done

  restaurar sin-copia
  if grep -qF 'Falta la copia de /workspace' "$tmp/salida"; then
    ok "sin-copia: avisa"
  else
    falla "sin-copia: avisa"
  fi
  igual "sin-copia: no borra el clon" "$(contenido "$vol")$(cat "$vol/clon-nuevo" 2>/dev/null)" "clon-nuevo clon"
else
  falla "paso 4: no hay un único bloque de restauración con /var/lib/docker/volumes"
fi

exit "$fallos"
