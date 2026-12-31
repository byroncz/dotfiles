#!/usr/bin/env bash
# Prueba de «Ponerlo en marcha» y «Comprobar que no hay llaves» de README.md
# (DEVKIT-584), sin GCP ni red: cada bloque `sh` pasa `bash -n`, los enlaces
# internos llevan a un título, los secretos son los de pasada.tf y reciben su
# valor por la entrada estándar (con un `gcloud` doble), y el aviso que cita el
# README es el que imprime pasada.sh.
# Uso: bash infra/gcp/marcha-test.sh
set -u
export LC_ALL=C.UTF-8
aqui="$(cd "$(dirname "$0")" && pwd)"
readme="$aqui/README.md"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/bloques"

fallos=0
ok() { echo "ok    $1"; }
falla() {
  echo "FAIL  $1"
  [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/      /'
  fallos=1
}

# Las dos secciones, cada una hasta el título siguiente.
awk '/^##/ && !b { s = /^### (Ponerlo en marcha|Comprobar que no hay llaves)/ }
     /^ *```/ { b = !b }
     s' "$readme" >"$tmp/secciones.md"
for titulo in 'Ponerlo en marcha' 'Comprobar que no hay llaves'; do
  grep -q "^### $titulo" "$tmp/secciones.md" || falla "no encontré la sección «$titulo»"
done

# Un archivo por bloque `sh`, sin la sangría de la lista.
awk -v d="$tmp/bloques" '
  !b && /^ *```sh$/ { b = 1; n++; match($0, /^ */); sangria = RLENGTH; o = d "/" n ".sh"; next }
  b && /^ *```$/ { b = 0; close(o); next }
  b { print substr($0, sangria + 1) >o }' "$tmp/secciones.md"
[ -s "$tmp/bloques/1.sh" ] || falla "no encontré ningún bloque sh"
for bloque in "$tmp"/bloques/*.sh; do
  if salida="$(bash -n "$bloque" 2>&1)"; then
    ok "bash -n: $(head -1 "$bloque")"
  else
    falla "bash -n: $(head -1 "$bloque")" "$salida"
  fi
done

# Los enlaces `](#ancla)`, contra los títulos tal como los ancla GitHub.
awk '/^```/ { b = !b } !b && /^#+ /' "$readme" |
  sed -E 's/^#+ //; s/.*/\L&/; s/[^[:alnum:]_ -]//g; s/ /-/g' >"$tmp/anclas"
# En una línea: un enlace puede partirse entre su texto y su ancla.
for ancla in $(tr '\n' ' ' <"$tmp/secciones.md" | grep -oE '\]\(#[^)]+\)' |
  sed -E 's/^\]\(#//; s/\)$//' | sort -u); do
  if grep -qxF -- "$ancla" "$tmp/anclas"; then
    ok "enlace #$ancla"
  else
    falla "enlace #$ancla sin título"
  fi
done

# Los bloques que dan valor a un secreto, con un `gcloud` que anota lo que
# recibe: el token llega por stdin y nunca por los argumentos.
cat >"$tmp/bin/gcloud" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$REGISTRO/args"
cat >"$REGISTRO/stdin"
FIN
chmod +x "$tmp/bin/gcloud"
declarados="$(grep -oE '"devkit-[a-z]+-token"' "$aqui/pasada.tf" | tr -d '"' | sort)"
[ -n "$declarados" ] || falla "no encontré los secretos en pasada.tf"
for secreto in $declarados; do
  bloque="$(grep -lF "secrets versions add $secreto" "$tmp"/bloques/*.sh | head -1)"
  [ -n "$bloque" ] || { falla "$secreto: ningún bloque le da valor"; continue; }
  registro="$tmp/$secreto"
  mkdir "$registro"
  salida="$(printf 'valor-secreto\n' |
    PATH="$tmp/bin:$PATH" REGISTRO="$registro" bash "$bloque" 2>&1)"
  if [ "$(cat "$registro/stdin" 2>/dev/null)" = valor-secreto ] &&
    grep -qF -- '--data-file=-' "$registro/args" &&
    ! grep -qF valor-secreto "$registro/args" &&
    ! grep -qF valor-secreto <<<"$salida"; then
    ok "$secreto recibe su valor por la entrada estándar"
  else
    falla "$secreto: el valor no llega solo por la entrada estándar" "$salida"
  fi
done

# El aviso de un secreto sin valor, tal como lo imprime pasada.sh.
printf '#!/bin/sh\nexit 1\n' >"$tmp/bin/gcloud"
aviso="$(PATH="$tmp/bin:$PATH" \
  DEVKIT_PASADA_REPO=https://example.invalid/r.git DEVKIT_PASADA_RAMA=main \
  DEVKIT_PASADA_SECRETO_NOTION=devkit-notion-token \
  DEVKIT_PASADA_SECRETO_GITHUB=devkit-github-token DEVKIT_WATCH_BOT=bot \
  bash "$aqui/vigilante/pasada.sh")"
aviso="${aviso%%-token:*}-token:"
if grep -qF -- "$aviso" "$tmp/secciones.md"; then
  ok "el README cita el aviso de pasada.sh"
else
  falla "el README no cita el aviso de pasada.sh" "$aviso"
fi

exit "$fallos"
