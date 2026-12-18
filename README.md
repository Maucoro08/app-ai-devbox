# app-ai-devbox

Entorno de desarrollo portátil en Docker con CLIs de IA (Claude, Codex, Gemini, Copilot, Bob). Se configura con un YAML y no instala nada en tu equipo salvo Docker.

> Este repositorio contiene únicamente el último release (`tool-ide.sh` y `tool-ide.defaults.yaml`).
> El código fuente y la historia se mantienen en otro lugar.

## Requisitos

Docker y Bash (en Windows: Git Bash o WSL). Mantén `tool-ide.sh` y `tool-ide.defaults.yaml` en la misma carpeta.

## Uso rápido

```bash
# Crear el entorno en mi-proyecto/.nogit/tool-ide/ (fuera de git)
./tool-ide.sh init mi-proyecto
./tool-ide.sh init mi-proyecto --enable java --enable go
./tool-ide.sh init mi-proyecto --git      # entorno en .tool-ide/, versionado con el proyecto

# Dentro de la carpeta tool-ide creada
./tool-ide.sh list                # software disponible y su estado
./tool-ide.sh enable go java      # activa software y regenera el Dockerfile
./tool-ide.sh build               # construye la imagen
./tool-ide.sh run                 # levanta el contenedor
./tool-ide.sh help
```

## Actualizaciones

Este repositorio se sobrescribe con cada publicación (un único commit con la versión más reciente).
