# Documentación Funcional: PKGCN_DIRECTORIO_PROFESIONALES

## 1. Misión del Paquete
Capa de Consultas Relacionales Multi-Tabla y DML Multi-Tabla para el Directorio de Profesionales de la Salud y Turnos de Atención.
Encapsula las consultas multi-tabla con sintaxis relacional tradicional Oracle `(+)` y paginación del servidor.
**Regla Institucional de la Capa:** Todos los métodos de `pkgcn_` reciben como parámetro de entrada un payload JSON denominado obligatoriamente `p_json_entrada` y evalúan sus filtros directamente dentro de las sentencias DML/SQL utilizando la función `JSON_VALUE`. No contiene lógica de negocio ni control de transacciones (ambas responsabilidades delegadas en `pkgln_directorio_profesionales`).

---

## Método: p_consultar_profesionales_json

### 1. Descripción Funcional en Lenguaje Natural
Consulta el directorio de profesionales de la salud que se encuentran plenamente habilitados para atender en la plataforma, recibiendo el payload `p_json_entrada`, soportando paginación del lado del servidor y evaluando los filtros combinados directamente en el SQL mediante `JSON_VALUE`.

### 2. Información que Trae (Lectura / Consultas)
- **Parámetro de Entrada:** `p_json_entrada IN CLOB` (contiene `id_profesional` / `id_usuario`, `id_especialidad`, `id_convenio`, `id_tipo_aseguramiento`, `modalidad`, `busqueda`, `fecha_a_partir_de` / `fecha_inicio`, `fecha_fin`, `id_profesionales_excluir`, `pagina`, `registros_pagina`, `p_devolver_uno`).
- **Parámetro de Exclusión (`id_profesionales_excluir`):** Cadena con IDs de profesionales a excluir separados por coma (ej. `'101,102,105'`). En SQL se valida con `INSTR` delimitado por comas.
- **Parámetro de Fecha para Horarios (`fecha_a_partir_de` / `fecha_inicio`):** Evalúa los días de atención activos del profesional (`days_of_service`) a partir de la fecha provista en formato `YYYY-MM-DD`. Por defecto, si se omite, se establece en mañana (`TRUNC(f_fecha_actual + 1)`). Cuando se consulta para el día de hoy, evalúa turnos disponibles después de 3 horas de la hora actual de Bogotá (`f_fecha_actual + 3/24`).
- **Modo Aleatorio Único (`p_devolver_uno = 'S'`):** Cuando `p_devolver_uno` viene en `'S'`, ordena aleatoriamente con `DBMS_RANDOM.VALUE` y limita el resultado a 1 profesional con horario activo (`tkr_horarios_profesional.activo = 1`).
- **Tablas Consultadas:** `tkr_usuarios` (`u`), `tkr_roles_usuario` (`ru`), `tkr_horarios_profesional` (`h`), `tkr_especialidades_usuario` (`ue`), `tkr_especialidades` (`e`), `tkr_franjas_profesional` (`f`).
- **Filtros Evaluados en SQL con `JSON_VALUE`:**
  - Estado activo (`u.id_estado_usuario = 1`).
  - Rol profesional asistencial: `u.id_rol = 4` o existencia en `tkr_roles_usuario` con `id_rol = 4`.
  - Habilitación de atención: al menos una franja horaria activa en `tkr_horarios_profesional` (`activo = 1`).
  - Especialidad: `ue.id_especialidad = TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_especialidad'))`.
  - Convenio: `$.id_convenio` recibe `tkr_convenios.id_entidad_hijo`, resolviendo el convenio mediante `tkr_convenios.id` (`WHERE id_entidad_hijo = $.id_convenio`).
  - Tipo de aseguramiento: se resuelve con `COALESCE` tomando primero `tkr_entidades.id_tipo_aseguramiento` (`WHERE id = $.id_convenio`) y como respaldo `$.id_tipo_aseguramiento`, evaluando prioritariamente `tkr_franjas_profesional` y como fallback `tkr_horarios_profesional`.
  - Modalidad: `f.modalidad = UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.modalidad')))`.
  - Búsqueda textual: `LIKE '%' || UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.busqueda'))) || '%'`.
- **Datos Retornados:** Parámetro `p_json_salida` con total de registros, total de páginas, página actual y la lista de profesionales (`profesionales`) donde cada registro cuenta con la estructura estándar e idéntica de `p_consultar_detalle_profesional`: `id`, `fullName`, `trabaja_festivos`, `slug`, `gender`, `rate`, `reviews`, `specialty` (arreglo JSON nativo mediante `FORMAT JSON` con `[{ id, nombre_especialidad, tipo_especialidad }]`), `esp_subesp`, `subspecialty`, `days_of_service`, `img_url`, `specialtiesIds`, `modalidades` (arreglo JSON nativo mediante `FORMAT JSON` con `["V", "D"]`), `correo` y `telefono`.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (procedimiento de solo lectura relacional).

---

## Método: f_consultar_turnos

### 1. Descripción Funcional en Lenguaje Natural
Ejecuta la consulta relacional multi-tabla de los turnos y franjas horarias programadas para un profesional en un día específico de la semana. Recibe `p_json_entrada IN CLOB`, evalúa los filtros con `JSON_VALUE` en la cláusula `WHERE` del cursor y aplica ordenamiento preferente por convenio. Retorna un cursor abierto (`SYS_REFCURSOR`) para ser consumido por el orquestador de negocio `pkgln_`.

### 2. Información que Trae (Lectura / Consultas)
- **Parámetro de Entrada:** `p_json_entrada IN CLOB` (contiene `id_usuario`, `dia_semana`, `id_convenio`, `id_tipo_aseguramiento`, `modalidad`).
- **Tablas Consultadas:** `tkr_franjas_profesional` (`f`, fuente principal de franjas por aseguramiento y modalidad si el usuario las tiene registradas) y `tkr_horarios_profesional` (`h`, fallback si el usuario no tiene franjas).
- **Filtros Evaluados en SQL con `JSON_VALUE`:**
  - Identificador de usuario del profesional: `id_usuario = TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario'))`.
  - Día canónico de la semana: `dia_semana = JSON_VALUE(p_json_entrada, '$.dia_semana')`.
  - Registro de horario o franja activo: `activo = 1`.
  - Filtro opcional por convenio: `id_convenio = TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio'))`.
  - Filtro opcional por tipo de aseguramiento: `id_tipo_aseguramiento = TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_tipo_aseguramiento'))`.
  - Filtro opcional por modalidad: `modalidad = UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.modalidad')))`.
- **Campos del Cursor:** `id`, `hora_desde`, `hora_hasta`, `id_convenio`, `id_tipo_aseguramiento`, `fecha_inicial`, `fecha_final`.
- **Orden:** Prioridad del convenio consultado (`CASE WHEN h.id_convenio = TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio')) THEN 1 ELSE 2 END`), seguido por orden cronológico de `hora_desde`.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (función de solo lectura relacional).

---

## Método: p_consultar_filtros_catalogo_json

### 1. Descripción Funcional en Lenguaje Natural
Recupera los catálogos maestros necesarios para alimentar los selectores de búsqueda del directorio asistencial.

### 2. Información que Trae (Lectura / Consultas)
- **Parámetro de Entrada:** `p_json_entrada IN CLOB DEFAULT NULL`.
- **Tablas Consultadas:** `tkr_especialidades`, `tkr_convenios` (`estado = 'A'`), `tkr_tipos_aseguramiento`.
- **Datos Retornados:** Parámetro `p_json_salida` con arreglos JSON de especialidades, convenios, tipos de aseguramiento y modalidades de atención disponibles.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (procedimiento de solo lectura relacional).

---

## Método: p_consultar_detalle_profesional

### 1. Descripción Funcional en Lenguaje Natural
Consulta la información de perfil y ficha técnica detallada de un profesional médico específico al ser seleccionado en el directorio. Recibe `p_json_entrada IN CLOB` y evalúa el identificador mediante `TO_NUMBER(NVL(JSON_VALUE(p_json_entrada, '$.id_usuario'), JSON_VALUE(p_json_entrada, '$.id')))`.

### 2. Información que Trae (Lectura / Consultas)
- **Parámetro de Entrada:** `p_json_entrada IN CLOB` (contiene `id_usuario` o `id`).
- **Tablas Consultadas:** `tkr_usuarios` (`u`), `tkr_encuesta_paciente` (`ep`), `tkr_citas` (`ct`), `tkr_cita_usuarios` (`cu`), `tkr_especialidades_usuario` (`eu`/`eud`), `tkr_especialidades` (`e`), `tkr_subespecialidad_usu` (`sue`).
- **Filtros Evaluados en SQL con `JSON_VALUE`:**
  - `u.id = TO_NUMBER(NVL(JSON_VALUE(p_json_entrada, '$.id_usuario'), JSON_VALUE(p_json_entrada, '$.id')))`.
- **Funciones Utilitarias / Acceso Invocadas:** `f_nombre_subespecialidades_usuario`, `f_archivo_foto`, `pkgca_tkr_parametros.f_consulta_valor`, `pkgcn_perfil_profesional.f_ids_especialidades_usuario`.
- **Datos Retornados:** Payload JSON con estructura completa: `id`, `fullName`, `trabaja_festivos`, `slug`, `gender`, `rate`, `reviews`, `specialty`, `esp_subesp`, `subspecialty`, `days_of_service`, `img_url`, `specialtiesIds`.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (procedimiento de solo lectura relacional).

---

## Método: f_dias_servicio_profesional

### 1. Descripción Funcional en Lenguaje Natural
Calcula y concatena ordenadamente los días canónicos de la semana (`'LU', 'MA', 'MI', 'JU', 'VI', 'SA', 'DO'`) en los cuales el profesional tiene turnos de atención configurados y activos en la tabla `tkr_horarios_profesional` para el rango de fechas consultado (`p_fecha_inicio` a `p_fecha_fin`). El cálculo se basa exclusivamente en los horarios programados del profesional, independientemente de si los intervalos de cita se encuentran libres u ocupados en el bitmap.

### 2. Información que Trae (Lectura / Consultas)
- **Parámetros de Entrada:**
  - `p_id_usuario IN NUMBER`: Identificador del usuario profesional.
  - `p_fecha_inicio IN VARCHAR2 DEFAULT NULL`: Fecha inicial del rango de consulta (formato `YYYY-MM-DD` o `DD/MM/YYYY`, por defecto fecha actual).
  - `p_fecha_fin IN VARCHAR2 DEFAULT NULL`: Fecha final del rango de consulta (por defecto `p_fecha_inicio + 6`).
  - `p_id_convenio IN NUMBER DEFAULT NULL`: Filtro opcional por convenio.
  - `p_id_aseg IN NUMBER DEFAULT NULL`: Filtro opcional por tipo de aseguramiento.
- **Tablas Consultadas:** `tkr_horarios_profesional` (`h`).
- **Lógica de Evaluación:**
  - Verifica vigencias de horarios (`fecha_inicial` y `fecha_final`).
  - Si el rango es menor a 7 días, valida mediante generador de calendario en memoria que el día de la semana específico coincida con alguna fecha calendario del rango.
  - Agrupa y ordena los días de la semana de forma canónica (Lunes a Domingo).
- **Datos Retornados:** Cadena de texto formateada con los días separados por coma (e.g., `'LU, MA, MI'`). Si no registra horarios en el rango, retorna `NULL`.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (función determinística de solo lectura relacional).


---

## Método: f_consultar_franjas_capacidad

### 1. Descripción Funcional en Lenguaje Natural
Consulta las franjas horarias activas de un profesional para un día de la semana (y modalidad opcional) cruzando con `tkr_convenios` y `tkr_tipos_aseguramiento` mediante uniones tradicionales `(+)`. Prioriza `tkr_franjas_profesional` y usa `tkr_horarios_profesional` como fallback si el profesional no tiene franjas activas.

### 2. Información que Trae (Lectura / Consultas)
- **Parámetro de Entrada:** `p_json_entrada IN CLOB` (`id_usuario`, `dia_semana`, `modalidad`).
- **Tablas Consultadas:** `tkr_franjas_profesional`, `tkr_horarios_profesional`, `tkr_convenios`, `tkr_tipos_aseguramiento`.
- **Campos del Cursor (`SYS_REFCURSOR`):** `id`, `hora_desde`, `hora_hasta`, `id_convenio`, `nombre_convenio`, `id_tipo_aseguramiento`, `tipo_aseguramiento`, `fecha_inicial`, `fecha_final`.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (función de solo lectura).


---

## Método: f_consultar_prof_x_especialidad

### 1. Descripción Funcional en Lenguaje Natural
Consulta los profesionales activos con rol asistencial y franjas u horarios activos asociados a una especialidad específica (`id_especialidad`).

### 2. Información que Trae (Lectura / Consultas)
- **Parámetro de Entrada:** `p_json_entrada IN CLOB` (`id_especialidad`).
- **Tablas Consultadas:** `tkr_usuarios`, `tkr_especialidades_usuario`, `tkr_especialidades`, `tkr_roles_usuario`, `tkr_franjas_profesional`, `tkr_horarios_profesional`.
- **Campos del Cursor (`SYS_REFCURSOR`):** `id_usuario`, `nombre_especialidad`.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (función de solo lectura).


---

## Método: f_consultar_ids_candidatos

### 1. Descripción Funcional en Lenguaje Natural
Consulta ligera que retorna únicamente los identificadores (`u.id`) de los profesionales habilitados que cumplen los filtros del payload JSON, sin calcular fotografías, reseñas, especialidades ni días de servicio. Utilizada por `pkgln_directorio_profesionales` en modo aleatorio (`p_devolver_uno = 'S'`).

### 2. Información que Trae (Lectura / Consultas)
- **Parámetro de Entrada:** `p_json_entrada IN CLOB` (mismos filtros de `p_consultar_profesionales_json`).
- **Tablas Consultadas:** `tkr_usuarios`, `tkr_roles_usuario`, `tkr_horarios_profesional`, `tkr_especialidades_usuario`, `tkr_franjas_profesional`, `tkr_convenios`, `tkr_entidades`.
- **Campos del Cursor (`SYS_REFCURSOR`):** `id`.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (función de solo lectura).


---

## Método: f_consultar_turnos_rango

### 1. Descripción Funcional en Lenguaje Natural
Consulta todos los turnos activos de un profesional para todos los días de la semana en una sola ejecución, retornando tanto `tkr_franjas_profesional` (`origen = 'F'`) como `tkr_horarios_profesional` (`origen = 'H'`) para que el orquestador aplique franja cuando exista una vigente para el día evaluado y haga fallback a horario cuando no exista franja vigente.

### 2. Información que Trae (Lectura / Consultas)
- **Parámetro de Entrada:** `p_json_entrada IN CLOB` (`id_usuario`, `id_convenio`, `id_tipo_aseguramiento`, `modalidad`).
- **Tablas Consultadas:** `tkr_franjas_profesional`, `tkr_horarios_profesional`, `tkr_convenios`, `tkr_entidades`.
- **Campos del Cursor (`SYS_REFCURSOR`):** `origen` (`'F'`/`'H'`), `dia_semana`, `id`, `hora_desde`, `hora_hasta`, `id_convenio`, `id_tipo_aseguramiento`, `fecha_inicial`, `fecha_final`.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (función de solo lectura).


---

## Método: f_consultar_bitmaps_rango

### 1. Descripción Funcional en Lenguaje Natural
Consulta todos los vectores `bitmap_ocupado` de un profesional en un rango de fechas (`fecha_inicio` a `fecha_fin`) combinando `tkr_disponibilidad_bitmap` con las citas activas de `tkr_citas` (`id_estado_cita = 2` o `id_estado_cita IN (1, 13)` cuando `tkr_entidades.reservar_agenda = 'S'`), sin filtrar por aseguramiento, convenio o modalidad.

### 2. Información que Trae (Lectura / Consultas)
- **Parámetro de Entrada:** `p_json_entrada IN CLOB` (`id_usuario`, `fecha_inicio`, `fecha_fin`).
- **Tablas Consultadas:** `tkr_disponibilidad_bitmap`, `tkr_citas`, `tkr_cita_usuarios`, `tkr_entidades`.
- **Campos del Cursor (`SYS_REFCURSOR`):** `fecha_str` (`YYYY-MM-DD`), `bitmap_ocupado`.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (función de solo lectura).


---

## Método: f_consultar_ausencias_rango

### 1. Descripción Funcional en Lenguaje Natural
Consulta las ausencias programadas de un profesional que se solapan con un rango de fechas (`fecha_inicio` a `fecha_fin`) en una sola ejecución.

### 2. Información que Trae (Lectura / Consultas)
- **Parámetro de Entrada:** `p_json_entrada IN CLOB` (`id_usuario`, `fecha_inicio`, `fecha_fin`).
- **Tablas Consultadas:** `tkr_ausencias_profesional`.
- **Campos del Cursor (`SYS_REFCURSOR`):** `fecha_inicial`, `fecha_final`.

### 3. Información que Modifica (Escritura / DML)
- No realiza operaciones DML (función de solo lectura).
