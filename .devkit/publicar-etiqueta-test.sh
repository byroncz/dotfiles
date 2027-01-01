#!/usr/bin/env bash
# Autoprueba de `publicar-etiqueta.sh` (DEVKIT-606). Sin red: un repositorio
# temporal hace de `origin`, con sus etiquetas, y un doble de `gh` anota con qué
# argumentos lo llamaron.
set -u
script=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/publicar-etiqueta.sh || exit 1
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
fail=0
origin="$tmp/origin"
repo="$tmp/repo"

cat >"$tmp/gh-doble" <<'DOBLE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
exit "${GH_RC:-0}"
DOBLE
chmod +x "$tmp/gh-doble"

check() { # check <nombre> <esperado> <obtenido>
  if [ "$2" = "$3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: esperado "%s", obtenido "%s"\n' "$1" "$2" "$3"
    fail=1
  fi
}
contiene() { # contiene <nombre> <texto>: busca en la salida del último `correr`
  check "$1" si "$(grep -qF -- "$2" "$tmp/out" && echo si || echo no)"
}

g() { git -C "$repo" -c user.name=test -c user.email=test@example.com "$@"; }
nuevo_repo() { # $repo vacío, en main, con $origin como remoto
  rm -rf "$origin" "$repo"
  git init -q --bare "$origin"
  git init -q "$repo"
  git -C "$repo" symbolic-ref HEAD refs/heads/main
  g remote add origin "$origin"
  mkdir -p "$repo/devkit"
}
commit() { # commit <mensaje>
  g add -A
  g commit -q --allow-empty --no-gpg-sign -m "$1"
}
version() { # version <texto>: comitea devkit/VERSION con ese texto
  printf '%s\n' "$1" >"$repo/devkit/VERSION"
  commit "version $1"
}
# etiquetar <nombre>...: las crea en origin y no en el repo local, así que solo
# las ve quien pregunta a origin.
etiquetar() {
  local t
  g push -q origin main
  for t in "$@"; do git -C "$origin" tag "$t" main; done
}
correr() { # correr <nombre> <código esperado>
  rm -f "$tmp/gh.log"
  DEVKIT_WS="$repo" DEVKIT_GH_BIN="$tmp/gh-doble" GH_LOG="$tmp/gh.log" \
    bash "$script" >"$tmp/out" 2>&1
  check "$1" "$2" "$?"
}
llamadas() { cat "$tmp/gh.log" 2>/dev/null; }
publicacion() { # publicacion <versión> <commit>: la línea que anota el doble
  printf 'release create v%s --target %s --title v%s --generate-notes' "$1" "$2" "$1"
}

# --- Versión nueva -----------------------------------------------------------
nuevo_repo
version 1.9.0
etiquetar v1.2.0 v1.9.0
version 1.10.0
fija=$(g rev-parse HEAD)
commit "otro cambio" # la punta de main ya no es el commit de la versión
g push -q origin main
correr "versión nueva: sale con 0" 0
check "publica sobre el commit de VERSION" "$(publicacion 1.10.0 "$fija")" "$(llamadas)"

GH_RC=3 correr "si gh falla, sale con su código" 3

g checkout -q -b rama
version 1.11.0
g checkout -q main
commit "main avanza"
g -c commit.gpgSign=false merge -q --no-ff -m "merge de la rama" rama
correr "versión que entra por un merge commit" 0
check "publica sobre el merge commit" "$(publicacion 1.11.0 "$(g rev-parse HEAD)")" "$(llamadas)"

nuevo_repo
version 0.1.0
g push -q origin main
correr "origin sin etiquetas" 0
check "publica la primera versión" "$(publicacion 0.1.0 "$(g rev-parse HEAD)")" "$(llamadas)"

# --- Ya publicada ------------------------------------------------------------
nuevo_repo
version 1.2.0
etiquetar v1.2.0 v2.0.0
correr "ya publicada, aunque haya una mayor" 0
check "no llama a gh" "" "$(llamadas)"
check "lo dice en una línea" 1 "$(wc -l <"$tmp/out" | tr -d ' ')"
contiene "nombra la versión" "v1.2.0 ya publicada"

g push -q origin :refs/tags/v1.2.0
g -c tag.gpgSign=false tag -a -m anotada v1.2.0
g push -q origin v1.2.0
correr "ya publicada con etiqueta anotada" 0
check "tampoco llama a gh" "" "$(llamadas)"

# --- Versión inválida --------------------------------------------------------
nuevo_repo
version 1.9.0
etiquetar v1.9.0 v1.10.0
version 1.9.1
correr "menor que la última publicada" 1
check "no publica" "" "$(llamadas)"
contiene "dice la del archivo" "1.9.1"
contiene "dice la publicada" "1.10.0"

for mala in 2.0 v2.0.0 2.0.0-rc1 ""; do
  version "$mala"
  correr "sin la forma X.Y.Z: \"$mala\"" 1
  check "no publica \"$mala\"" "" "$(llamadas)"
  contiene "dice la del archivo y la publicada: \"$mala\"" \
    "\"$mala\", sin la forma X.Y.Z; la última publicada es 1.10.0"
done

version 3.0.0
g remote set-url origin "$tmp/no-existe"
correr "origin ilegible" 1
check "sin leer origin no publica" "" "$(llamadas)"

exit "$fail"
