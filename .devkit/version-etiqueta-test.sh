#!/usr/bin/env bash
# `devkit/VERSION` es la versión de la etiqueta `v*` publicada más reciente en
# `origin` (DEVKIT-610). VERSION llegó a decir 1.2.0 con `v2.0.0` publicada y
# ningún control lo detectó. No basta con que exista `v<VERSION>`: `v1.2.0`
# existía.
#
# Falla si VERSION es menor que esa etiqueta, o si es mayor y `origin/main` ya
# dice lo mismo: una versión mergeada cuya etiqueta no se publicó. El PR que
# sube VERSION pasa: la publica `.github/workflows/publicar-etiqueta.yml` al
# mergear. Mientras ese workflow corre, otro PR falla aquí; se relanza después.
#
# Corre sin argumentos: primero sobre el repo real, que necesita red y
# `origin/main`, y después sobre repositorios temporales, sin red.
set -u
raiz=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
fail=0

# revisar <repo>: dice qué versiones comparó y sale con 1 si no cuadran o si no
# pudo leer alguna.
revisar() (
  cd "$1" || exit 1
  version=$(cat devkit/VERSION) || { echo "no pude leer devkit/VERSION"; exit 1; }
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    { echo "devkit/VERSION dice \"$version\", sin la forma X.Y.Z"; exit 1; }
  # De origin y no de las etiquetas locales, que pueden faltar o sobrar.
  refs=$(git ls-remote --tags origin) || { echo "no pude leer las etiquetas de origin"; exit 1; }
  ultima=$(sed -nE 's|^.*[[:space:]]refs/tags/v([0-9]+\.[0-9]+\.[0-9]+)$|\1|p' <<<"$refs" |
    sort -V | tail -n 1)
  dice="VERSION dice $version y la etiqueta más reciente es ${ultima:+v}${ultima:-ninguna}"

  if [ "$version" = "$ultima" ]; then
    echo "$dice"
    exit 0
  fi
  if [ "$(printf '%s\n' "$ultima" "$version" | sort -V | tail -n 1)" != "$version" ]; then
    echo "$dice: VERSION quedó atrás"
    exit 1
  fi
  en_main=$(git show origin/main:devkit/VERSION) ||
    { echo "no pude leer devkit/VERSION de origin/main"; exit 1; }
  if [ "$version" = "$en_main" ]; then
    echo "$dice: origin/main ya dice $version y la etiqueta v$version no se publicó"
    exit 1
  fi
  echo "$dice: la sube este cambio (origin/main dice $en_main)"
)

# detalle <repo>: de qué tipo es la etiqueta de VERSION y a qué commit apunta,
# junto al último de origin/main que tocó devkit/VERSION. Solo informa: no falla.
detalle() (
  cd "$1" || exit 1
  ref="refs/tags/v$(cat devkit/VERSION)"
  refs=$(git ls-remote --tags origin) || exit 0
  objeto=$(awk -v r="$ref" '$2 == r { print $1 }' <<<"$refs")
  [ -n "$objeto" ] || exit 0 # este cambio sube la versión: aún no hay etiqueta
  commit=$(awk -v r="$ref^{}" '$2 == r { print $1 }' <<<"$refs")
  tipo=anotada
  [ -n "$commit" ] || { tipo=ligera; commit=$objeto; }
  toco=$(git log -1 --first-parent --format=%H origin/main -- devkit/VERSION)
  echo "la etiqueta ${ref#refs/tags/} es $tipo y apunta a $commit"
  echo "el último commit de origin/main que tocó devkit/VERSION es $toco"
)

# --- El repo real ------------------------------------------------------------
# `nota` es el prefijo que autopruebas.sh muestra aunque la prueba pase.
if salida=$(revisar "$raiz"); then
  echo "ok   devkit/VERSION concuerda con las etiquetas publicadas"
  { printf '%s\n' "$salida"; detalle "$raiz"; } | sed 's/^/nota /'
else
  printf 'FAIL devkit/VERSION: %s\n' "$salida"
  fail=1
fi

# --- Casos sobre repositorios temporales -------------------------------------
# La configuración de quien corre (firma, hooks) no entra en los repos de prueba.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=prueba GIT_AUTHOR_EMAIL=prueba@ejemplo.invalid
export GIT_COMMITTER_NAME=prueba GIT_COMMITTER_EMAIL=prueba@ejemplo.invalid

# subir_version <repo> <versión>: commit que deja esa versión en devkit/VERSION.
subir_version() {
  echo "$2" >"$1/devkit/VERSION" &&
    git -C "$1" add devkit/VERSION &&
    git -C "$1" commit -qm "$2"
}
# armar <versión de main> <etiqueta>...: deja en $repo un clon cuyo `origin` es
# un repo local con esas etiquetas y con main en esa versión.
casos=0
armar() {
  casos=$((casos + 1))
  repo="$tmp/$casos"
  local version=$1 etiqueta
  shift
  git init -q --bare "$repo.git" &&
    git init -q "$repo" &&
    git -C "$repo" symbolic-ref HEAD refs/heads/main &&
    mkdir "$repo/devkit" &&
    git -C "$repo" remote add origin "$repo.git" &&
    subir_version "$repo" "$version" || return 1
  for etiqueta; do git -C "$repo" tag "$etiqueta" || return 1; done
  git -C "$repo" push -q origin main --tags
}
# caso <nombre> <salida esperada> <mensaje>: `revisar` sobre $repo sale con ese
# código y dice exactamente eso.
caso() {
  local salida rc
  salida=$(revisar "$repo" 2>&1)
  rc=$?
  if [ "$rc" -eq "$2" ] && [ "$salida" = "$3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: esperado salida %s y "%s", obtenido salida %s y "%s"\n' "$1" "$2" "$3" "$rc" "$salida"
    fail=1
  fi
}
# rama <versión>: en $repo, una rama de PR que sube VERSION sin tocar main.
rama() {
  git -C "$repo" switch -qc pr && subir_version "$repo" "$1"
}

preparar_fallo() {
  echo "FAIL no pude armar el repositorio de prueba $casos"
  fail=1
}

armar 2.1.0 v2.0.0 v2.1.0 || preparar_fallo
caso "VERSION igual a la etiqueta más reciente" 0 \
  "VERSION dice 2.1.0 y la etiqueta más reciente es v2.1.0"

armar 1.2.0 v1.0.0 v1.2.0 v2.0.0 || preparar_fallo
caso "VERSION menor, con su etiqueta publicada (el caso de la Épica)" 1 \
  "VERSION dice 1.2.0 y la etiqueta más reciente es v2.0.0: VERSION quedó atrás"

armar 1.9.0 v1.9.0 v1.10.0 || preparar_fallo
caso "las versiones se ordenan por número y no por texto" 1 \
  "VERSION dice 1.9.0 y la etiqueta más reciente es v1.10.0: VERSION quedó atrás"

armar 2.1.0 v2.0.0 || preparar_fallo
caso "VERSION mergeada sin etiqueta" 1 \
  "VERSION dice 2.1.0 y la etiqueta más reciente es v2.0.0: origin/main ya dice 2.1.0 y la etiqueta v2.1.0 no se publicó"

armar 2.0.0 v2.0.0 && rama 2.1.0 || preparar_fallo
caso "el PR que sube VERSION" 0 \
  "VERSION dice 2.1.0 y la etiqueta más reciente es v2.0.0: la sube este cambio (origin/main dice 2.0.0)"

# La etiqueta local sin publicar no cuenta.
armar 2.1.0 v2.0.0 && git -C "$repo" tag v2.1.0 || preparar_fallo
caso "una etiqueta solo local" 1 \
  "VERSION dice 2.1.0 y la etiqueta más reciente es v2.0.0: origin/main ya dice 2.1.0 y la etiqueta v2.1.0 no se publicó"

armar 0.1.0 || preparar_fallo
caso "sin ninguna etiqueta" 1 \
  "VERSION dice 0.1.0 y la etiqueta más reciente es ninguna: origin/main ya dice 0.1.0 y la etiqueta v0.1.0 no se publicó"

armar 2.1 v2.0.0 || preparar_fallo
caso "VERSION sin la forma X.Y.Z" 1 'devkit/VERSION dice "2.1", sin la forma X.Y.Z'

# Un fallo al leer origin no puede pasar por "no hay ninguna etiqueta".
armar 2.1.0 v2.1.0 && git -C "$repo" remote set-url origin "$tmp/no-existe" || preparar_fallo
salida=$(revisar "$repo" 2>/dev/null)
if [ $? -eq 1 ] && [ "$salida" = "no pude leer las etiquetas de origin" ]; then
  echo "ok   origin ilegible"
else
  printf 'FAIL origin ilegible: obtenido "%s"\n' "$salida"
  fail=1
fi

exit "$fail"
