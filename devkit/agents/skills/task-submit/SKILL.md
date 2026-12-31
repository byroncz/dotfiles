---
name: task-submit
description: Entrega para revisión el trabajo de una card en progreso: verifica, sube la rama, abre el PR con auto-merge, registra la URL del PR y pasa la card a Revisión automática. No emite veredicto; quien revisa es pr-review, en otro proceso. Si la rama no tiene commits ni cambios, sale sin correr nada y remite a task-start para reanudarla. Úsala cuando los criterios de aceptación se cumplan o cuando el humano pida abrir el PR. Argumento opcional: la Clave; por defecto la card de la rama actual.
---

# task-submit

Argumento opcional: Clave. Por defecto se deduce de la rama actual.

Todo lo mecánico -verificar, comitear, subir la rama, crear o actualizar el
PR, activar auto-merge, actualizar la card, comentar y avisar al bucle- lo
hace `devkit/scripts/task-submit.sh` (DEVKIT-91). Esta skill solo aporta lo
que un script no puede: repasar los criterios y redactar el cuerpo del PR.

## Pasos

1. Repasa los criterios de aceptación de la card uno por uno y confirma cada
   uno con un comando o una observación concreta. Si alguno no se cumple,
   complétalo antes de seguir.

   Lo que ejecutas para confirmar un criterio, sea un script con dobles o un
   bucle de casos, es el **banco de pruebas** de la card. No lo dejes en la
   terminal ni en el cuerpo del PR: versiónalo como una prueba que el CI de
   `pull_request` del proyecto ejecute, con la convención del proyecto
   (`AGENTS.md`). Ahí el revisor ve el resultado y la prueba sigue sirviendo
   después del merge.

   El banco se comprueba solo: sale con distinto de cero si un caso no da lo
   esperado. No imprimas un «Esperado:» para comparar a ojo.
2. Escribe `.devkit/pr-body.md` con exactamente estas tres secciones, en este
   orden:

   ```
   ## Qué cambia
   Dos o tres líneas.

   ## Cómo probarlo
   Cada prueba versionada: su ruta y el comando para correrla. Sin scripts
   pegados. Lo que CI no puede ejecutar (root, Docker, el host, o un proyecto
   sin CI de `pull_request`) va aparte, como comprobación para el humano.

   ## Cambios requeridos
   Qué debe hacer un proyecto instanciado para adoptar este cambio
   (`devkit recreate`, reinstalar el comando del host, un secreto nuevo en
   Bitwarden...), o "Ninguno" si no aplica. Es la única fuente de este dato:
   de aquí lo toman la entrada de Documentación de la card y las notas de la
   próxima release.
   ```

   El script agrega la sección `## Card` (con la URL de la card y la línea
   "Implementado con ...", DEVKIT-58) y borra el archivo al terminar; no las
   escribas a mano.

   Si esta card cambió una decisión de diseño -no solo la implementó-, agrega
   además una línea `Tipo: decisión` en cualquier parte de `pr-body.md`
   (DEVKIT-92). `watch.sh` la detecta en el cuerpo del PR y, al OK del
   revisor, lanza el agente `task-document` en vez del script mecánico: una
   entrada "decisión" necesita razonar el porqué, no copiarlo de ningún lado.
   Sin esta marca, la entrada que se escribe es "cambio", sin agente.

3. Ejecuta:

   ```sh
   "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/task-submit.sh" --mensaje "<tipo>(<Clave>): <resumen>"
   ```

   Pide en esa llamada de Bash `timeout: 2100000` (35 min): el corte por
   defecto de la herramienta (120 s) es más corto que `verify_timeout` y que
   la espera de CI, y mataría la entrega antes de que `verify-run.sh` pueda
   decir `TIMEOUT` (DEVKIT-449). Solo esta llamada lleva el límite largo; el resto de los
   comandos conserva el corte corto.

   El mensaje es el del commit de lo pendiente, en Conventional Commits con
   la Clave como ámbito. El script verifica (corre `.devkit/verify.sh` si el
   proyecto lo trae, DEVKIT-448, bajo el timeout que el proyecto declara con
   `verify_timeout` y con el tope del template, DEVKIT-449; si no lo trae, lo
   dice y sigue), comitea, sube la rama, crea o actualiza el PR,
   activa auto-merge, deja `PR` y `Estado=Revisión automática` en la card,
   comenta y avisa a `watch.sh`. Si algo falla, se detiene con salida 1 (2 si
   es CI en rojo, ver abajo) y el error en stderr; corrígelo y vuelve a
   ejecutarlo, salvo que diga `card bloqueada, no reintentes`.

   Si el repo tiene CI de `pull_request` (`ci-pr.sh hay`, DEVKIT-506), el PR
   nace en borrador (o vuelve a borrador si ya estaba listo) y el script espera
   los checks en esa misma llamada, sin turnos tuyos: no consultes CI por tu
   cuenta. Solo con CI en verde marca el PR listo, activa auto-merge y toca la
   card. Si CI no queda en verde, el PR sigue en borrador, la card `En
   progreso` y `.devkit/pr-body.md` intacto. Sin CI de `pull_request` no hay
   borrador ni espera, y el script lo dice en su salida.

   **CI sin respuesta: card bloqueada** (DEVKIT-508). Si los checks no
   terminan, o no aparecen, dentro del tope (la salida dice cuál usó), o no
   queda tiempo de la llamada para esperarlos, el script bloquea la card, deja
   el PR en borrador y sale con 1 diciendo `card bloqueada, no reintentes`. No
   repitas el comando ni consultes CI: la sesión termina ahí. El humano retoma
   con lo que dice el motivo.

   **Salida 2: CI en rojo** (DEVKIT-507). Es trabajo tuyo, no del humano:
   nunca preguntes.

   1. Lee el log de cada check fallido con el comando que trae la salida,
      `gh run view <id> --log-failed`. Si no lo devuelve, o el check no es de
      Actions y solo trae enlace, parte del nombre del check y reproduce el
      fallo en local.
   2. Corrige la causa. No escribas `pr-body.md` de nuevo (sigue ahí) salvo que
      la corrección cambie lo que dice.
   3. Vuelve a ejecutar el mismo comando, con el mismo `timeout`: comitea lo
      pendiente, lo sube, reutiliza el PR en borrador y espera los checks del
      commit nuevo.

   Al tercer rojo seguido no insistas: bloquea la card y termina. Los rojos los
   cuentas tú; el script no guarda estado entre ejecuciones.

   ```sh
   "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/task-block.sh" <Clave> "Qué intenté: tres entregas con CI en rojo (<check> en <enlace>; <qué corregiste>). Qué necesito: <petición concreta>"
   ```

   Si el error trae una línea `verify-run: TIMEOUT:`, `.devkit/verify.sh` no falló: no terminó
   en el límite (se colgó o es más lento que `verify_timeout`). No reintentes
   a ciegas: lee el final de la salida que trae el mensaje para ver dónde se
   detuvo; si es una operación colgada (red, git), bloquea la card con
   `task-block.sh`; si la verificación tarda de verdad más, súbele
   `verify_timeout` en `.devkit/devkit.toml` (tope del template: 1800 s).

   Si la rama no tiene ni commits sobre `origin/main` ni cambios sin
   comitear (DEVKIT-217), el script no llega a correr nada de lo anterior:
   sale con el mensaje de que no hay nada que entregar y remite a `dk
   task-start <Clave>` para reanudar. No relances `task-start` desde aquí: esa
   sesión ya tiene el candado de `claude -p` y un segundo lanzamiento
   chocaría con él; el comando lo corre el humano.

A partir de aquí el ciclo es automático: la skill `pr-review` decide si la
card pasa a `Lista para merge` o si `task-fix` la corrige y la deja de nuevo
en `Revisión automática`. `task-submit` no vuelve a tocar esta card salvo que
el humano lo pida explícitamente.

## Reglas

- Nunca `gh pr merge` sin `--auto`, nunca `gh pr review --approve`.
- Un PR por card. Si el trabajo necesita dos PRs, la card debía ser dos.
