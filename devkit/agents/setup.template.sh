#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Arranque de este proyecto: instala aquí su lenguaje y sus herramientas.
#
#  Este archivo es TUYO: el devkit lo dejó aquí al crear el proyecto, y desde
#  ahora lo mantiene el proyecto, con revisión como cualquier otro código. El
#  devkit no sabe qué lenguaje usas; solo lo corre.
#
#  Cómo lo usa el devkit:
#    - `entrypoint.sh` lo ejecuta con bash en CADA arranque del contenedor,
#      tras clonar el workspace y antes de lanzar los bucles.
#    - Corre como el usuario `devsetup`, SIN sudo, desde la raíz del repo. No
#      puede instalar paquetes de sistema: esos se declaran en `apt` de
#      `.devkit/devkit.toml` (`dk --declarar apt <paquete>`) y entran en el
#      build de la imagen.
#    - Sin stdin: no pidas nada por teclado.
#    - Aislado: no puede leer /run/devkit, /run/secrets, el HOME de `dev` ni el
#      entorno de los procesos del arranque. No hereda los tokens.
#    - Al terminar se mata todo lo que haya dejado en segundo plano: no sirve
#      para arrancar un servicio.
#    - Escribe en el workspace, salvo .git, .claude, .devkit, .vscode,
#      .mcp.json, CLAUDE.md, CLAUDE.local.md y AGENTS.md de la raíz: si crea
#      alguno, se borra al terminar.
#      Tampoco renombra ni borra lo que `dev` ya tenía en la raíz.
#    - Su HOME es /home/devsetup. Lo que deba quedar disponible en tu sesión va
#      en `$HOME/.local/bin`, que está en el PATH de `dev`. Editar un rc de
#      shell no llega a tu sesión.
#    - Lo que instale lo ejecutas después como `dev`: instala solo dependencias
#      fijadas en un lockfile con hash.
#    - Corre bajo un tiempo máximo (300 s). Si vence, el contenedor arranca
#      igual y el aviso queda en la salida del arranque.
#    - Si falla, el contenedor también arranca: un contenedor que no levanta
#      deja al humano sin forma de entrar a arreglarlo. Si te faltan
#      herramientas, lo cazará `.devkit/verify.sh` en la primera entrega.
#
#  CONTRATO: debe ser IDEMPOTENTE. Corre en cada arranque, así que repetirlo
#  no puede dañar nada ni reinstalar lo que ya está. Comprueba antes de
#  instalar (`command -v`, `[ -d ... ]`) y usa comandos que no fallan si el
#  trabajo ya se hizo.
#
#  Red: los dominios de descarga (pypi.org, registry.npmjs.org...) deben estar
#  en `domains` de `.devkit/devkit.toml`, o el proxy los rechaza.
# ---------------------------------------------------------------------------
set -eu

# Ejemplos, descomenta lo que aplique:
#
#   Python con uv (versión fijada) y las dependencias del proyecto:
#     if ! command -v uv >/dev/null 2>&1; then
#       curl -LsSf https://astral.sh/uv/install.sh | sh
#     fi
#     export PATH="$HOME/.local/bin:$PATH"
#     uv python install 3.14.7
#     uv sync --locked
#
#   Node (si `nodejs` y `npm` están en `apt`):
#     npm ci
