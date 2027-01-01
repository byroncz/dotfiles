#!/usr/bin/env bash
# Prueba de new-project.sh sin red ni Docker: `docker` y `curl` son dobles y el
# template es un tarball mínimo. Cubre el paso 2 de las instrucciones finales,
# que nombra el archivo de inicio según el shell de quien instala (DEVKIT-617).
# Uso: bash new-project-test.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fallos=0

mkdir -p "$tmp/bin" "$tmp/fuente/dotfiles/devkit/host"
cp "$aqui/devkit/devkit.env.example" "$tmp/fuente/dotfiles/devkit/"
: > "$tmp/fuente/dotfiles/devkit/compose.yaml"
: > "$tmp/fuente/dotfiles/devkit/host/devkit.sh"
tar -czf "$tmp/template.tar.gz" -C "$tmp/fuente" dotfiles
export TARBALL="$tmp/template.tar.gz"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/docker"
# Solo entrega el template: cualquier otra descarga falla, como sin red.
cat > "$tmp/bin/curl" <<'DOBLE'
#!/bin/sh
for url; do :; done
case "$url" in
  *.tar.gz) cat "$TARBALL" ;;
  *) echo "curl inesperado: $url" >&2; exit 6 ;;
esac
DOBLE
chmod +x "$tmp/bin/"*

comprobar() {  # comprobar <nombre> <comando...>
  local nombre="$1"; shift
  if "$@"; then echo "ok   $nombre"; else echo "FAIL $nombre"; fallos=$((fallos + 1)); fi
}

# instalar [SHELL=valor]: instala en un HOME vacío, con SHELL sin definir si no
# se pasa. Deja el código en $rc, la salida en $tmp/salida y el paso 2 en $paso.
instalar() {
  rm -rf "$tmp/home"; mkdir -p "$tmp/home"
  env -u SHELL -u DEVKIT_HOME -u DEVKIT_TEMPLATE_REPO "$@" \
    HOME="$tmp/home" PATH="$tmp/bin:$PATH" \
    sh "$aqui/new-project.sh" p --version 1.2.3 >"$tmp/salida" 2>&1
  rc=$?
  paso="$(sed -n '/^  2\./,/^  3\./{/^  3\./!p;}' "$tmp/salida")"
}

sin_archivos_de_inicio() {
  [ ! -e "$tmp/home/.zprofile" ] && [ ! -e "$tmp/home/.bashrc" ] && [ ! -e "$tmp/home/.profile" ]
}

linea='export PATH="$HOME/.devkit/bin:$PATH"'

# con_archivo <shell> <archivo>
con_archivo() {
  instalar SHELL="$1"
  comprobar "$1: sale con 0" test "$rc" -eq 0
  comprobar "$1: el paso 2 escribe en $2" \
    test "$paso" = "  2. añade ~/.devkit/bin al PATH:  echo '$linea' >> $2"
  comprobar "$1: no crea archivos de inicio" sin_archivos_de_inicio
}
con_archivo /bin/zsh '~/.zprofile'
con_archivo /usr/bin/zsh '~/.zprofile'
con_archivo /bin/bash '~/.bashrc'

# sin_archivo <nombre> [SHELL=valor]
sin_archivo() {
  local nombre="$1"; shift
  instalar "$@"
  comprobar "$nombre: sale con 0" test "$rc" -eq 0
  comprobar "$nombre: el paso 2 muestra la línea y dónde va, sin nombrar un archivo" \
    test "$paso" = "  2. añade ~/.devkit/bin al PATH: pon esta línea en el archivo de inicio de tu shell
       $linea"
  comprobar "$nombre: no crea archivos de inicio" sin_archivos_de_inicio
}
sin_archivo "SHELL sin definir"
sin_archivo "SHELL vacío" SHELL=
sin_archivo /usr/bin/fish SHELL=/usr/bin/fish

[ "$fallos" -eq 0 ] || { echo "--- última salida del instalador"; cat "$tmp/salida"; echo "$fallos fallas"; exit 1; }
