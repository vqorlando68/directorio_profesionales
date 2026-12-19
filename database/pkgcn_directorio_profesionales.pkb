CREATE OR REPLACE PACKAGE BODY            pkgcn_directorio_profesionales AS
    /*
    || =========================================================================
    || Paquete: pkgcn_directorio_profesionales (Body)
    || Propósito: Implementación de consultas relacionales multi-tabla y DML
    ||            para el directorio de profesionales y turnos de atención.
    || Estándar: oracle-plsql-architecture
    || Reglas:
    ||   - Recibe siempre un payload JSON (p_json_entrada) y evalúa los filtros
    ||     en las sentencias DML/SQL directamente mediante JSON_VALUE.
    ||   - Cero lógica de negocio (toda decisión funcional reside en pkgln_).
    ||   - Cero control transaccional (p_do_commit y ROLLBACK en pkgln_).
    ||   - Sintaxis tradicional Oracle con uniones (+) obligatorias.
    || =========================================================================
    */

    -- Función auxiliar para obtener los días de la semana con horario activo en un rango de fechas
    FUNCTION f_dias_servicio_profesional (
        p_id_usuario   IN NUMBER,
        p_fecha_inicio IN VARCHAR2 DEFAULT NULL,
        p_fecha_fin    IN VARCHAR2 DEFAULT NULL,
        p_id_convenio  IN NUMBER DEFAULT NULL,
        p_id_aseg      IN NUMBER DEFAULT NULL
    ) RETURN VARCHAR2 IS
        v_dias          VARCHAR2(200);
        v_f_ini         DATE;
        v_f_fin         DATE;
        v_fecha_act     DATE := f_fecha_actual;
        v_trunc_act     DATE := TRUNC(v_fecha_act);
        v_hora_limite   VARCHAR2(5) := TO_CHAR(v_fecha_act + (3 / 24), 'HH24:MI');
        v_id_aseg_eff   NUMBER := p_id_aseg;
    BEGIN
        IF p_id_convenio IS NOT NULL THEN
            BEGIN
                SELECT e.id_tipo_aseguramiento
                  INTO v_id_aseg_eff
                  FROM tkr_entidades e
                 WHERE e.id = p_id_convenio
                   AND ROWNUM = 1;
            EXCEPTION
                WHEN NO_DATA_FOUND THEN
                    v_id_aseg_eff := p_id_aseg;
            END;
            v_id_aseg_eff := COALESCE(v_id_aseg_eff, p_id_aseg);
        END IF;

        IF p_fecha_inicio IS NOT NULL THEN
            IF INSTR(p_fecha_inicio, '/') > 0 THEN
                v_f_ini := TRUNC(TO_DATE(SUBSTR(p_fecha_inicio, 1, 10), 'DD/MM/YYYY'));
            ELSE
                v_f_ini := TRUNC(TO_DATE(SUBSTR(p_fecha_inicio, 1, 10), 'YYYY-MM-DD'));
            END IF;
        ELSE
            v_f_ini := v_trunc_act + 1; -- Por defecto mañana
        END IF;

        IF p_fecha_fin IS NOT NULL THEN
            IF INSTR(p_fecha_fin, '/') > 0 THEN
                v_f_fin := TRUNC(TO_DATE(SUBSTR(p_fecha_fin, 1, 10), 'DD/MM/YYYY'));
            ELSE
                v_f_fin := TRUNC(TO_DATE(SUBSTR(p_fecha_fin, 1, 10), 'YYYY-MM-DD'));
            END IF;
        ELSE
            v_f_fin := v_f_ini + 6;
        END IF;

        IF v_f_fin < v_f_ini THEN
            v_f_fin := v_f_ini;
        END IF;

        SELECT LISTAGG(d.dia_semana, ', ') WITHIN GROUP (
                   ORDER BY CASE d.dia_semana 
                              WHEN 'LU' THEN 1 
                              WHEN 'MA' THEN 2 
                              WHEN 'MI' THEN 3 
                              WHEN 'JU' THEN 4 
                              WHEN 'VI' THEN 5 
                              WHEN 'SA' THEN 6 
                              WHEN 'DO' THEN 7 
                              ELSE 8 
                            END
               )
          INTO v_dias
          FROM (
              SELECT DISTINCT h.dia_semana
                FROM (
                    SELECT f.dia_semana, f.fecha_inicial, f.fecha_final, f.id_convenio, f.id_tipo_aseguramiento, f.hora_hasta
                      FROM tkr_franjas_profesional f
                     WHERE f.id_usuario = p_id_usuario
                       AND f.activo = 1
                    UNION ALL
                    SELECT h0.dia_semana, h0.fecha_inicial, h0.fecha_final, h0.id_convenio, h0.id_tipo_aseguramiento, h0.hora_hasta
                      FROM tkr_horarios_profesional h0
                     WHERE h0.id_usuario = p_id_usuario
                       AND h0.activo = 1
                       AND NOT EXISTS (
                           SELECT 1
                             FROM tkr_franjas_profesional f3
                            WHERE f3.id_usuario = p_id_usuario
                              AND f3.dia_semana = h0.dia_semana
                              AND f3.activo = 1
                              AND TRUNC(NVL(f3.fecha_inicial, v_f_ini)) <= v_f_fin
                              AND TRUNC(NVL(f3.fecha_final, v_f_fin)) >= v_f_ini
                       )
                ) h
               WHERE (p_id_convenio IS NULL OR h.id_convenio IS NULL OR h.id_convenio IN (SELECT co.id FROM tkr_convenios co WHERE co.id_entidad_hijo = p_id_convenio))
                 AND (v_id_aseg_eff IS NULL OR h.id_tipo_aseguramiento = v_id_aseg_eff OR h.id_tipo_aseguramiento IS NULL)
                 AND TRUNC(NVL(h.fecha_inicial, v_f_ini)) <= v_f_fin
                 AND TRUNC(NVL(h.fecha_final, v_f_fin)) >= v_f_ini
                 AND (
                     (v_f_ini > v_trunc_act AND v_f_fin - v_f_ini >= 6)
                     OR EXISTS (
                         SELECT 1
                           FROM (
                               SELECT v_f_ini + LEVEL - 1 AS cal_dia
                                 FROM DUAL
                              CONNECT BY LEVEL <= LEAST(v_f_fin - v_f_ini + 1, 366)
                           ) c
                          WHERE CASE UPPER(SUBSTR(TRIM(TO_CHAR(c.cal_dia, 'DY', 'NLS_DATE_LANGUAGE=SPANISH')), 1, 2))
                                  WHEN 'LU' THEN 'LU'
                                  WHEN 'MA' THEN 'MA'
                                  WHEN 'MI' THEN 'MI'
                                  WHEN 'JU' THEN 'JU'
                                  WHEN 'VI' THEN 'VI'
                                  WHEN 'SÁ' THEN 'SA'
                                  WHEN 'SA' THEN 'SA'
                                  WHEN 'DO' THEN 'DO'
                                  ELSE 'LU'
                                END = h.dia_semana
                            AND TRUNC(NVL(h.fecha_inicial, c.cal_dia)) <= c.cal_dia
                            AND TRUNC(NVL(h.fecha_final, c.cal_dia)) >= c.cal_dia
                            AND (
                                c.cal_dia > v_trunc_act
                                OR (
                                    c.cal_dia = v_trunc_act
                                    AND h.hora_hasta >= v_hora_limite
                                )
                            )
                     )
                 )
          ) d;

        RETURN v_dias;
    EXCEPTION
        WHEN OTHERS THEN
            RETURN NULL;
    END f_dias_servicio_profesional;

    -- 1. Consultar directorio paginado de profesionales habilitados con filtros multi-tabla
    PROCEDURE p_consultar_profesionales_json (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_limite             NUMBER;
        v_pagina             NUMBER;
        v_offset             NUMBER;
        v_total_registros    NUMBER := 0;
        v_total_paginas      NUMBER := 0;
        v_devolver_uno       VARCHAR2(5);
        v_json_arr           CLOB;
        v_id_especialidad    NUMBER;
        v_id_convenio        NUMBER;
        v_id_tipo_aseg_in    NUMBER;
        v_id_tipo_aseg_eff   NUMBER;
        v_modalidad          VARCHAR2(20);
        v_busqueda           VARCHAR2(200);
        v_busqueda_like      VARCHAR2(210);
        v_excluir            VARCHAR2(4000);
        v_excluir_csv        VARCHAR2(4010);
        v_id_profesional     NUMBER;
        v_fecha_ini_str      VARCHAR2(30);
        v_fecha_fin_str      VARCHAR2(30);
        v_url_base           VARCHAR2(500);
    BEGIN
        v_devolver_uno := UPPER(TRIM(COALESCE(
            JSON_VALUE(p_json_entrada, '$.p_devolver_uno'),
            JSON_VALUE(p_json_entrada, '$.devolver_uno'),
            'N'
        )));

        IF v_devolver_uno = 'S' THEN
            v_limite := NVL(TO_NUMBER(JSON_VALUE(p_json_entrada, '$.registros_pagina')), 1);
            v_pagina := 1;
            v_offset := 0;
        ELSE
            v_limite := NVL(TO_NUMBER(JSON_VALUE(p_json_entrada, '$.registros_pagina')), NVL(TO_NUMBER(JSON_VALUE(p_json_entrada, '$.registros_por_pagina')), 12));
            IF v_limite <= 0 THEN
                v_limite := 12;
            END IF;

            v_pagina := GREATEST(NVL(TO_NUMBER(JSON_VALUE(p_json_entrada, '$.pagina')), 1), 1);
            v_offset := (v_pagina - 1) * v_limite;
        END IF;

        -- Extraer filtros JSON una sola vez para evitar re-evaluación por fila
        v_id_especialidad := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_especialidad'));
        v_id_convenio     := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio'));
        v_id_tipo_aseg_in := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_tipo_aseguramiento'));
        v_modalidad       := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.modalidad')));
        v_busqueda        := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.busqueda')));
        IF v_busqueda IS NOT NULL THEN
            v_busqueda_like := '%' || v_busqueda || '%';
        END IF;
        v_excluir := REPLACE(JSON_VALUE(p_json_entrada, '$.id_profesionales_excluir'), ' ', '');
        IF v_excluir IS NOT NULL THEN
            v_excluir_csv := ',' || v_excluir || ',';
        END IF;
        v_id_profesional  := TO_NUMBER(COALESCE(JSON_VALUE(p_json_entrada, '$.id_profesional'), JSON_VALUE(p_json_entrada, '$.id_usuario')));
        v_fecha_ini_str   := COALESCE(
            JSON_VALUE(p_json_entrada, '$.fecha_a_partir_de'),
            JSON_VALUE(p_json_entrada, '$.fecha_inicio'),
            JSON_VALUE(p_json_entrada, '$.fecha_desde'),
            JSON_VALUE(p_json_entrada, '$.fecha_inicial'),
            JSON_VALUE(p_json_entrada, '$.fecha')
        );
        v_fecha_fin_str   := COALESCE(
            JSON_VALUE(p_json_entrada, '$.fecha_fin'),
            JSON_VALUE(p_json_entrada, '$.fecha_hasta'),
            JSON_VALUE(p_json_entrada, '$.fecha_final')
        );

        -- Resolver tipo de aseguramiento efectivo una sola vez
        v_id_tipo_aseg_eff := v_id_tipo_aseg_in;
        IF v_id_convenio IS NOT NULL THEN
            BEGIN
                SELECT e.id_tipo_aseguramiento
                  INTO v_id_tipo_aseg_eff
                  FROM tkr_entidades e
                 WHERE e.id = v_id_convenio
                   AND ROWNUM = 1;
            EXCEPTION
                WHEN NO_DATA_FOUND THEN
                    v_id_tipo_aseg_eff := v_id_tipo_aseg_in;
            END;
            v_id_tipo_aseg_eff := COALESCE(v_id_tipo_aseg_eff, v_id_tipo_aseg_in);
        END IF;

        -- Obtener URL base de fotos una sola vez
        v_url_base := pkgca_tkr_parametros.f_consulta_valor(-7);

        -- Consulta única paginada con COUNT(1) OVER() y extracción relacional JSON de profesionales
        SELECT NVL(MAX(prof.total_registros), 0),
               COALESCE(
                   JSON_ARRAYAGG(
                       JSON_OBJECT(
                           'id'               VALUE prof.id,
                           'id_usuario'       VALUE prof.id,
                           'fullName'         VALUE TRIM(prof.nombres || ' ' || prof.apellidos),
                           'nombre_completo'  VALUE TRIM(prof.nombres || ' ' || prof.apellidos),
                           'trabaja_festivos' VALUE NVL(prof.trabaja_festivos, 'N'),
                           'slug'             VALUE prof.usuario,
                           'gender'           VALUE DECODE(prof.id_genero, 1, 'Masculino', 2, 'Femenino', 3, 'Otro', NULL),
                           'rate'             VALUE rev.rate,
                           'reviews'          VALUE NVL(rev.reviews, 0),
                           'specialty'        VALUE (
                               SELECT COALESCE(
                                          JSON_ARRAYAGG(
                                              JSON_OBJECT(
                                                  'id'                  VALUE e.id,
                                                  'nombre_especialidad' VALUE e.nombre_especialidad,
                                                  'tipo_especialidad'   VALUE e.tipo_especialidad
                                              )
                                              RETURNING CLOB
                                          ),
                                          TO_CLOB('[]')
                                      )
                                 FROM tkr_especialidades_usuario eu,
                                      tkr_especialidades         e
                                WHERE eu.id_usuario      = prof.id
                                  AND e.id               = eu.id_especialidad
                            ) FORMAT JSON,
                           'esp_subesp'       VALUE f_nombre_subespecialidades_usuario(prof.id),
                           'subspecialty'     VALUE (
                               SELECT sue.subespecialidad
                                 FROM tkr_especialidades_usuario eud,
                                      tkr_subespecialidad_usu    sue
                                WHERE eud.id_usuario             = prof.id
                                  AND sue.id_especialidad_usuario = eud.id
                                  AND ROWNUM                     = 1
                           ),
                            'days_of_service'  VALUE f_dias_servicio_profesional(
                                                     prof.id,
                                                     v_fecha_ini_str,
                                                     v_fecha_fin_str,
                                                     v_id_convenio,
                                                     v_id_tipo_aseg_in
                                                 ),
                           'img_url'          VALUE v_url_base || NVL(f_archivo_foto(prof.id), 'logo_circulo.png'),
                           'specialtiesIds'   VALUE pkgcn_perfil_profesional.f_ids_especialidades_usuario(prof.id),
                           'modalidades'      VALUE (
                               SELECT JSON_ARRAYAGG(m.modalidad RETURNING CLOB)
                                  FROM (
                                      SELECT DISTINCT f.id_usuario, NVL(f.modalidad, 'TODAS') AS modalidad
                                        FROM tkr_franjas_profesional f
                                       WHERE f.activo = 1
                                  ) m
                                 WHERE m.id_usuario = prof.id
                            ) FORMAT JSON,
                           'correo'           VALUE prof.correo_electronico,
                           'telefono'         VALUE prof.telefono
                       )
                       RETURNING CLOB
                   ),
                   TO_CLOB('[]')
               )
          INTO v_total_registros,
               v_json_arr
          FROM (
              SELECT u.id,
                     u.usuario,
                     u.id_genero,
                     u.nombres,
                     u.apellidos,
                     u.correo_electronico,
                     u.telefono,
                     u.trabaja_festivos,
                     COUNT(1) OVER() AS total_registros
                FROM tkr_usuarios u
               WHERE u.id_estado_usuario = 1
                 AND (
                     u.id_rol = 4 
                     OR EXISTS (SELECT 1 FROM tkr_roles_usuario ru WHERE ru.id_usuario = u.id AND ru.id_rol = 4)
                 )
                 AND EXISTS (
                     SELECT 1 
                       FROM tkr_horarios_profesional h 
                      WHERE h.id_usuario = u.id 
                        AND h.activo = 1
                 )
                 AND (
                     v_id_especialidad IS NULL 
                     OR EXISTS (
                         SELECT 1 
                           FROM tkr_especialidades_usuario ue 
                          WHERE ue.id_usuario = u.id 
                            AND ue.id_especialidad = v_id_especialidad
                     )
                 )
                 AND (
                     v_id_convenio IS NULL
                     OR EXISTS (
                         SELECT 1 
                           FROM tkr_horarios_profesional h
                          WHERE h.id_usuario = u.id
                            AND h.activo = 1
                            AND (h.id_convenio IS NULL OR h.id_convenio IN (SELECT co.id FROM tkr_convenios co WHERE co.id_entidad_hijo = v_id_convenio))
                     )
                 )
                 AND (
                     v_id_tipo_aseg_eff IS NULL
                     OR EXISTS (
                         SELECT 1 
                           FROM tkr_franjas_profesional f
                          WHERE f.id_usuario = u.id
                            AND f.activo = 1
                            AND (f.id_tipo_aseguramiento = v_id_tipo_aseg_eff OR f.id_tipo_aseguramiento IS NULL)
                     )
                     OR (
                         NOT EXISTS (
                             SELECT 1
                               FROM tkr_franjas_profesional f2
                              WHERE f2.id_usuario = u.id
                                AND f2.activo = 1
                                AND TRUNC(NVL(f2.fecha_final, TRUNC(f_fecha_actual))) >= TRUNC(f_fecha_actual)
                         )
                         AND EXISTS (
                             SELECT 1 
                               FROM tkr_horarios_profesional h
                              WHERE h.id_usuario = u.id
                                AND h.activo = 1
                                AND (h.id_tipo_aseguramiento = v_id_tipo_aseg_eff OR h.id_tipo_aseguramiento IS NULL)
                         )
                     )
                 )
                 AND (
                     v_modalidad IS NULL
                     OR EXISTS (
                         SELECT 1 
                           FROM tkr_franjas_profesional f
                          WHERE f.id_usuario = u.id
                            AND f.activo = 1
                            AND (f.modalidad = v_modalidad OR f.modalidad IS NULL)
                     )
                 )
                 AND (
                     v_busqueda_like IS NULL
                     OR UPPER(u.nombres || ' ' || u.apellidos) LIKE v_busqueda_like
                     OR UPPER(u.correo_electronico) LIKE v_busqueda_like
                 )
                 AND (
                     v_excluir_csv IS NULL
                     OR INSTR(v_excluir_csv, ',' || TO_CHAR(u.id) || ',') = 0
                 )
                 AND (
                     v_id_profesional IS NULL
                     OR u.id = v_id_profesional
                 )
                ORDER BY CASE WHEN v_devolver_uno = 'S' THEN DBMS_RANDOM.VALUE ELSE 0 END,
                         u.nombres ASC,
                         u.apellidos ASC
              OFFSET v_offset ROWS
               FETCH NEXT v_limite ROWS ONLY
          ) prof,
          (
              SELECT cu.id_usuario_atiende,
                     LEAST(ROUND(AVG(ep.satisfacion_medico), 1), 5) AS rate,
                     COUNT(1) AS reviews
                FROM tkr_encuesta_paciente ep,
                     tkr_citas             ct,
                     tkr_cita_usuarios     cu
               WHERE ep.id_cita = ct.id
                 AND ct.id      = cu.id_cita
               GROUP BY cu.id_usuario_atiende
          ) rev
         WHERE rev.id_usuario_atiende(+) = prof.id;

        v_total_paginas := CEIL(v_total_registros / v_limite);

        SELECT JSON_OBJECT(
                   'codigo'           VALUE 0,
                   'mensaje'          VALUE 'Directorio consultado exitosamente',
                   'total_registros'  VALUE v_total_registros,
                   'total_paginas'    VALUE v_total_paginas,
                   'pagina_actual'    VALUE v_pagina,
                   'registros_pagina' VALUE v_limite,
                   'profesionales'    VALUE JSON_QUERY(v_json_arr, '$' RETURNING CLOB)
                   RETURNING CLOB
               )
          INTO p_json_salida
          FROM DUAL;
    END p_consultar_profesionales_json;

    -- 2. Consultar turnos multi-tabla de un profesional para un día de la semana
    -- Recibe p_json_entrada y evalúa los filtros directamente con JSON_VALUE
    FUNCTION f_consultar_turnos (
        p_json_entrada IN CLOB
    ) RETURN SYS_REFCURSOR IS
        v_cursor           SYS_REFCURSOR;
        v_id_usuario       NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario'));
        v_dia_semana       VARCHAR2(10) := JSON_VALUE(p_json_entrada, '$.dia_semana');
        v_fecha_str        VARCHAR2(20) := JSON_VALUE(p_json_entrada, '$.fecha');
        v_fecha            DATE;
        v_id_convenio      NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio'));
        v_id_tipo_aseg_in  NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_tipo_aseguramiento'));
        v_id_tipo_aseg_eff NUMBER;
        v_modalidad        VARCHAR2(20) := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.modalidad')));
    BEGIN
        IF v_fecha_str IS NOT NULL THEN
            BEGIN
                IF INSTR(v_fecha_str, '/') > 0 THEN
                    v_fecha := TRUNC(TO_DATE(SUBSTR(v_fecha_str, 1, 10), 'DD/MM/YYYY'));
                ELSE
                    v_fecha := TRUNC(TO_DATE(SUBSTR(v_fecha_str, 1, 10), 'YYYY-MM-DD'));
                END IF;
            EXCEPTION
                WHEN OTHERS THEN
                    v_fecha := NULL;
            END;
        END IF;

        v_id_tipo_aseg_eff := v_id_tipo_aseg_in;
        IF v_id_convenio IS NOT NULL THEN
            BEGIN
                SELECT e.id_tipo_aseguramiento
                  INTO v_id_tipo_aseg_eff
                  FROM tkr_entidades e
                 WHERE e.id = v_id_convenio
                   AND ROWNUM = 1;
            EXCEPTION
                WHEN NO_DATA_FOUND THEN
                    v_id_tipo_aseg_eff := v_id_tipo_aseg_in;
            END;
            v_id_tipo_aseg_eff := COALESCE(v_id_tipo_aseg_eff, v_id_tipo_aseg_in);
        END IF;

        OPEN v_cursor FOR
            SELECT turnos.id,
                   turnos.hora_desde,
                   turnos.hora_hasta,
                   turnos.id_convenio,
                   turnos.id_tipo_aseguramiento,
                   turnos.fecha_inicial,
                   turnos.fecha_final
              FROM (
                  SELECT f.id,
                         f.hora_desde,
                         f.hora_hasta,
                         f.id_convenio,
                         f.id_tipo_aseguramiento,
                         f.fecha_inicial,
                         f.fecha_final
                    FROM tkr_franjas_profesional f
                   WHERE f.id_usuario = v_id_usuario
                     AND f.dia_semana = v_dia_semana
                     AND f.activo = 1
                     AND (
                         v_id_convenio IS NULL 
                         OR f.id_convenio IS NULL
                         OR f.id_convenio IN (SELECT co.id FROM tkr_convenios co WHERE co.id_entidad_hijo = v_id_convenio)
                     )
                     AND (
                         v_id_tipo_aseg_eff IS NULL 
                         OR f.id_tipo_aseguramiento = v_id_tipo_aseg_eff
                         OR f.id_tipo_aseguramiento IS NULL
                     )
                     AND (
                         v_modalidad IS NULL 
                         OR f.modalidad = v_modalidad 
                         OR f.modalidad IS NULL
                     )
                  UNION ALL
                  SELECT h.id,
                         h.hora_desde,
                         h.hora_hasta,
                         h.id_convenio,
                         h.id_tipo_aseguramiento,
                         h.fecha_inicial,
                         h.fecha_final
                    FROM tkr_horarios_profesional h
                   WHERE h.id_usuario = v_id_usuario
                     AND h.dia_semana = v_dia_semana
                     AND h.activo = 1
                     AND (
                         v_id_convenio IS NULL 
                         OR h.id_convenio IS NULL
                         OR h.id_convenio IN (SELECT co.id FROM tkr_convenios co WHERE co.id_entidad_hijo = v_id_convenio)
                     )
                     AND (
                         v_id_tipo_aseg_eff IS NULL 
                         OR h.id_tipo_aseguramiento = v_id_tipo_aseg_eff
                         OR h.id_tipo_aseguramiento IS NULL
                     )
                     AND NOT EXISTS (
                         SELECT 1 
                           FROM tkr_franjas_profesional f3 
                          WHERE f3.id_usuario = h.id_usuario 
                            AND f3.dia_semana = h.dia_semana
                            AND f3.activo = 1
                            AND (
                                v_fecha IS NULL
                                OR (
                                    TRUNC(NVL(f3.fecha_inicial, v_fecha)) <= v_fecha
                                    AND TRUNC(NVL(f3.fecha_final, v_fecha)) >= v_fecha
                                )
                            )
                     )
              ) turnos
             ORDER BY CASE 
                        WHEN v_id_convenio IS NOT NULL 
                             AND turnos.id_convenio IN (SELECT co.id FROM tkr_convenios co WHERE co.id_entidad_hijo = v_id_convenio)
                        THEN 1 
                        ELSE 2 
                      END,
                      turnos.hora_desde ASC;

        RETURN v_cursor;
    END f_consultar_turnos;

    -- 3. Consultar catálogos para filtros del directorio (especialidades, convenios, aseguramientos)
    PROCEDURE p_consultar_filtros_catalogo_json (
        p_json_entrada IN  CLOB DEFAULT NULL,
        p_json_salida  OUT CLOB
    ) IS
        v_json_especialidades CLOB;
        v_json_convenios      CLOB;
        v_json_aseguramientos CLOB;
    BEGIN
        -- Especialidades activas
        SELECT COALESCE(
                   JSON_ARRAYAGG(
                       JSON_OBJECT(
                           'id'     VALUE e.id,
                           'nombre' VALUE e.nombre_especialidad
                       )
                       ORDER BY e.nombre_especialidad ASC
                       RETURNING CLOB
                   ),
                   TO_CLOB('[]')
               )
          INTO v_json_especialidades
          FROM tkr_especialidades e;

        -- Convenios activos
        SELECT COALESCE(
                   JSON_ARRAYAGG(
                       JSON_OBJECT(
                           'id'              VALUE c.id,
                           'id_entidad_hijo' VALUE c.id_entidad_hijo,
                           'nombre'          VALUE c.nombre_convenio
                       )
                       ORDER BY c.nombre_convenio ASC
                       RETURNING CLOB
                   ),
                   TO_CLOB('[]')
               )
          INTO v_json_convenios
          FROM tkr_convenios c
         WHERE c.estado = 'A';

        -- Tipos de aseguramiento
        SELECT COALESCE(
                   JSON_ARRAYAGG(
                       JSON_OBJECT(
                           'id'     VALUE t.id,
                           'nombre' VALUE t.tipo_aseguramiento
                       )
                       ORDER BY t.id ASC
                       RETURNING CLOB
                   ),
                   TO_CLOB('[]')
               )
          INTO v_json_aseguramientos
          FROM tkr_tipos_aseguramiento t;

        SELECT JSON_OBJECT(
                   'codigo'              VALUE 0,
                   'mensaje'             VALUE 'Catálogos consultados exitosamente',
                   'especialidades'      VALUE JSON_QUERY(v_json_especialidades, '$' RETURNING CLOB),
                   'convenios'           VALUE JSON_QUERY(v_json_convenios, '$' RETURNING CLOB),
                   'tipos_aseguramiento' VALUE JSON_QUERY(v_json_aseguramientos, '$' RETURNING CLOB),
                   'modalidades'         VALUE JSON_ARRAY(
                                                   JSON_OBJECT('codigo' VALUE 'V', 'nombre' VALUE 'Virtual'),
                                                   JSON_OBJECT('codigo' VALUE 'D', 'nombre' VALUE 'Domiciliaria')
                                               )
                   RETURNING CLOB
               )
          INTO p_json_salida
          FROM DUAL;
    END p_consultar_filtros_catalogo_json;

    -- 4. Consultar información detallada del profesional seleccionado
    -- Recibe p_json_entrada y evalúa el filtro del ID con JSON_VALUE
    PROCEDURE p_consultar_detalle_profesional (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
    BEGIN
        SELECT JSON_OBJECT(
                   'id'               VALUE u.id,
                   'fullName'         VALUE TRIM(u.nombres || ' ' || u.apellidos),
                   'trabaja_festivos' VALUE NVL(u.trabaja_festivos, 'N'),
                   'slug'             VALUE u.usuario,
                   'gender'           VALUE DECODE(u.id_genero, 1, 'Masculino', 2, 'Femenino', 3, 'Otro', NULL),
                   'rate'             VALUE (
                       SELECT LEAST(ROUND(AVG(ep.satisfacion_medico), 1), 5) 
                         FROM tkr_encuesta_paciente ep,
                              tkr_citas             ct,
                              tkr_cita_usuarios     cu
                        WHERE ep.id_cita            = ct.id
                          AND ct.id                 = cu.id_cita
                          AND cu.id_usuario_atiende = u.id
                        GROUP BY cu.id_usuario_atiende
                   ),
                   'reviews'          VALUE NVL((
                       SELECT COUNT(1) 
                         FROM tkr_encuesta_paciente ep,
                              tkr_citas             ct,
                              tkr_cita_usuarios     cu
                        WHERE ep.id_cita            = ct.id
                          AND ct.id                 = cu.id_cita
                          AND cu.id_usuario_atiende = u.id
                        GROUP BY cu.id_usuario_atiende
                   ), 0),
                   'specialty'        VALUE (
                       SELECT COALESCE(
                                  JSON_ARRAYAGG(
                                      JSON_OBJECT(
                                          'id'                  VALUE e.id,
                                          'nombre_especialidad' VALUE e.nombre_especialidad,
                                          'tipo_especialidad'   VALUE e.tipo_especialidad
                                      )
                                      RETURNING CLOB
                                  ),
                                  TO_CLOB('[]')
                              )
                         FROM tkr_especialidades_usuario eu,
                              tkr_especialidades         e
                        WHERE eu.id_usuario      = u.id
                          AND e.id               = eu.id_especialidad
                    ) FORMAT JSON,
                   'esp_subesp'       VALUE f_nombre_subespecialidades_usuario(u.id),
                   'subspecialty'     VALUE (
                       SELECT sue.subespecialidad
                         FROM tkr_especialidades_usuario eud,
                              tkr_subespecialidad_usu    sue
                        WHERE eud.id_usuario             = u.id
                          AND sue.id_especialidad_usuario = eud.id
                          AND ROWNUM                     = 1
                   ),
                    'days_of_service'  VALUE f_dias_servicio_profesional(
                                             u.id,
                                             COALESCE(JSON_VALUE(p_json_entrada, '$.fecha_a_partir_de'),
                                                      JSON_VALUE(p_json_entrada, '$.fecha_inicio'),
                                                      JSON_VALUE(p_json_entrada, '$.fecha_desde'),
                                                      JSON_VALUE(p_json_entrada, '$.fecha_inicial'),
                                                      JSON_VALUE(p_json_entrada, '$.fecha')),
                                             COALESCE(JSON_VALUE(p_json_entrada, '$.fecha_fin'),
                                                      JSON_VALUE(p_json_entrada, '$.fecha_hasta'),
                                                      JSON_VALUE(p_json_entrada, '$.fecha_final')),
                                             TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio')),
                                             TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_tipo_aseguramiento'))
                                         ),
                   'img_url'          VALUE CASE
                                              WHEN f_archivo_foto(u.id) IS NULL THEN
                                                  pkgca_tkr_parametros.f_consulta_valor(-7) || 'logo_circulo.png'
                                              ELSE
                                                  pkgca_tkr_parametros.f_consulta_valor(-7) || f_archivo_foto(u.id)
                                            END,
                   'specialtiesIds'   VALUE pkgcn_perfil_profesional.f_ids_especialidades_usuario(u.id),
                    'modalidades'      VALUE (
                        SELECT COALESCE(
                                   JSON_ARRAYAGG(m.modalidad RETURNING CLOB),
                                   TO_CLOB('[]')
                               )
                           FROM (
                               SELECT DISTINCT f.id_usuario, NVL(f.modalidad, 'TODAS') AS modalidad
                                 FROM tkr_franjas_profesional f
                                WHERE f.activo = 1
                           ) m
                          WHERE m.id_usuario = u.id
                    ) FORMAT JSON,
                    'correo'           VALUE u.correo_electronico,
                    'telefono'         VALUE u.telefono
                   RETURNING CLOB
               )
          INTO p_json_salida
          FROM tkr_usuarios u
         WHERE u.id = TO_NUMBER(NVL(JSON_VALUE(p_json_entrada, '$.id_usuario'), JSON_VALUE(p_json_entrada, '$.id')));
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            p_json_salida := TO_CLOB('{}');
        WHEN OTHERS THEN
            p_json_salida := TO_CLOB('{}');
    END p_consultar_detalle_profesional;

    -- 6. Consultar franjas horarias del profesional (con convenio y tipo de aseguramiento) para cálculo de capacidades
    FUNCTION f_consultar_franjas_capacidad (
        p_json_entrada IN CLOB
    ) RETURN SYS_REFCURSOR IS
        v_cursor SYS_REFCURSOR;
    BEGIN
        OPEN v_cursor FOR
            SELECT turnos.id,
                   turnos.hora_desde,
                   turnos.hora_hasta,
                   turnos.id_convenio,
                   c.nombre_convenio,
                   turnos.id_tipo_aseguramiento,
                   NVL(ta.tipo_aseguramiento, CASE WHEN turnos.id_tipo_aseguramiento = 2 THEN 'Obligatorio' ELSE 'Voluntario' END) AS tipo_aseguramiento,
                   turnos.fecha_inicial,
                   turnos.fecha_final
              FROM (
                  SELECT f.id,
                         f.hora_desde,
                         f.hora_hasta,
                         f.id_convenio,
                         f.id_tipo_aseguramiento,
                         f.fecha_inicial,
                         f.fecha_final
                    FROM tkr_franjas_profesional f
                   WHERE f.id_usuario = TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario'))
                     AND f.dia_semana = JSON_VALUE(p_json_entrada, '$.dia_semana')
                     AND f.activo = 1
                     AND (
                         JSON_VALUE(p_json_entrada, '$.modalidad') IS NULL
                         OR f.modalidad = UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.modalidad')))
                         OR f.modalidad IS NULL
                     )
                     AND EXISTS (
                         SELECT 1
                           FROM tkr_franjas_profesional f2
                          WHERE f2.id_usuario = f.id_usuario
                            AND f2.activo = 1
                     )
                  UNION ALL
                  SELECT h.id,
                         h.hora_desde,
                         h.hora_hasta,
                         h.id_convenio,
                         h.id_tipo_aseguramiento,
                         h.fecha_inicial,
                         h.fecha_final
                    FROM tkr_horarios_profesional h
                   WHERE h.id_usuario = TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario'))
                     AND h.dia_semana = JSON_VALUE(p_json_entrada, '$.dia_semana')
                     AND h.activo = 1
                     AND NOT EXISTS (
                         SELECT 1
                           FROM tkr_franjas_profesional f3
                          WHERE f3.id_usuario = h.id_usuario
                            AND f3.activo = 1
                     )
              ) turnos,
              tkr_convenios           c,
              tkr_tipos_aseguramiento ta
             WHERE c.id(+)  = turnos.id_convenio
               AND ta.id(+) = turnos.id_tipo_aseguramiento
             ORDER BY turnos.hora_desde ASC;

        RETURN v_cursor;
    END f_consultar_franjas_capacidad;
    
    -- 7. Consultar profesionales activos de una especialidad para cálculo de capacidades
    FUNCTION f_consultar_prof_x_especialidad (
        p_json_entrada IN CLOB
    ) RETURN SYS_REFCURSOR IS
        v_cursor SYS_REFCURSOR;
    BEGIN
        OPEN v_cursor FOR
            SELECT DISTINCT u.id AS id_usuario,
                   e.nombre_especialidad
              FROM tkr_usuarios               u,
                   tkr_especialidades_usuario eu,
                   tkr_especialidades         e
             WHERE eu.id_usuario      = u.id
               AND e.id               = eu.id_especialidad
               AND eu.id_especialidad = TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_especialidad'))
               AND u.id_estado_usuario = 1
               AND (
                   u.id_rol = 4
                   OR EXISTS (SELECT 1 FROM tkr_roles_usuario ru WHERE ru.id_usuario = u.id AND ru.id_rol = 4)
               )
               AND (
                   EXISTS (SELECT 1 FROM tkr_franjas_profesional f WHERE f.id_usuario = u.id AND f.activo = 1)
                   OR EXISTS (SELECT 1 FROM tkr_horarios_profesional h WHERE h.id_usuario = u.id AND h.activo = 1)
               )
             ORDER BY u.id ASC;

        RETURN v_cursor;
    END f_consultar_prof_x_especialidad;

    -- 8. Consultar únicamente los IDs candidatos de profesionales habilitados (modo ligero para selección aleatoria)
    FUNCTION f_consultar_ids_candidatos (
        p_json_entrada IN CLOB
    ) RETURN SYS_REFCURSOR IS
        v_cursor           SYS_REFCURSOR;
        v_id_especialidad  NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_especialidad'));
        v_id_convenio      NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio'));
        v_id_tipo_aseg_in  NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_tipo_aseguramiento'));
        v_id_tipo_aseg_eff NUMBER;
        v_modalidad        VARCHAR2(20) := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.modalidad')));
        v_busqueda         VARCHAR2(200) := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.busqueda')));
        v_busqueda_like    VARCHAR2(210);
        v_excluir          VARCHAR2(4000) := REPLACE(JSON_VALUE(p_json_entrada, '$.id_profesionales_excluir'), ' ', '');
        v_excluir_csv      VARCHAR2(4010);
        v_id_profesional   NUMBER := TO_NUMBER(COALESCE(JSON_VALUE(p_json_entrada, '$.id_profesional'), JSON_VALUE(p_json_entrada, '$.id_usuario')));
    BEGIN
        IF v_busqueda IS NOT NULL THEN
            v_busqueda_like := '%' || v_busqueda || '%';
        END IF;
        IF v_excluir IS NOT NULL THEN
            v_excluir_csv := ',' || v_excluir || ',';
        END IF;

        v_id_tipo_aseg_eff := v_id_tipo_aseg_in;
        IF v_id_convenio IS NOT NULL THEN
            BEGIN
                SELECT e.id_tipo_aseguramiento
                  INTO v_id_tipo_aseg_eff
                  FROM tkr_entidades e
                 WHERE e.id = v_id_convenio
                   AND ROWNUM = 1;
            EXCEPTION
                WHEN NO_DATA_FOUND THEN
                    v_id_tipo_aseg_eff := v_id_tipo_aseg_in;
            END;
            v_id_tipo_aseg_eff := COALESCE(v_id_tipo_aseg_eff, v_id_tipo_aseg_in);
        END IF;

        OPEN v_cursor FOR
            SELECT u.id
              FROM tkr_usuarios u
             WHERE u.id_estado_usuario = 1
               AND (
                   u.id_rol = 4
                   OR EXISTS (SELECT 1 FROM tkr_roles_usuario ru WHERE ru.id_usuario = u.id AND ru.id_rol = 4)
               )
               AND EXISTS (
                   SELECT 1
                     FROM tkr_horarios_profesional h
                    WHERE h.id_usuario = u.id
                      AND h.activo = 1
               )
               AND (
                   v_id_especialidad IS NULL
                   OR EXISTS (
                       SELECT 1
                         FROM tkr_especialidades_usuario ue
                        WHERE ue.id_usuario = u.id
                          AND ue.id_especialidad = v_id_especialidad
                   )
               )
               AND (
                   v_id_convenio IS NULL
                   OR EXISTS (
                       SELECT 1
                         FROM tkr_horarios_profesional h
                        WHERE h.id_usuario = u.id
                          AND h.activo = 1
                          AND (h.id_convenio IS NULL OR h.id_convenio IN (SELECT co.id FROM tkr_convenios co WHERE co.id_entidad_hijo = v_id_convenio))
                   )
               )
               AND (
                   v_id_tipo_aseg_eff IS NULL
                   OR EXISTS (
                       SELECT 1
                         FROM tkr_franjas_profesional f
                        WHERE f.id_usuario = u.id
                          AND f.activo = 1
                          AND (f.id_tipo_aseguramiento = v_id_tipo_aseg_eff OR f.id_tipo_aseguramiento IS NULL)
                   )
                   OR (
                       NOT EXISTS (
                           SELECT 1
                             FROM tkr_franjas_profesional f2
                            WHERE f2.id_usuario = u.id
                              AND f2.activo = 1
                              AND TRUNC(NVL(f2.fecha_final, TRUNC(f_fecha_actual))) >= TRUNC(f_fecha_actual)
                       )
                       AND EXISTS (
                           SELECT 1
                             FROM tkr_horarios_profesional h
                            WHERE h.id_usuario = u.id
                              AND h.activo = 1
                              AND (h.id_tipo_aseguramiento = v_id_tipo_aseg_eff OR h.id_tipo_aseguramiento IS NULL)
                       )
                   )
               )
               AND (
                   v_modalidad IS NULL
                   OR EXISTS (
                       SELECT 1
                         FROM tkr_franjas_profesional f
                        WHERE f.id_usuario = u.id
                          AND f.activo = 1
                          AND (f.modalidad = v_modalidad OR f.modalidad IS NULL)
                   )
               )
               AND (
                   v_busqueda_like IS NULL
                   OR UPPER(u.nombres || ' ' || u.apellidos) LIKE v_busqueda_like
                   OR UPPER(u.correo_electronico) LIKE v_busqueda_like
               )
               AND (
                   v_excluir_csv IS NULL
                   OR INSTR(v_excluir_csv, ',' || TO_CHAR(u.id) || ',') = 0
               )
               AND (
                   v_id_profesional IS NULL
                   OR u.id = v_id_profesional
               );

        RETURN v_cursor;
    END f_consultar_ids_candidatos;

    -- 9. Consultar todos los turnos activos de un profesional (todos los días de la semana) para evaluación en rango
    FUNCTION f_consultar_turnos_rango (
        p_json_entrada IN CLOB
    ) RETURN SYS_REFCURSOR IS
        v_cursor           SYS_REFCURSOR;
        v_id_usuario       NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario'));
        v_id_convenio      NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio'));
        v_id_tipo_aseg_in  NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_tipo_aseguramiento'));
        v_id_tipo_aseg_eff NUMBER;
        v_modalidad        VARCHAR2(20) := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.modalidad')));
    BEGIN
        v_id_tipo_aseg_eff := v_id_tipo_aseg_in;
        IF v_id_convenio IS NOT NULL THEN
            BEGIN
                SELECT e.id_tipo_aseguramiento
                  INTO v_id_tipo_aseg_eff
                  FROM tkr_entidades e
                 WHERE e.id = v_id_convenio
                   AND ROWNUM = 1;
            EXCEPTION
                WHEN NO_DATA_FOUND THEN
                    v_id_tipo_aseg_eff := v_id_tipo_aseg_in;
            END;
            v_id_tipo_aseg_eff := COALESCE(v_id_tipo_aseg_eff, v_id_tipo_aseg_in);
        END IF;

        OPEN v_cursor FOR
            SELECT turnos.origen,
                   turnos.dia_semana,
                   turnos.id,
                   turnos.hora_desde,
                   turnos.hora_hasta,
                   turnos.id_convenio,
                   turnos.id_tipo_aseguramiento,
                   turnos.fecha_inicial,
                   turnos.fecha_final
              FROM (
                  SELECT 'F' AS origen,
                         f.dia_semana,
                         f.id,
                         f.hora_desde,
                         f.hora_hasta,
                         f.id_convenio,
                         f.id_tipo_aseguramiento,
                         f.fecha_inicial,
                         f.fecha_final
                    FROM tkr_franjas_profesional f
                   WHERE f.id_usuario = v_id_usuario
                     AND f.activo = 1
                     AND (
                         v_id_convenio IS NULL
                         OR f.id_convenio IS NULL
                         OR f.id_convenio IN (SELECT co.id FROM tkr_convenios co WHERE co.id_entidad_hijo = v_id_convenio)
                     )
                     AND (
                         v_id_tipo_aseg_eff IS NULL
                         OR f.id_tipo_aseguramiento = v_id_tipo_aseg_eff
                         OR f.id_tipo_aseguramiento IS NULL
                     )
                     AND (
                         v_modalidad IS NULL
                         OR f.modalidad = v_modalidad
                         OR f.modalidad IS NULL
                     )
                  UNION ALL
                  SELECT 'H' AS origen,
                         h.dia_semana,
                         h.id,
                         h.hora_desde,
                         h.hora_hasta,
                         h.id_convenio,
                         h.id_tipo_aseguramiento,
                         h.fecha_inicial,
                         h.fecha_final
                    FROM tkr_horarios_profesional h
                   WHERE h.id_usuario = v_id_usuario
                     AND h.activo = 1
                     AND (
                         v_id_convenio IS NULL
                         OR h.id_convenio IS NULL
                         OR h.id_convenio IN (SELECT co.id FROM tkr_convenios co WHERE co.id_entidad_hijo = v_id_convenio)
                     )
                     AND (
                         v_id_tipo_aseg_eff IS NULL
                         OR h.id_tipo_aseguramiento = v_id_tipo_aseg_eff
                         OR h.id_tipo_aseguramiento IS NULL
                     )
              ) turnos
             ORDER BY turnos.origen,
                      turnos.dia_semana,
                      CASE
                        WHEN v_id_convenio IS NOT NULL
                             AND turnos.id_convenio IN (SELECT co.id FROM tkr_convenios co WHERE co.id_entidad_hijo = v_id_convenio)
                        THEN 1
                        ELSE 2
                      END,
                      turnos.hora_desde ASC;

        RETURN v_cursor;
    END f_consultar_turnos_rango;

    -- 10. Consultar bitmaps ocupados de un profesional en un rango de fechas
    -- Retorna bitmaps ocupados en tkr_disponibilidad_bitmap más citas ocupadas en tkr_citas
    -- (id_estado_cita = 2 o id_estado_cita IN (1, 13) con tkr_entidades.reservar_agenda = 'S')
    FUNCTION f_consultar_bitmaps_rango (
        p_json_entrada IN CLOB
    ) RETURN SYS_REFCURSOR IS
        v_cursor     SYS_REFCURSOR;
        v_id_usuario NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario'));
        v_fecha_ini  DATE := TRUNC(TO_DATE(SUBSTR(JSON_VALUE(p_json_entrada, '$.fecha_inicio'), 1, 10), 'YYYY-MM-DD'));
        v_fecha_fin  DATE := TRUNC(TO_DATE(SUBSTR(JSON_VALUE(p_json_entrada, '$.fecha_fin'), 1, 10), 'YYYY-MM-DD'));
    BEGIN
        OPEN v_cursor FOR
            SELECT TO_CHAR(b.fecha, 'YYYY-MM-DD') AS fecha_str,
                   b.bitmap_ocupado
              FROM tkr_disponibilidad_bitmap b
             WHERE b.id_usuario = v_id_usuario
               AND b.fecha >= v_fecha_ini
               AND b.fecha <  v_fecha_fin + 1
            UNION ALL
            SELECT TO_CHAR(ct.fecha_inicio_cita, 'YYYY-MM-DD') AS fecha_str,
                   SUBSTR(
                       RPAD('0', LEAST(TRUNC(((ct.fecha_inicio_cita - TRUNC(ct.fecha_inicio_cita)) * 1440) / 5), 288), '0')
                       || RPAD(
                              '1',
                              GREATEST(
                                  LEAST(
                                      TRUNC(((NVL(ct.fecha_final_cita, ct.fecha_inicio_cita + (20 / 1440)) - TRUNC(ct.fecha_inicio_cita)) * 1440) / 5),
                                      288
                                  ) - LEAST(TRUNC(((ct.fecha_inicio_cita - TRUNC(ct.fecha_inicio_cita)) * 1440) / 5), 288),
                                  1
                              ),
                              '1'
                          )
                       || RPAD('0', 288, '0'),
                       1,
                       288
                   ) AS bitmap_ocupado
              FROM tkr_citas     ct,
                   tkr_entidades ent
             WHERE ent.id(+) = ct.id_entidad
               AND (
                   ct.id_profesional = v_id_usuario
                   OR EXISTS (
                       SELECT 1
                         FROM tkr_cita_usuarios cu
                        WHERE cu.id_cita            = ct.id
                          AND cu.id_usuario_atiende = v_id_usuario
                   )
               )
               AND ct.fecha_inicio_cita >= v_fecha_ini
               AND ct.fecha_inicio_cita <  v_fecha_fin + 1
               AND (
                   ct.id_estado_cita = 2
                   OR (ct.id_estado_cita IN (1, 13) AND ent.reservar_agenda = 'S')
               );

        RETURN v_cursor;
    END f_consultar_bitmaps_rango;

    -- 11. Consultar ausencias programadas de un profesional que se solapan con un rango de fechas
    FUNCTION f_consultar_ausencias_rango (
        p_json_entrada IN CLOB
    ) RETURN SYS_REFCURSOR IS
        v_cursor     SYS_REFCURSOR;
        v_id_usuario NUMBER := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario'));
        v_fecha_ini  DATE := TRUNC(TO_DATE(SUBSTR(JSON_VALUE(p_json_entrada, '$.fecha_inicio'), 1, 10), 'YYYY-MM-DD'));
        v_fecha_fin  DATE := TRUNC(TO_DATE(SUBSTR(JSON_VALUE(p_json_entrada, '$.fecha_fin'), 1, 10), 'YYYY-MM-DD'));
    BEGIN
        OPEN v_cursor FOR
            SELECT TRUNC(a.fecha_inicial) AS fecha_inicial,
                   TRUNC(a.fecha_final)   AS fecha_final
              FROM tkr_ausencias_profesional a
             WHERE a.id_usuario = v_id_usuario
               AND a.fecha_inicial <  v_fecha_fin + 1
               AND a.fecha_final   >= v_fecha_ini;

        RETURN v_cursor;
    END f_consultar_ausencias_rango;
END pkgcn_directorio_profesionales;
/
