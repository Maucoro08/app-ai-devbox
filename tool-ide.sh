#!/usr/bin/env bash
# tool-ide: ejecutor. Maneja la estructura de carpetas, la validación y los comandos.
# Toda la parametrización (imagen base, software, versiones, comandos, persistencia) vive en
# tool-ide.config.yaml.
#
# ── MAPA DEL ARCHIVO (para estudiar o modificar) ─────────────────────────────
#   1. Variables globales y utilidades (die, host_path, need_docker)
#   2. Lectura del YAML: flat() aplana el archivo y q_val/q_list/q_keys lo consultan
#   3. Validación: reglas que debe cumplir el YAML antes de generar nada
#   4. Generación: generate() convierte el YAML en un Dockerfile multi-stage
#   5. Edición del YAML: set_name / set_enabled (cambios mínimos que conservan comentarios)
#   6. Persistencia: persist_mounts() crea las carpetas de data/ y arma los -v de docker run
#   7. Asistente `add`: preguntas interactivas con validación y escritura segura del YAML
#   8. Despacho: `init` (fuera de una carpeta tool-ide) y los comandos (dentro de ella)
#
# Flujo general:  tool-ide.config.yaml --(generate)--> Dockerfile --(docker build)--> imagen
#                                                                  --(docker run)--> contenedor
#
# Convenciones del script:
#   - Las funciones que responden "¿es válido?" imprimen el motivo del error y devuelven 1,
#     así el mismo código sirve para validar el YAML y para el asistente interactivo.
#   - Las preguntas del asistente salen por stderr y las respuestas llegan por stdin; stdout
#     queda libre para datos (así se pueden capturar con $(...)).
#   - Los archivos se modifican escribiendo un .tmp y reemplazando con `mv` (cambio atómico).
set -euo pipefail   # -e: salir si un comando falla; -u: error si se usa una variable sin definir;
                    # -o pipefail: un pipe falla si falla cualquiera de sus partes

# ── 1. Variables globales y utilidades ───────────────────────────────────────
# SCRIPT_PATH: ruta absoluta de este archivo (resuelta aunque se llame con una ruta relativa).
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
CONFIG="$SCRIPT_DIR/tool-ide.config.yaml"      # existe solo dentro de una carpeta tool-ide
DEFAULTS="$SCRIPT_DIR/tool-ide.defaults.yaml"  # plantilla que acompaña al script original
DOCKERFILE="$SCRIPT_DIR/Dockerfile"
# Usuario sin privilegios con el que corre el contenedor (el build sigue siendo root). UID 1000 es
# el usuario estándar de Linux/WSL, así que los archivos de data/ y de /workspace quedan con tu dueño.
TOOL_USER="dev"
TOOL_HOME="/home/$TOOL_USER"

# FLAT guarda el YAML ya aplanado (ver flat()); q_val/q_list/q_keys consultan este texto en memoria
FLAT=""

# En Git Bash/MSYS evita la conversión automática de rutas
export MSYS_NO_PATHCONV=1

usage() {
  cat >&2 <<'EOF'
tool-ide: entorno de desarrollo en contenedor Docker.

Fuera de una carpeta tool-ide (no hay tool-ide.config.yaml junto al script):
  ./tool-ide.sh init <nombre|.|ruta> [--enable <software>]... [--git]
      Crea <nombre>/.nogit/tool-ide/ (script + tool-ide.config.yaml + Dockerfile) y agrega
      <nombre>/.gitignore con .nogit/ para que el entorno NO se suba al repositorio.
      --git    lo crea en <nombre>/.tool-ide/, pensado para versionarse con el proyecto
               (data/ queda siempre ignorada).
      <nombre>/ es la carpeta que se monta como volumen en /workspace.
      Con "." no se crea carpeta nueva: la carpeta actual es el proyecto (su nombre sale del
      nombre de la carpeta) y .nogit/tool-ide/ (o .tool-ide/ con --git) se crea dentro de ella.
      Con una ruta (/home/yo/app, C:\dev\app, ../app) esa carpeta es el proyecto: se crea si no
      existe y, si existe, se usa sin tocar su contenido.
      Al terminar, en una terminal interactiva se abre una shell nueva ya ubicada en la carpeta
      tool-ide (un script no puede mover la terminal que lo lanzó); `exit` vuelve a la anterior.

Dentro de una carpeta tool-ide:
  ./tool-ide.sh list                   Muestra el software, si está activo y sus comandos/persistencia
  ./tool-ide.sh add [nombre]           Agrega un software nuevo: pregunta cada dato, lo valida y lo escribe en el YAML
  ./tool-ide.sh enable <software>...   Activa software y regenera el Dockerfile
  ./tool-ide.sh disable <software>...  Desactiva software y regenera el Dockerfile
  ./tool-ide.sh update                 Regenera el Dockerfile desde tool-ide.config.yaml
  ./tool-ide.sh build                  Regenera + construye la imagen
  ./tool-ide.sh run                    Regenera + construye si hace falta + levanta el contenedor (por defecto)
  ./tool-ide.sh clean                  Elimina la imagen actual
  ./tool-ide.sh help                   Muestra esta ayuda
EOF
  exit "${1:-1}"
}

# Imprime el error por stderr y termina el script con código 1
die() { echo "Error: $*" >&2; exit 1; }

# Ruta en el formato que entiende Docker. En Git Bash (Windows) convierte /c/... a C:\...
# con cygpath; en Linux/WSL/macOS no existe cygpath y la ruta se deja igual.
host_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi
}

# Comprueba que docker esté instalado y que el daemon responda. Solo lo usan build/run/clean;
# el resto de comandos (list, add, update...) funcionan sin Docker.
need_docker() {
  command -v docker >/dev/null 2>&1 || die "docker no está instalado o no está en el PATH"
  docker info >/dev/null 2>&1 || die "el daemon de Docker no responde (¿está iniciado?)"
}

# ── 2. Lectura de la configuración (subconjunto de YAML, sin dependencias) ───
# Bash no sabe leer YAML y no queremos depender de yq/python. Solución: un parser mínimo en awk
# que convierte el YAML en una tabla plana de texto, donde cada línea es "ruta<TAB>valor":
#
#   name: demo                          ->  name                              <TAB> demo
#   software:                           ->  software                          <TAB>
#     neovim:                           ->  software.neovim                   <TAB>
#       vars:                           ->  software.neovim.vars              <TAB>
#         VERSION: 0.13.0               ->  software.neovim.vars.VERSION      <TAB> 0.13.0
#       install:                        ->  software.neovim.install           <TAB>
#         - ln -s a b                   ->  software.neovim.install[]         <TAB> ln -s a b
#
# Después, q_val/q_list/q_keys hacen consultas sobre esa tabla con awk. Es un subconjunto de
# YAML a propósito: por eso hay reglas (comentarios solo en líneas completas, un comando por línea).
flat() {
  awk '
    # path(): une las claves de los niveles abiertos con "." (ej. software.neovim.vars)
    function path(   i, p) {
      p = ""
      for (i = 1; i <= depth; i++) p = p (i > 1 ? "." : "") key_at[i]
      return p
    }
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    # Se acepta CRLF (archivos editados en Windows): se quita el \r final de cada línea
    { sub(/\r$/, "") }
    # Se ignoran líneas vacías y comentarios (solo si el # va al inicio de la línea)
    /^[ \t]*(#|$)/ { next }
    {
      # La sangría decide el nivel: cuántos espacios hay antes del primer carácter
      match($0, /^ */); ind = RLENGTH
      s = substr($0, ind + 1)
      if (s ~ /^- /) {                      # ítem de lista: el texto es literal
        # Se cierran los niveles más profundos que la sangría de este ítem
        while (depth > 0 && ind_at[depth] > ind) depth--
        printf "%s[]\t%s\n", path(), trim(substr(s, 3))
        next
      }
      # Línea "clave: valor": se cierran los niveles con igual o mayor sangría (son hermanos o hijos
      # de otra rama) y lo que queda abierto es el padre
      while (depth > 0 && ind_at[depth] >= ind) depth--
      if (!match(s, /: |:$/)) next          # sin ":" no es una clave: se ignora
      key = substr(s, 1, RSTART - 1)
      val = trim(substr(s, RSTART + RLENGTH))
      p = path(); full = (p == "" ? key : p "." key)
      if (val == "" || val == "[]") {       # sección (o lista vacía): abre un nivel nuevo
        depth++; ind_at[depth] = ind; key_at[depth] = key
        printf "%s\t\n", full
        next
      }
      # Quita un par de comillas (dobles o simples) que envuelvan todo el valor
      if (length(val) >= 2 && substr(val, 1, 1) ~ /["\047]/ && substr(val, length(val), 1) == substr(val, 1, 1))
        val = substr(val, 2, length(val) - 2)
      printf "%s\t%s\n", full, val
    }' "$CONFIG"
}
# Lee el YAML una sola vez y lo guarda en FLAT. Hay que llamarla antes de usar q_val/q_list/q_keys
# y cada vez que el archivo cambie.
load_config() { FLAT="$(flat)"; }

# Consultas sobre FLAT (ninguna lee el archivo, así que son rápidas):
#   q_val  <ruta>   valor escalar de una clave           q_val software.neovim.vars.VERSION
#   q_list <ruta>   elementos de una lista, uno por línea q_list software.neovim.install
#   q_keys <ruta>   nombres de los hijos directos         q_keys software  -> core neovim lazygit...
q_val()  { awk -F'\t' -v k="$1" '$1 == k { print substr($0, length(k) + 2); exit }' <<<"$FLAT"; }
q_list() { awk -F'\t' -v k="$1[]" '$1 == k { print substr($0, length(k) + 2) }' <<<"$FLAT"; }
# Claves hijas directas de una sección (sin listas ni niveles más profundos)
q_keys() {
  awk -F'\t' -v p="$1." 'index($1, p) == 1 { r = substr($1, length(p) + 1); if (r !~ /[.\[]/) print r }' <<<"$FLAT"
}

# Un software está activo salvo que tenga "enabled: false" (por defecto es true)
is_enabled() { [ "$(q_val "software.$1.enabled")" != "false" ]; }

# Nombre de la carpeta de datos de una ruta persistida: sin "/" inicial y con "/" -> "_"
#   /home/dev/.config/nvim  ->  home_dev_.config_nvim
persist_folder() { local p="${1#/}"; printf '%s' "${p//\//_}"; }

# ── 3. Validación ────────────────────────────────────────────────────────────
# Comprobaciones reutilizables: imprimen el motivo y devuelven 1 si el valor no es válido.
# Las usan tanto validate() (para el YAML) como el asistente `add` (para cada respuesta).
# Nombre de variable (ARG/ENV): identificador de shell válido y que no pise las que define tool-ide
var_name_error() {
  [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { echo "nombre de variable inválido '$1' (letras, números y _; no empieza con número)"; return 1; }
  case "$1" in
    ARCH|ARCH_DEB) echo "'$1' está reservado (lo define tool-ide)"; return 1 ;;
  esac
}

# Ruta de persist: absoluta, sin caracteres raros (van dentro de un -v de docker) y fuera de las
# rutas donde vive la instalación, porque un montaje ocultaría lo instalado en esa carpeta.
persist_path_error() {
  local p="$1"
  [[ "$p" =~ ^/[A-Za-z0-9_./-]+$ ]] || { echo "ruta inválida '$p' (absoluta; solo letras, números, _ . - /)"; return 1; }
  [[ "$p" != */ ]] || { echo "'$p' no debe terminar en /"; return 1; }
  [[ "/$p/" != */../* ]] || { echo "'$p' no puede contener '..'"; return 1; }
  case "$p" in
    /opt|/opt/*|/usr|/usr/*|/workspace|/workspace/*)
      echo "'$p' está en una ruta reservada (/opt, /usr, /workspace): persist es para datos, no para instalación"
      return 1 ;;
  esac
}

# Valida todas las claves de una sección (env, software.X.vars, software.X.env); aborta al primer error
check_var_names() {
  local k m
  while read -r k; do
    m="$(var_name_error "$k")" || die "$m, en '$1'"
  done < <(q_keys "$1")
}

# Versión "abortar" de persist_path_error: se usa al validar el YAML ya escrito
check_persist_path() {
  local m
  m="$(persist_path_error "$2")" || die "software.$1.persist: $m"
}

# Valida el YAML completo. Se llama antes de generar el Dockerfile, de listar y de escribir cambios,
# así ningún comando trabaja con una configuración rota. Termina con `die` en el primer problema.
# Comprueba: name, base_image, network, nombres de software y de variables, enabled, rutas de
# persist y que no haya carpetas de datos o montajes repetidos.
validate() {
  load_config
  local s e p folders mounted="" dup
  [[ "$(q_val name)" =~ ^[a-z0-9][a-z0-9_.-]*$ ]] || die "'name' falta o es inválido en $CONFIG (minúsculas, números, _ . -)"
  [ -n "$(q_val base_image)" ] || die "falta 'base_image' en $CONFIG"
  [[ "$(q_val network)" =~ ^[A-Za-z0-9_.-]*$ ]] || die "'network' inválido en $CONFIG (host, bridge, none o el nombre de una red de Docker)"
  [ -n "$(q_keys software)" ] || die "no hay software definido en 'software' de $CONFIG"
  check_var_names env
  while read -r s; do
    [[ "$s" =~ ^[a-z][a-z0-9_-]*$ ]] || die "nombre de software inválido '$s' (minúsculas, números, _ -)"
    [ "$s" != "base" ] || die "'base' es un nombre reservado para la etapa inicial"
    e="$(q_val "software.$s.enabled")"
    case "$e" in ""|true|false) ;; *) die "software.$s.enabled debe ser true o false (es '$e')" ;; esac
    check_var_names "software.$s.vars"
    check_var_names "software.$s.env"
    # folders: carpetas de data/ de ESTE software (dos rutas distintas podrían generar el mismo
    #          nombre, p. ej. /a/b_c y /a_b/c). mounted: rutas de TODOS los software activos
    #          (dos software no pueden montar la misma ruta del contenedor).
    folders=""
    while IFS= read -r p; do
      check_persist_path "$s" "$p"
      folders+="$(persist_folder "$p")"$'\n'
      if is_enabled "$s"; then mounted+="$p"$'\n'; fi
    done < <(q_list "software.$s.persist")
    # sort | uniq -d deja solo las líneas repetidas; head -n1 toma la primera para el mensaje
    dup="$(printf '%s' "$folders" | sort | uniq -d | head -n1)"
    [ -z "$dup" ] || die "software.$s.persist: dos rutas generan la misma carpeta de datos '$dup'"
  done < <(q_keys software)
  dup="$(printf '%s' "$mounted" | sort | uniq -d | head -n1)"
  [ -z "$dup" ] || die "la ruta '$dup' está en persist de más de un software activo"
}

# ── 4. Generación del Dockerfile ─────────────────────────────────────────────
# Software activo con al menos un comando de instalación (los únicos que van al Dockerfile).
# Un software solo con `persist` (sin install) es válido: no genera etapa pero sí monta carpetas.
build_software() {
  local s
  while read -r s; do
    is_enabled "$s" || continue
    [ -n "$(q_list "software.$s.install")" ] || continue
    echo "$s"
  done < <(q_keys software)
}

# Emite líneas ARG/ENV para las claves de una sección: emit_kv <ruta> <ARG|ENV>
#   emit_kv software.neovim.vars ARG   ->   ARG VERSION="0.13.0"
# El valor va entre comillas dobles y se escapan \ y " para no romper la línea del Dockerfile.
emit_kv() {
  local k v
  while read -r k; do
    v="$(q_val "$1.$k" | sed 's/\\/\\\\/g; s/"/\\"/g')"
    printf '%s %s="%s"\n' "$2" "$k" "$v"
  done < <(q_keys "$1")
}

# Archivos auxiliares de la carpeta tool-ide (solo si no existen, para no pisar cambios del usuario)
write_support_files() {
  [ -f "$SCRIPT_DIR/.dockerignore" ] || printf 'data/\nDockerfile\n' >"$SCRIPT_DIR/.dockerignore"
  [ -f "$SCRIPT_DIR/.gitignore" ] || printf 'data/\n' >"$SCRIPT_DIR/.gitignore"
}

# Escribe el Dockerfile a partir del YAML. Estructura resultante:
#
#   FROM <base_image> AS base
#   RUN ... tide-shell            <- shell propio para los RUN (ver abajo)
#   SHELL [...]
#   RUN ... usuario dev           <- crea (o renombra) el usuario UID 1000
#   ENV <env global>
#   WORKDIR /workspace
#
#   FROM base AS core             <- una etapa por software activo, cada una parte de la anterior
#   ARG / ENV / RUN ...
#   FROM core AS neovim
#   ...
#   RUN mkdir/chown               <- carpetas de persist y $HOME con dueño dev
#   USER dev                      <- desde aquí todo corre sin root
#   CMD [...]                     <- lo que arranca `run` (variable `start`)
#
# Cada software es una etapa para que Docker pueda cachear cada una: si solo cambias el último
# software, las anteriores no se reconstruyen. La imagen final es la última etapa del archivo.
generate() {
  validate
  local active s d p cmd start prev=base persist_paths
  active="$(build_software)"
  [ -n "$active" ] || die "no hay software activo con comandos de instalación en $CONFIG"
  {
    printf '# GENERADO por tool-ide.sh desde tool-ide.config.yaml. No editar: usar "update".\n'
    printf 'FROM %s AS base\n' "$(q_val base_image)"
    # Shell de los RUN (tide-shell). Docker ejecuta cada RUN con /bin/sh -c por defecto, que no
    # sirve aquí por dos motivos: (1) sin pipefail, `curl | tar` ocultaría un fallo de curl;
    # (2) los comandos del YAML necesitan ${ARCH} y ${ARCH_DEB} para elegir la descarga correcta.
    # tide-shell calcula ambas con `uname -m` (x86_64 -> x86_64/amd64, aarch64 -> arm64/arm64) y
    # luego ejecuta el comando con `bash -euo pipefail`. El heredoc va entre comillas ('EOF')
    # para que bash NO expanda nada: el texto se escribe tal cual en el Dockerfile.
    cat <<'EOF'
RUN printf '%s\n' '#!/bin/bash' 'set -euo pipefail' 'case "$(uname -m)" in x86_64) ARCH=x86_64; ARCH_DEB=amd64;; aarch64) ARCH=arm64; ARCH_DEB=arm64;; *) echo "arquitectura no soportada: $(uname -m)" >&2; exit 1;; esac' 'export ARCH ARCH_DEB' 'shift' 'exec /bin/bash -euo pipefail -c "$1"' > /usr/local/bin/tide-shell && chmod +x /usr/local/bin/tide-shell
SHELL ["/usr/local/bin/tide-shell", "-c"]
# Usuario sin privilegios (UID 1000). Si la imagen base ya tiene uno con ese UID (en ubuntu:24.04 es
# "ubuntu") se renombra a dev y se mueve su home; si no, se crea. Los RUN de instalación siguen como root.
RUN if getent passwd 1000 >/dev/null; then u="$(getent passwd 1000 | cut -d: -f1)"; g="$(getent group 1000 | cut -d: -f1 || true)"; usermod -l dev -d /home/dev -m "$u"; if [ -n "$g" ]; then groupmod -n dev "$g"; fi; else useradd -m -u 1000 -s /bin/bash dev; fi
EOF
    emit_kv env ENV
    printf 'WORKDIR /workspace\n'
    # prev recuerda la etapa anterior para encadenar: base -> core -> neovim -> ...
    while read -r s; do
      d="$(q_val "software.$s.description")"
      printf '\n# software: %s%s\n' "$s" "${d:+ - $d}"
      printf 'FROM %s AS %s\n' "$prev" "$s"
      emit_kv "software.$s.vars" ARG
      emit_kv "software.$s.env" ENV
      while IFS= read -r cmd; do printf 'RUN %s\n' "$cmd"; done < <(q_list "software.$s.install")
      prev="$s"
    done <<<"$active"
    # Última etapa: las carpetas de persist se crean con dueño dev. Si no existieran, Docker las
    # crearía como root al montarlas y sus carpetas padre (p. ej. ~/.config) quedarían sin permiso
    # de escritura para dev. Son las de TODO software activo, también el que solo tiene persist.
    persist_paths=""
    while read -r s; do
      is_enabled "$s" || continue
      while IFS= read -r p; do persist_paths+=" $p"; done < <(q_list "software.$s.persist")
    done < <(q_keys software)
    printf '\n# usuario sin privilegios\n'
    printf 'RUN mkdir -p %s%s && chown -R %s:%s %s%s\n' "$TOOL_HOME" "$persist_paths" "$TOOL_USER" "$TOOL_USER" "$TOOL_HOME" "$persist_paths"
    printf 'USER %s\n' "$TOOL_USER"
    # CMD en formato "exec" (lista JSON): bash -c "exec <start>". Con `exec`, el programa
    # reemplaza a bash y queda como proceso principal del contenedor (recibe las señales y, al
    # terminar, el contenedor termina). Se escapan \ y " porque el valor va dentro de JSON.
    start="$(q_val start)"
    if [ -n "$start" ]; then
      start="$(printf '%s' "exec $start" | sed 's/\\/\\\\/g; s/"/\\"/g')"
      printf '\nCMD ["/bin/bash", "-c", "%s"]\n' "$start"
    else
      printf '\nCMD ["bash"]\n'
    fi
  } >"$DOCKERFILE"   # todo lo impreso dentro de las llaves { } va al archivo
  write_support_files
  echo "Dockerfile generado: $DOCKERFILE (software: $(echo $active))"
}

# `list`: tabla con cada software, si está activo (on/off), cuántos comandos y rutas persistidas tiene
list_software() {
  validate
  local s st i p d
  while read -r s; do
    st=on; is_enabled "$s" || st=off
    i="$(q_list "software.$s.install" | wc -l | tr -d ' ')"
    p="$(q_list "software.$s.persist" | wc -l | tr -d ' ')"
    d="$(q_val "software.$s.description")"
    printf '  %-12s %-3s install:%-2s persist:%-2s %s\n' "$s" "$st" "$i" "$p" "$d"
  done < <(q_keys software)
}

# ── 5. Edición del YAML ──────────────────────────────────────────────────────
# Edición mínima del config (conserva comentarios): set_name <valor> | set_enabled <software> <true|false>
# No se reescribe el archivo desde FLAT (perdería comentarios y formato): se usa awk línea a línea
# sobre el original, se escribe a un .tmp y se reemplaza con mv.
# Reemplaza la línea "name:" (la única que empieza en la columna 0 con esa clave)
set_name() {
  awk -v v="$1" '/^name:/ { print "name: " v; next } { print }' "$CONFIG" >"$CONFIG.tmp" && mv "$CONFIG.tmp" "$CONFIG"
}
# Fija "enabled: true|false" de un software. Recorre el archivo con dos banderas:
#   in_sw  estamos dentro de la sección "software:" (una línea en columna 0 abre/cierra secciones)
#   cur    nombre del software cuyo bloque estamos leyendo (líneas con 2 espacios de sangría)
# Al encontrar la cabecera del software pedido, imprime la cabecera y luego "enabled: <v>"; y si
# el bloque ya traía una línea "enabled:", la descarta para no duplicarla.
set_enabled() {
  load_config
  local names; names="$(q_keys software)"
  grep -qx -- "$1" <<<"$names" || die "el software '$1' no existe (software: $(echo $names))"
  awk -v st="$1" -v v="$2" '
    /^[^ \t#]/ { in_sw = ($0 ~ /^software:/); cur = "" }
    in_sw && /^  [A-Za-z0-9_-]+:[ \t\r]*$/ {
      cur = $0; sub(/^  /, "", cur); sub(/:.*/, "", cur)
      print
      if (cur == st) print "    enabled: " v
      next
    }
    in_sw && cur == st && /^    enabled:/ { next }
    { print }' "$CONFIG" >"$CONFIG.tmp" && mv "$CONFIG.tmp" "$CONFIG"
}

# ── 6. Persistencia ──────────────────────────────────────────────────────────
# Solo se usa en `run` (no interviene en el build). Por cada ruta de `persist` de un software
# activo: crea tool-ide/data/<software>/<ruta aplanada> en el anfitrión y agrega un `-v` a docker run:
#   -v <carpeta del anfitrión>:<ruta del contenedor>
# Así lo que la aplicación guarde en esa ruta sobrevive al contenedor (que es desechable, --rm).
# Añade a "args" un -v por cada ruta de persist del software activo (crea las carpetas de datos).
# `args` es el arreglo que arma el case `run` al final del script (variable global a propósito).
persist_mounts() {
  local s p f dir
  while read -r s; do
    is_enabled "$s" || continue
    while IFS= read -r p; do
      f="$(persist_folder "$p")"
      dir="$SCRIPT_DIR/data/$s/$f"
      mkdir -p "$dir"
      args+=(-v "$(host_path "$dir"):$p")
      echo "  persistente: data/$s/$f <-> $p"
    done < <(q_list "software.$s.persist")
  done < <(q_keys software)
}

# ── 7. Asistente `add`: agrega un software nuevo preguntando cada dato ───────
# Las preguntas salen por stderr y las respuestas se leen de stdin; cada respuesta se valida
# y, si es inválida, se explica el motivo y se vuelve a preguntar. Nada se escribe en el YAML
# hasta que se confirma al final, y el resultado se valida completo antes de reemplazar el archivo.
#
# Patrón de cada pregunta (ask_*): un bucle `while :` (infinito) que pregunta, valida con la
# función *_error correspondiente y solo sale con `return` cuando la respuesta es válida. Los
# resultados se dejan en variables globales NEW_* (NEW_NAME, NEW_VARS, NEW_INSTALL...) porque
# Bash no puede devolver valores complejos desde una función.

# Quita espacios/tabs al inicio y al final y los \r de archivos o entradas con CRLF
trim() {
  local s="${1//$'\r'/}"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Muestra una pregunta (por stderr) y guarda la respuesta ya recortada en REPLY.
# Si la entrada se acaba (Ctrl+D o stdin cerrado) aborta sin haber modificado nada.
ask() {
  printf '%s' "$1" >&2
  IFS= read -r REPLY || { echo >&2; die "la entrada terminó antes de completar 'add'; no se modificó nada"; }
  REPLY="$(trim "$REPLY")"
}

# ask_yes_no <pregunta> <defecto: s|n>  -> devuelve 0 si la respuesta es sí
ask_yes_no() {
  local def="$2" hint a
  if [ "$def" = s ]; then hint="S/n"; else hint="s/N"; fi
  while :; do
    ask "$1 [$hint]: "
    a="$(printf '%s' "${REPLY:-$def}" | tr 'A-Z' 'a-z')"
    case "$a" in
      s|si|sí|y|yes) return 0 ;;
      n|no) return 1 ;;
    esac
    echo "  Error: responde s o n" >&2
  done
}

# Nombre de software nuevo: formato válido, no reservado y no repetido
software_name_error() {
  [[ "$1" =~ ^[a-z][a-z0-9_-]*$ ]] || { echo "nombre inválido '$1' (minúsculas, números, _ -; empieza con letra)"; return 1; }
  [ "$1" != base ] || { echo "'base' es un nombre reservado"; return 1; }
  if grep -qx -- "$1" <<<"$(q_keys software)"; then echo "ya existe un software llamado '$1'"; return 1; fi
}

# Valor escalar de una clave del YAML (descripción, vars, env)
scalar_error() {
  case "$1" in
    '[]') echo "'[]' no es un valor válido"; return 1 ;;
    \"*|\'*) echo "no pongas comillas al inicio del valor (se agregan solas)"; return 1 ;;
  esac
}

# Software activo que ya persiste esa ruta (vacío si nadie)
persist_owner() {
  local s
  while read -r s; do
    is_enabled "$s" || continue
    if q_list "software.$s.persist" | grep -qxF -- "$1"; then echo "$s"; return 0; fi
  done < <(q_keys software)
}

# Pide el nombre. Si vino como argumento (`add bob-shell`) lo valida primero; si es inválido, lo
# vuelve a pedir. Deja el resultado en NEW_NAME.
ask_software_name() {
  local n="${1:-}" m
  while :; do
    if [ -z "$n" ]; then ask "Nombre del software (minúsculas, números, _ -): "; n="$REPLY"; fi
    if m="$(software_name_error "$n")"; then NEW_NAME="$n"; return 0; fi
    echo "  Error: $m" >&2
    n=""
  done
}

# Descripción opcional (puede quedar vacía). Resultado en NEW_DESC.
ask_description() {
  local m
  while :; do
    ask "Descripción (opcional): "
    if m="$(scalar_error "$REPLY")"; then NEW_DESC="$REPLY"; return 0; fi
    echo "  Error: $m" >&2
  done
}

# ask_pairs <etiqueta>  -> deja en PAIRS líneas NOMBRE=valor
# Sirve para vars (ARG) y env (ENV): ambas piden pares NOMBRE=valor. Termina con una línea vacía.
# `${line%%=*}` toma lo que hay antes del primer "=" y `${line#*=}` lo que hay después, así el
# valor puede contener "=" (ej. URL=http://x?a=b).
ask_pairs() {
  PAIRS=""
  local line k v m
  while :; do
    ask "  $1 NOMBRE=valor (vacío para terminar): "
    line="$REPLY"
    [ -n "$line" ] || return 0
    if [[ "$line" != *=* ]]; then echo "  Error: usa el formato NOMBRE=valor" >&2; continue; fi
    k="$(trim "${line%%=*}")"; v="$(trim "${line#*=}")"
    if ! m="$(var_name_error "$k")"; then echo "  Error: $m" >&2; continue; fi
    if [ -z "$v" ]; then echo "  Error: el valor de $k no puede estar vacío" >&2; continue; fi
    if ! m="$(scalar_error "$v")"; then echo "  Error: $m" >&2; continue; fi
    if grep -q "^${k}=" <<<"$PAIRS"; then echo "  Error: '$k' ya está definida" >&2; continue; fi
    PAIRS="${PAIRS:+$PAIRS$'\n'}$k=$v"
  done
}

# Avisa (sin bloquear) de ${VAR} que no esté declarada en vars/env ni sea ARCH/ARCH_DEB.
# Extrae las referencias ${...} del comando con grep -o y las compara con las variables conocidas.
# Es solo un aviso porque el propio comando puede definir la variable (ej. `X=1; echo ${X}`).
warn_undeclared() {
  local known ref
  known=" ARCH ARCH_DEB PATH HOME $(q_keys env | tr '\n' ' ') $(printf '%s\n%s' "$NEW_VARS" "$NEW_ENVS" | cut -d= -f1 | tr '\n' ' ') "
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    case "$known" in
      *" $ref "*) ;;
      *) echo "  Aviso: usa \${$ref} pero no está en vars/env (ignóralo si el propio comando la define)" >&2 ;;
    esac
  done < <(printf '%s' "$1" | grep -o '\${[A-Za-z_][A-Za-z0-9_]*}' | sed 's/^\${//; s/}$//' | sort -u)
}

# Pide los comandos de instalación (al menos uno). Cada uno debe ser una línea de bash válida:
# `bash -n` solo comprueba la sintaxis sin ejecutar nada. Se rechazan los que empiezan con # (en
# el YAML serían un comentario) o terminan en \ (el Dockerfile los uniría con la línea siguiente).
ask_install() {
  NEW_INSTALL=""
  local n=0 m
  echo "  Comandos de instalación, uno por línea, en orden (se ejecutan sin interacción):" >&2
  while :; do
    ask "    Comando $((n + 1)) (vacío para terminar): "
    if [ -z "$REPLY" ]; then
      [ "$n" -gt 0 ] && return 0
      echo "  Error: hace falta al menos un comando" >&2
      continue
    fi
    case "$REPLY" in
      '#'*) echo "  Error: un comando no puede empezar con # (sería un comentario)" >&2; continue ;;
      *'\') echo "  Error: un comando no puede terminar en \\ (se uniría con la línea siguiente)" >&2; continue ;;
    esac
    if ! m="$(bash -n <<<"$REPLY" 2>&1)"; then echo "  Error de sintaxis: ${m#*: }" >&2; continue; fi
    warn_undeclared "$REPLY"
    NEW_INSTALL="${NEW_INSTALL:+$NEW_INSTALL$'\n'}$REPLY"
    n=$((n + 1))
  done
}

# Pide las carpetas a persistir. Además de la forma de la ruta, comprueba tres choques posibles:
# repetida en la lista, misma carpeta de datos que otra de la lista (ver persist_folder) y ruta ya
# persistida por otro software activo (dos montajes en la misma ruta del contenedor).
ask_persist() {
  NEW_PERSIST=""
  local p m o f
  echo "  Carpetas a persistir en el anfitrión (rutas absolutas del contenedor):" >&2
  while :; do
    ask "    Carpeta (vacío para terminar): "
    p="$REPLY"
    [ -n "$p" ] || return 0
    if ! m="$(persist_path_error "$p")"; then echo "  Error: $m" >&2; continue; fi
    if grep -qxF -- "$p" <<<"$NEW_PERSIST"; then echo "  Error: '$p' ya está en la lista" >&2; continue; fi
    f="$(persist_folder "$p")"
    if grep -qxF -- "$f" <<<"$(while IFS= read -r o; do [ -n "$o" ] && persist_folder "$o" && echo; done <<<"$NEW_PERSIST")"; then
      echo "  Error: genera la misma carpeta de datos ('$f') que otra ruta de la lista" >&2; continue
    fi
    if [ "$NEW_ENABLED" = true ]; then
      o="$(persist_owner "$p")"
      if [ -n "$o" ]; then echo "  Error: '$p' ya la persiste el software '$o'" >&2; continue; fi
    fi
    NEW_PERSIST="${NEW_PERSIST:+$NEW_PERSIST$'\n'}$p"
  done
}

# Imprime el bloque YAML del software nuevo (empieza con una línea en blanco), con la misma
# sangría que el resto del archivo: 2 espacios para el nombre, 4 para las claves, 6 para sus hijos.
# Solo imprime las secciones que tienen contenido. Se usa dos veces: para mostrar la vista previa
# y para escribirlo en el archivo.
build_block() {
  local l
  printf '\n  %s:\n' "$NEW_NAME"
  if [ -n "$NEW_DESC" ]; then printf '    description: %s\n' "$NEW_DESC"; fi
  if [ "$NEW_ENABLED" = false ]; then printf '    enabled: false\n'; fi
  if [ -n "$NEW_VARS" ]; then
    printf '    vars:\n'
    while IFS= read -r l; do printf '      %s: %s\n' "${l%%=*}" "${l#*=}"; done <<<"$NEW_VARS"
  fi
  if [ -n "$NEW_ENVS" ]; then
    printf '    env:\n'
    while IFS= read -r l; do printf '      %s: %s\n' "${l%%=*}" "${l#*=}"; done <<<"$NEW_ENVS"
  fi
  printf '    install:\n'
  while IFS= read -r l; do printf '      - %s\n' "$l"; done <<<"$NEW_INSTALL"
  if [ -n "$NEW_PERSIST" ]; then
    printf '    persist:\n'
    while IFS= read -r l; do printf '      - %s\n' "$l"; done <<<"$NEW_PERSIST"
  fi
}

# Comando `add`: hace las preguntas en orden, muestra el resultado y, solo si se confirma, lo
# escribe. Para no dejar el YAML a medias: el bloque se inserta en un archivo temporal, ese
# temporal se valida completo con validate() y solo entonces reemplaza al original.
add_software() {
  [ $# -le 1 ] || die "uso: ./tool-ide.sh add [nombre]"
  validate   # no se agrega nada a una configuración que ya esté rota
  NEW_NAME=""; NEW_DESC=""; NEW_ENABLED=true; NEW_VARS=""; NEW_ENVS=""; NEW_INSTALL=""; NEW_PERSIST=""
  echo "Nuevo software. No se modifica nada hasta confirmar al final (Ctrl+C cancela)." >&2

  ask_software_name "${1:-}"
  ask_description
  if ask_yes_no "¿Activarlo ahora?" s; then NEW_ENABLED=true; else NEW_ENABLED=false; fi
  ask_pairs "Variable de build (ARG)"; NEW_VARS="$PAIRS"
  ask_pairs "Variable de entorno (ENV)"; NEW_ENVS="$PAIRS"
  ask_install
  ask_persist

  echo >&2
  echo "Se agregará a $CONFIG, dentro de 'software':" >&2
  build_block >&2
  echo >&2
  ask_yes_no "¿Agregarlo?" s || { echo "Cancelado: no se modificó nada."; return 0; }

  # Inserta el bloque al final de la sección `software:`: es decir, justo antes de la siguiente
  # línea que empiece en la columna 0 (otra sección) o, si no hay ninguna, al final del archivo.
  # El bloque viaja por una variable de entorno (ENVIRON) porque tiene varias líneas y `awk -v`
  # no lo aceptaría bien.
  local tmp="$CONFIG.tmp"
  TIDE_BLOCK="$(build_block)" awk '
    BEGIN { blk = ENVIRON["TIDE_BLOCK"] }
    /^[^ \t#]/ { if (in_sw && !done) { print blk; done = 1 } in_sw = ($0 ~ /^software:/) }
    { print }
    END { if (!done) print blk }' "$CONFIG" >"$tmp"
  # El resultado completo se valida antes de reemplazar el archivo. Los paréntesis ( ) crean una
  # subshell: así CONFIG apunta al temporal solo dentro de ella y validate() lo lee sin afectar
  # al resto del script (y su `die` no termina el script principal, solo la subshell).
  if ! ( CONFIG="$tmp"; validate ); then
    rm -f "$tmp"
    die "el software no se agregó: el YAML resultante no es válido"
  fi
  mv "$tmp" "$CONFIG"
  echo "Software '$NEW_NAME' agregado a $CONFIG"
  generate
}

# ── 8. Despacho de comandos ──────────────────────────────────────────────────
# Nombre de la imagen: tool-ide-<name>:<hash>. La etiqueta incluye un hash (cksum) del Dockerfile:
# si algo que afecta al build cambia (versiones, comandos, imagen base), el Dockerfile cambia, el
# hash cambia y `run` construye una imagen nueva; si no cambió nada, reutiliza la existente.
# Cambiar `persist` solo altera la última capa (mkdir/chown), así que reconstruye en segundos.
image_name() { echo "tool-ide-$(q_val name):$(cksum <"$DOCKERFILE" | cut -d' ' -f1)"; }

# ── Fuera de una carpeta tool-ide: init ──────────────────────────────────────
# El script decide qué hacer según dónde está: si junto a él NO hay tool-ide.config.yaml, es el
# script "original" (el del repositorio) y el único comando permitido es `init`, que crea un
# proyecto copiándose a sí mismo. La copia SÍ tiene config al lado y entra al bloque de comandos.
case "${1:-}" in help|-h|--help) usage 0 ;; esac

if [ ! -f "$CONFIG" ]; then
  [ "${1:-}" = "init" ] || usage
  shift
  NAME="${1:-}"
  [ -n "$NAME" ] || { echo "Error: el nombre del proyecto es obligatorio ('.' o una ruta para usar una carpeta existente)." >&2; usage; }
  shift
  # El argumento puede ser:
  #   - un nombre simple: crea la carpeta nueva <nombre> dentro de la carpeta actual;
  #   - "." : el proyecto es la carpeta actual;
  #   - una ruta (con "/" o "\", absoluta o relativa): esa carpeta es el proyecto (se crea si no
  #     existe; si ya existe se usa tal cual, sin tocar su contenido).
  # En los casos con carpeta existente (IN_PLACE=1) el nombre sale del nombre de la carpeta
  # (en minúsculas y con los caracteres no válidos cambiados por "-").
  IN_PLACE=0
  PROJECT_DIR=""
  ARG_PATH="${NAME//\\//}"                         # "\" -> "/" (rutas de Windows)
  if [ "$ARG_PATH" = "." ]; then
    IN_PLACE=1
    PROJECT_DIR="$PWD"
  elif [[ "$ARG_PATH" == */* ]]; then
    while [ "${#ARG_PATH}" -gt 1 ] && [ "${ARG_PATH%/}" != "$ARG_PATH" ]; do ARG_PATH="${ARG_PATH%/}"; done
    if [[ "$ARG_PATH" != /* && ! "$ARG_PATH" =~ ^[A-Za-z]:/ ]]; then ARG_PATH="$PWD/$ARG_PATH"; fi
    if [ -d "$ARG_PATH" ]; then
      IN_PLACE=1
      PROJECT_DIR="$(cd "$ARG_PATH" && pwd)"
    else
      [ ! -e "$ARG_PATH" ] || die "$ARG_PATH existe y no es una carpeta"
      PROJECT_DIR="$ARG_PATH"                      # carpeta nueva: se crea más abajo
    fi
  fi
  if [ -n "$PROJECT_DIR" ]; then
    NAME="$(basename "$PROJECT_DIR" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9_.-]/-/g; s/^[^a-z0-9]*//')"
  fi
  [[ "$NAME" =~ ^[a-z0-9][a-z0-9_.-]*$ ]] || die "nombre inválido '$NAME' (minúsculas, números, _ . -)"
  [ -f "$DEFAULTS" ] || die "no se encuentra $DEFAULTS (debe estar junto al script)"

  ENABLES=()
  NOGIT=1   # por defecto el entorno va en <proyecto>/.nogit/tool-ide y no se versiona
  while [ $# -gt 0 ]; do
    case "$1" in
      --enable) [ -n "${2:-}" ] || die "--enable requiere el nombre de un software"; ENABLES+=("$2"); shift 2 ;;
      --git) NOGIT=0; shift ;;
      *) die "opción desconocida: $1" ;;
    esac
  done

  if [ "$NOGIT" = 1 ]; then REL_DIR=".nogit/tool-ide"; else REL_DIR=".tool-ide"; fi
  [ -n "$PROJECT_DIR" ] || PROJECT_DIR="$PWD/$NAME"
  if [ "$IN_PLACE" = 1 ]; then
    [ ! -e "$PROJECT_DIR/$REL_DIR" ] || die "ya existe $PROJECT_DIR/$REL_DIR"
  else
    [ ! -e "$PROJECT_DIR" ] || die "ya existe $PROJECT_DIR"
  fi

  # Si algo falla a partir de aquí, no deja nada a medias: el trap EXIT se ejecuta siempre al
  # terminar el script y, salvo que INIT_OK se haya puesto en 1 al final, borra lo creado: la
  # carpeta del proyecto nueva, o solo la carpeta tool-ide cuando se usa la carpeta actual (con "."
  # no se debe borrar el contenido del usuario).
  INIT_OK=0
  if [ "$IN_PLACE" = 1 ]; then
    trap '[ "$INIT_OK" = 1 ] || { rm -rf "$PROJECT_DIR/$REL_DIR"; rmdir "$PROJECT_DIR/.nogit" 2>/dev/null || true; }' EXIT
  else
    trap '[ "$INIT_OK" = 1 ] || rm -rf "$PROJECT_DIR"' EXIT
  fi

  # Se redefinen las rutas globales para que apunten al proyecto nuevo: así generate(), set_name()
  # y set_enabled() escriben allí sin tener que recibir la ruta como parámetro.
  SCRIPT_DIR="$PROJECT_DIR/$REL_DIR"
  CONFIG="$SCRIPT_DIR/tool-ide.config.yaml"
  DOCKERFILE="$SCRIPT_DIR/Dockerfile"
  mkdir -p "$SCRIPT_DIR"
  cp "$SCRIPT_PATH" "$SCRIPT_DIR/tool-ide.sh"
  chmod +x "$SCRIPT_DIR/tool-ide.sh"
  cp "$DEFAULTS" "$CONFIG"                          # la plantilla pasa a ser la config editable
  # Por defecto el entorno completo queda fuera del git del proyecto. Si ya hay un .gitignore
  # (carpeta actual), solo se agrega la regla cuando falta.
  if [ "$NOGIT" = 1 ] && ! grep -qxF '.nogit/' "$PROJECT_DIR/.gitignore" 2>/dev/null; then
    printf '.nogit/\n' >>"$PROJECT_DIR/.gitignore"
  fi
  set_name "$NAME"
  for s in "${ENABLES[@]+"${ENABLES[@]}"}"; do set_enabled "$s" true; done
  generate
  INIT_OK=1
  echo "Proyecto creado en $PROJECT_DIR"
  # Un script no puede cambiar la carpeta de la terminal que lo lanzó (es un proceso hijo). Si hay
  # una terminal interactiva, se reemplaza este proceso por una shell nueva ya ubicada en la carpeta
  # tool-ide: al salir de ella (`exit`) se vuelve a la terminal original. Sin terminal (scripts,
  # pipes) solo se muestra el siguiente paso.
  if [ -t 0 ] && [ -t 1 ]; then
    echo "Abriendo una shell en $SCRIPT_DIR (usa ./tool-ide.sh run; 'exit' vuelve a la terminal anterior)"
    cd "$SCRIPT_DIR"
    exec "${SHELL:-bash}"
  fi
  echo "Siguiente paso: cd \"$SCRIPT_DIR\" && ./tool-ide.sh run"
  exit 0
fi

# ── Dentro de una carpeta tool-ide ───────────────────────────────────────────
# WORKSPACE_DIR: la carpeta del proyecto, que se monta en /workspace. Está un nivel sobre el script
# (<proyecto>/.tool-ide con --git) o dos por defecto (<proyecto>/.nogit/tool-ide).
WORKSPACE_DIR="$(dirname "$SCRIPT_DIR")"
if [ "$(basename "$WORKSPACE_DIR")" = ".nogit" ]; then WORKSPACE_DIR="$(dirname "$WORKSPACE_DIR")"; fi
CMD="${1:-run}"      # sin argumentos equivale a `run`
shift || true        # el resto de argumentos ($@) son los del comando (nombres de software, etc.)

case "$CMD" in
  init) die "ya estás dentro de una carpeta tool-ide; edita tool-ide.config.yaml o usa 'enable'/'disable'." ;;
  list) list_software ;;
  add) add_software "$@" ;;
  update) generate ;;
  enable|disable)
    [ $# -gt 0 ] || die "indica al menos un software (ver './tool-ide.sh list')"
    # El cambio es atómico: si algo falla (software inexistente, rutas repetidas...), el YAML queda
    # como estaba. Se guarda una copia .bak y, si la subshell ( ... ) falla, se restaura.
    cp "$CONFIG" "$CONFIG.bak"
    if ! (
      for s in "$@"; do
        if [ "$CMD" = enable ]; then set_enabled "$s" true; else set_enabled "$s" false; fi
      done
      generate
    ); then
      mv "$CONFIG.bak" "$CONFIG"
      die "no se aplicó el cambio; tool-ide.config.yaml quedó como estaba"
    fi
    rm -f "$CONFIG.bak"
    ;;
  build)
    need_docker
    generate   # siempre se regenera: el Dockerfile refleja el YAML actual, aunque no hayas hecho `update`
    docker build -t "$(image_name)" "$SCRIPT_DIR"   # el último argumento es el contexto de build
    ;;
  run)
    need_docker
    generate
    IMAGE="$(image_name)"
    # Si ya existe una imagen con este hash, no se reconstruye
    if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
      docker build -t "$IMAGE" "$SCRIPT_DIR"
    fi
    # Opciones de docker run (se arman en un arreglo para no tener problemas con espacios en rutas):
    #   --rm  borra el contenedor al salir          -it  terminal interactiva
    #   -v    monta el proyecto en /workspace       -w   directorio de trabajo inicial
    args=(run --rm -it -v "$(host_path "$WORKSPACE_DIR"):/workspace" -w /workspace)
    # Red del contenedor (por defecto host: los puertos que abra un programa, como el login de Bob, son los del anfitrión)
    NETWORK="$(q_val network)"
    if [ -n "$NETWORK" ]; then args+=(--network "$NETWORK"); fi
    # Reutiliza la identidad de git del anfitrión (solo lectura) si existe
    if [ -f "$HOME/.gitconfig" ]; then
      args+=(-v "$(host_path "$HOME/.gitconfig"):$TOOL_HOME/.gitconfig:ro")
    fi
    echo "Montando $WORKSPACE_DIR en /workspace (imagen $IMAGE)"
    persist_mounts   # agrega a args un -v por cada carpeta de persist
    docker "${args[@]}" "$IMAGE"   # el CMD de la imagen (variable `start`) es lo que arranca
    ;;
  clean)
    need_docker
    generate >/dev/null   # se regenera solo para calcular el nombre (hash) de la imagen actual
    docker rmi "$(image_name)"
    ;;
  *) usage ;;   # comando desconocido: muestra la ayuda
esac
