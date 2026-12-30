#!/usr/bin/env bash
# Escribe la parte de lighttpd.conf que le pasa al CGI las variables del
# contenedor: PATH y todas las DEVKIT_*. Los valores los lee lighttpd con
# `env.NOMBRE`, así que no hay nada que escapar. Lo corre `include_shell`.
echo 'setenv.add-environment = ('
for variable in PATH ${!DEVKIT_@}; do
  printf '  "%s" => env.%s,\n' "$variable" "$variable"
done
echo ')'
