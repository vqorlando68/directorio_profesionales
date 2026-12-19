CREATE OR REPLACE PACKAGE BODY pkgln_directorio_profesionales AS
    /*
    || =========================================================================
    || Paquete: pkgln_directorio_profesionales (Body)
    || Propósito: Orquestador transaccional con gobierno de lógica de dominio,
    ||            motor de disponibilidad y slots, telemetría y excepciones.
    || Estándar: oracle-plsql-architecture
    || =========================================================================
    */

    vro_error tkr_errores%ROWTYPE;

    -- Tipos internos para precarga en memoria de rangos (evita consultas N+1 por día)
    TYPE t_festivos_map IS TABLE OF VARCHAR2(1) INDEX BY VARCHAR2(10);
    c_festivos_vacio t_festivos_map;
    TYPE t_bitmap_map   IS TABLE OF VARCHAR2(288) INDEX BY VARCHAR2(10);
    TYPE t_ausencia_rec IS RECORD (
        fecha_inicial DATE,
        fecha_final   DATE
    );
    TYPE t_ausencias_tab IS TABLE OF t_ausencia_rec INDEX BY PLS_INTEGER;
    TYPE t_turno_rango_rec IS RECORD (
        origen                VARCHAR2(1),
        dia_semana            VARCHAR2(10),
        id                    NUMBER,
        hora_desde            VARCHAR2(10),
        hora_hasta            VARCHAR2(10),
        min_inicio            NUMBER,
        min_fin               NUMBER,
        id_convenio           NUMBER,
        id_tipo_aseguramiento NUMBER,
        fecha_inicial         DATE,
        fecha_final           DATE
    );
    TYPE t_turnos_rango_tab IS TABLE OF t_turno_rango_rec INDEX BY PLS_INTEGER;

    -- Precargar mapa de festivos del país una sola vez por invocación
    PROCEDURE p_cargar_festivos_map (
        p_festivos_map OUT t_festivos_map,
        p_id_pais      IN  NUMBER DEFAULT 1
    ) IS
        v_cur    SYS_REFCURSOR;
        v_id     NUMBER;
        v_pais   NUMBER;
        v_fecha  VARCHAR2(10);
        v_nombre VARCHAR2(200);
    BEGIN
        v_cur := pkgca_tkr_festivos.f_consultar_festivos_pais(p_id_pais);
        LOOP
            FETCH v_cur INTO v_id, v_pais, v_fecha, v_nombre;
            EXIT WHEN v_cur%NOTFOUND;
            IF v_fecha IS NOT NULL THEN
                p_festivos_map(v_fecha) := 'S';
            END IF;
        END LOOP;
        CLOSE v_cur;
    EXCEPTION
        WHEN OTHERS THEN
            IF v_cur%ISOPEN THEN
                CLOSE v_cur;
            END IF;
    END p_cargar_festivos_map;

    -- Combinar (OR bit a bit) dos vectores bitmap_ocupado de 288 posiciones
    FUNCTION f_combinar_bitmaps (
        p_bm1 IN VARCHAR2,
        p_bm2 IN VARCHAR2
    ) RETURN VARCHAR2 IS
        v_res VARCHAR2(288);
    BEGIN
        IF p_bm1 IS NULL OR INSTR(p_bm1, '1') = 0 THEN
            RETURN NVL(p_bm2, RPAD('0', 288, '0'));
        END IF;
        IF p_bm2 IS NULL OR INSTR(p_bm2, '1') = 0 THEN
            RETURN p_bm1;
        END IF;

        v_res := p_bm1;
        FOR idx IN 1 .. LEAST(LENGTH(p_bm2), 288) LOOP
            IF SUBSTR(p_bm2, idx, 1) = '1' AND SUBSTR(v_res, idx, 1) <> '1' THEN
                v_res := SUBSTR(v_res, 1, idx - 1) || '1' || SUBSTR(v_res, idx + 1);
            END IF;
        END LOOP;
        RETURN v_res;
    END f_combinar_bitmaps;

    -- =========================================================================
    -- FUNCIONES Y PROCEDIMIENTOS AUXILIARES DE LÓGICA DE NEGOCIO (PRIVADOS)
    -- =========================================================================

    -- Conversión de hora HH24:MI a minutos del día (0..1439)
    FUNCTION f_hora_a_minutos (p_hora IN VARCHAR2) RETURN NUMBER IS
        v_h NUMBER;
        v_m NUMBER;
    BEGIN
        IF p_hora IS NULL OR INSTR(p_hora, ':') = 0 THEN
            RETURN 0;
        END IF;
        v_h := TO_NUMBER(SUBSTR(p_hora, 1, INSTR(p_hora, ':') - 1));
        v_m := TO_NUMBER(SUBSTR(p_hora, INSTR(p_hora, ':') + 1));
        RETURN (v_h * 60) + v_m;
    EXCEPTION
        WHEN OTHERS THEN
            RETURN 0;
    END f_hora_a_minutos;

    -- Conversión de minutos del día a hora HH24:MI
    FUNCTION f_minutos_a_hora (p_minutos IN NUMBER) RETURN VARCHAR2 IS
        v_h NUMBER;
        v_m NUMBER;
    BEGIN
        v_h := TRUNC(p_minutos / 60);
        v_m := MOD(p_minutos, 60);
        RETURN LPAD(TO_CHAR(v_h), 2, '0') || ':' || LPAD(TO_CHAR(v_m), 2, '0');
    END f_minutos_a_hora;

    -- Obtener código de día canónico TEKER ('LU', 'MA', 'MI', 'JU', 'VI', 'SA', 'DO')
    FUNCTION f_obtener_dia_semana (p_fecha IN DATE) RETURN VARCHAR2 IS
        v_dias VARCHAR2(30);
    BEGIN
        v_dias := TO_CHAR(p_fecha, 'DY', 'NLS_DATE_LANGUAGE=SPANISH');
        v_dias := UPPER(SUBSTR(TRIM(v_dias), 1, 2));
        CASE v_dias
            WHEN 'LU' THEN RETURN 'LU';
            WHEN 'MA' THEN RETURN 'MA';
            WHEN 'MI' THEN RETURN 'MI';
            WHEN 'JU' THEN RETURN 'JU';
            WHEN 'VI' THEN RETURN 'VI';
            WHEN 'SÁ' THEN RETURN 'SA';
            WHEN 'SA' THEN RETURN 'SA';
            WHEN 'DO' THEN RETURN 'DO';
            ELSE
                RETURN CASE TO_CHAR(p_fecha, 'D')
                    WHEN '1' THEN 'DO'
                    WHEN '2' THEN 'LU'
                    WHEN '3' THEN 'MA'
                    WHEN '4' THEN 'MI'
                    WHEN '5' THEN 'JU'
                    WHEN '6' THEN 'VI'
                    WHEN '7' THEN 'SA'
                    ELSE 'LU'
                END;
        END CASE;
    END f_obtener_dia_semana;

    -- Motor privado de cálculo de disponibilidad para un día específico
    PROCEDURE p_calcular_disponibilidad_dia (
        p_id_usuario            IN  NUMBER,
        p_fecha                 IN  DATE,
        p_id_convenio           IN  NUMBER   DEFAULT NULL,
        p_id_tipo_aseguramiento IN  NUMBER   DEFAULT 1,
        p_modalidad             IN  VARCHAR2 DEFAULT 'V',
        p_json_salida           OUT CLOB
    ) IS
        v_dia_semana          VARCHAR2(10);
        v_trabaja_festivos    VARCHAR2(1) := 'N';
        v_es_festivo          BOOLEAN := FALSE;
        v_es_domingo          BOOLEAN := FALSE;
        v_bloqueado_ausencia   BOOLEAN := FALSE;
        v_tipo_horario_aplica VARCHAR2(30) := 'NINGUNO';
        v_duracion_min        NUMBER := 20;
        v_fecha_actual        DATE := f_fecha_actual;
        v_bitmap              VARCHAR2(288) := RPAD('0', 288, '0');
        v_slots_arr           JSON_ARRAY_T := JSON_ARRAY_T();
        v_slot_obj            JSON_OBJECT_T;
        v_total_slots         NUMBER := 0;

        TYPE t_turno_rec IS RECORD (
            id                     NUMBER,
            hora_desde             VARCHAR2(10),
            hora_hasta             VARCHAR2(10),
            id_convenio            NUMBER,
            id_tipo_aseguramiento  NUMBER,
            fecha_inicial          DATE,
            fecha_final            DATE,
            tipo_vigencia          VARCHAR2(30)
        );
        TYPE t_turnos_tab IS TABLE OF t_turno_rec INDEX BY PLS_INTEGER;
        v_turnos_todos t_turnos_tab;
        v_turnos_aplicar t_turnos_tab;
        v_cur_turnos   SYS_REFCURSOR;
        v_rec_id       NUMBER;
        v_rec_h_desde  VARCHAR2(10);
        v_rec_h_hasta  VARCHAR2(10);
        v_rec_conv     NUMBER;
        v_rec_aseg     NUMBER;
        v_rec_f_ini    DATE;
        v_rec_f_fin    DATE;
        v_idx_t        PLS_INTEGER := 0;

        v_tiene_por_dia       BOOLEAN := FALSE;
        v_tiene_personalizado BOOLEAN := FALSE;
        v_tiene_base          BOOLEAN := FALSE;
    BEGIN
        v_dia_semana := f_obtener_dia_semana(p_fecha);
        v_es_domingo := (v_dia_semana = 'DO');
        v_es_festivo := pkgca_tkr_festivos.f_es_festivo(p_fecha, 1);
        v_trabaja_festivos := pkgca_tkr_usuarios.f_trabaja_festivos(p_id_usuario);
        v_bloqueado_ausencia := pkgca_tkr_ausencias_profesional.f_existe_ausencia(p_id_usuario, p_fecha, p_fecha);

        -- Regla 1: Obtener duración según tipo de aseguramiento y modalidad
        DECLARE
            v_json_tiempo CLOB;
        BEGIN
            SELECT JSON_OBJECT(
                       'id_usuario'            VALUE p_id_usuario,
                       'id_tipo_aseguramiento' VALUE p_id_tipo_aseguramiento,
                       'modalidad'             VALUE p_modalidad
                       RETURNING CLOB
                   )
              INTO v_json_tiempo
              FROM DUAL;

            v_duracion_min := pkgca_tkr_tiempos_atencion.f_obtener_duracion_cita(v_json_tiempo);
        END;

        -- Regla 2: Bloqueo por ausencia médica programada
        IF v_bloqueado_ausencia THEN
            SELECT JSON_OBJECT(
                       'codigo'            VALUE 0,
                       'mensaje'           VALUE 'Día no disponible por ausencia programada del profesional',
                       'fecha'             VALUE TO_CHAR(p_fecha, 'YYYY-MM-DD'),
                       'dia_semana'        VALUE v_dia_semana,
                       'disponible'        VALUE 0,
                       'motivo_bloqueo'    VALUE 'AUSENCIA_PROGRAMADA',
                       'slots'             VALUE JSON_ARRAY(),
                       'bitmap_disponible' VALUE v_bitmap
                       RETURNING CLOB
                   )
              INTO p_json_salida
              FROM DUAL;
            RETURN;
        END IF;

        -- Regla 3: Consultar turnos multi-tabla desde pkgcn_ y resolver jerarquía de vigencias
        DECLARE
            v_json_turnos_in CLOB;
        BEGIN
            SELECT JSON_OBJECT(
                       'id_usuario'            VALUE p_id_usuario,
                       'dia_semana'            VALUE v_dia_semana,
                       'fecha'                 VALUE TO_CHAR(TRUNC(p_fecha), 'YYYY-MM-DD'),
                       'id_convenio'           VALUE p_id_convenio,
                       'id_tipo_aseguramiento' VALUE p_id_tipo_aseguramiento,
                       'modalidad'             VALUE p_modalidad
                       RETURNING CLOB
                   )
              INTO v_json_turnos_in
              FROM DUAL;

            v_cur_turnos := pkgcn_directorio_profesionales.f_consultar_turnos(
                p_json_entrada => v_json_turnos_in
            );
        END;

        LOOP
            FETCH v_cur_turnos INTO v_rec_id, v_rec_h_desde, v_rec_h_hasta, v_rec_conv, v_rec_aseg, v_rec_f_ini, v_rec_f_fin;
            EXIT WHEN v_cur_turnos%NOTFOUND;

            v_idx_t := v_idx_t + 1;
            v_turnos_todos(v_idx_t).id := v_rec_id;
            v_turnos_todos(v_idx_t).hora_desde := v_rec_h_desde;
            v_turnos_todos(v_idx_t).hora_hasta := v_rec_h_hasta;
            v_turnos_todos(v_idx_t).id_convenio := v_rec_conv;
            v_turnos_todos(v_idx_t).id_tipo_aseguramiento := v_rec_aseg;
            v_turnos_todos(v_idx_t).fecha_inicial := v_rec_f_ini;
            v_turnos_todos(v_idx_t).fecha_final := v_rec_f_fin;

            -- Clasificar nivel de vigencia
            IF TRUNC(v_rec_f_ini) = TRUNC(p_fecha) AND TRUNC(v_rec_f_fin) = TRUNC(p_fecha) THEN
                v_turnos_todos(v_idx_t).tipo_vigencia := 'POR_DIA';
                v_tiene_por_dia := TRUE;
            ELSIF TRUNC(v_rec_f_ini) <= TRUNC(p_fecha) AND TRUNC(v_rec_f_fin) >= TRUNC(p_fecha) AND TRUNC(v_rec_f_ini) <> TRUNC(v_rec_f_fin) THEN
                v_turnos_todos(v_idx_t).tipo_vigencia := 'PERSONALIZADO';
                v_tiene_personalizado := TRUE;
            ELSIF TRUNC(v_rec_f_ini) <= TRUNC(p_fecha) AND v_rec_f_fin IS NULL THEN
                v_turnos_todos(v_idx_t).tipo_vigencia := 'BASE';
                v_tiene_base := TRUE;
            ELSE
                v_turnos_todos(v_idx_t).tipo_vigencia := 'FUERA_RANGO';
            END IF;
        END LOOP;
        CLOSE v_cur_turnos;

        -- Jerarquía de vigencias: POR_DIA > PERSONALIZADO > BASE
        IF v_tiene_por_dia THEN
            v_tipo_horario_aplica := 'POR_DIA';
        ELSE
            IF (v_es_domingo OR v_es_festivo) AND v_trabaja_festivos = 'N' THEN
                SELECT JSON_OBJECT(
                           'codigo'            VALUE 0,
                           'mensaje'           VALUE 'Profesional no labora domingos ni festivos',
                           'fecha'             VALUE TO_CHAR(p_fecha, 'YYYY-MM-DD'),
                           'dia_semana'        VALUE v_dia_semana,
                           'disponible'        VALUE 0,
                           'motivo_bloqueo'    VALUE 'FESTIVO_NO_LABORAL',
                           'slots'             VALUE JSON_ARRAY(),
                           'bitmap_disponible' VALUE v_bitmap
                           RETURNING CLOB
                       )
                  INTO p_json_salida
                  FROM DUAL;
                RETURN;
            END IF;

            IF v_tiene_personalizado THEN
                v_tipo_horario_aplica := 'PERSONALIZADO';
            ELSIF v_tiene_base THEN
                v_tipo_horario_aplica := 'BASE';
            ELSE
                v_tipo_horario_aplica := 'NINGUNO';
            END IF;
        END IF;

        IF v_tipo_horario_aplica = 'NINGUNO' THEN
            SELECT JSON_OBJECT(
                       'codigo'            VALUE 0,
                       'mensaje'           VALUE 'Sin programación de horario para esta fecha',
                       'fecha'             VALUE TO_CHAR(p_fecha, 'YYYY-MM-DD'),
                       'dia_semana'        VALUE v_dia_semana,
                       'disponible'        VALUE 0,
                       'motivo_bloqueo'    VALUE 'SIN_HORARIO',
                       'slots'             VALUE JSON_ARRAY(),
                       'bitmap_disponible' VALUE v_bitmap
                       RETURNING CLOB
                   )
              INTO p_json_salida
              FROM DUAL;
            RETURN;
        END IF;

        -- Regla 4: Consultar y combinar (OR) todos los vectores de slots ocupados (bitmap + citas reservadas)
        DECLARE
            v_bitmap_ocupado_db VARCHAR2(288) := RPAD('0', 288, '0');
            v_cur_bm            SYS_REFCURSOR;
            v_json_bm_in        CLOB;
            v_bm_fecha_str      VARCHAR2(10);
            v_bm_val_str        VARCHAR2(288);
        BEGIN
            SELECT JSON_OBJECT(
                       'id_usuario'   VALUE p_id_usuario,
                       'fecha_inicio' VALUE TO_CHAR(TRUNC(p_fecha), 'YYYY-MM-DD'),
                       'fecha_fin'    VALUE TO_CHAR(TRUNC(p_fecha), 'YYYY-MM-DD')
                       RETURNING CLOB
                   )
              INTO v_json_bm_in
              FROM DUAL;

            v_cur_bm := pkgcn_directorio_profesionales.f_consultar_bitmaps_rango(v_json_bm_in);
            LOOP
                FETCH v_cur_bm INTO v_bm_fecha_str, v_bm_val_str;
                EXIT WHEN v_cur_bm%NOTFOUND;
                v_bitmap_ocupado_db := f_combinar_bitmaps(v_bitmap_ocupado_db, v_bm_val_str);
            END LOOP;
            CLOSE v_cur_bm;

            -- Regla 5: Generar slots e intervalos de 5 min respetando los turnos seleccionados
            v_total_slots := 0;
            FOR i IN 1..v_turnos_todos.COUNT LOOP
                IF v_turnos_todos(i).tipo_vigencia = v_tipo_horario_aplica THEN
                    DECLARE
                        v_min_inicio      NUMBER := f_hora_a_minutos(v_turnos_todos(i).hora_desde);
                        v_min_fin         NUMBER := f_hora_a_minutos(v_turnos_todos(i).hora_hasta);
                        v_actual          NUMBER := v_min_inicio;
                        v_slot_fin        NUMBER;
                        v_idx_inicio      NUMBER;
                        v_idx_fin         NUMBER;
                        v_ocupado         BOOLEAN;
                        v_fecha_hora_slot DATE;
                    BEGIN
                        WHILE (v_actual + v_duracion_min) <= v_min_fin LOOP
                            v_slot_fin   := v_actual + v_duracion_min;
                            v_idx_inicio := TRUNC(v_actual / 5) + 1;
                            v_idx_fin    := TRUNC(v_slot_fin / 5);

                            -- Validar que la fecha y hora del intervalo cumpla las reglas respecto a f_fecha_actual (Bogota):
                            -- Si es el día de hoy, debe ser después de 3 horas (ej: si son la 1:00 pm, a partir de las 4:00 pm)
                            -- Si es un día posterior, aplican los intervalos programados
                            v_fecha_hora_slot := TRUNC(p_fecha) + (v_actual / 1440);

                            IF (TRUNC(p_fecha) = TRUNC(v_fecha_actual) AND v_fecha_hora_slot >= (v_fecha_actual + (3 / 24)))
                               OR (TRUNC(p_fecha) > TRUNC(v_fecha_actual)) THEN
                                -- Validar si algun bit del slot esta ocupado ('1')
                                v_ocupado := FALSE;
                                FOR b_idx IN v_idx_inicio..v_idx_fin LOOP
                                    IF b_idx BETWEEN 1 AND 288 THEN
                                        IF SUBSTR(v_bitmap_ocupado_db, b_idx, 1) = '1' THEN
                                            v_ocupado := TRUE;
                                            EXIT;
                                        END IF;
                                    END IF;
                                END LOOP;

                                IF NOT v_ocupado THEN
                                    v_slot_obj := JSON_OBJECT_T();
                                    v_slot_obj.put('hora_inicio', f_minutos_a_hora(v_actual));
                                    v_slot_obj.put('hora_fin', f_minutos_a_hora(v_slot_fin));
                                    v_slot_obj.put('duracion_minutos', v_duracion_min);
                                    v_slot_obj.put('id_horario', v_turnos_todos(i).id);
                                    v_slot_obj.put('id_convenio', v_turnos_todos(i).id_convenio);
                                    v_slot_obj.put('disponible', 1);
                                    v_slots_arr.append(v_slot_obj);

                                FOR b_idx IN v_idx_inicio..v_idx_fin LOOP
                                    IF b_idx BETWEEN 1 AND 288 THEN
                                        v_bitmap := SUBSTR(v_bitmap, 1, b_idx - 1) || '1' || SUBSTR(v_bitmap, b_idx + 1);
                                    END IF;
                                END LOOP;

                                    v_total_slots := v_total_slots + 1;
                                END IF;
                            END IF;

                            v_actual := v_slot_fin;
                        END LOOP;
                    END;
                END IF;
            END LOOP;
        END;

        DECLARE
            v_res_obj JSON_OBJECT_T := JSON_OBJECT_T();
        BEGIN
            v_res_obj.put('codigo', 0);
            v_res_obj.put('mensaje', 'Disponibilidad recuperada exitosamente');
            v_res_obj.put('id_usuario', p_id_usuario);
            v_res_obj.put('fecha', TO_CHAR(p_fecha, 'YYYY-MM-DD'));
            v_res_obj.put('dia_semana', v_dia_semana);
            v_res_obj.put('tipo_horario_aplica', v_tipo_horario_aplica);
            v_res_obj.put('duracion_cita_min', v_duracion_min);
            v_res_obj.put('total_slots', v_total_slots);
            v_res_obj.put('bitmap_disponible', v_bitmap);
            v_res_obj.put('slots', v_slots_arr);
            p_json_salida := v_res_obj.to_clob();
        END;
    END p_calcular_disponibilidad_dia;

    -- =========================================================================
    -- Helper para encontrar la fecha más próxima con disponibilidad activa (slots > 0)
    -- Precarga turnos, ausencias y bitmaps una sola vez por profesional y aplica corte temprano p_fecha_max
    FUNCTION f_fecha_mas_proxima_profesional (
        p_id_usuario            IN NUMBER,
        p_fecha_inicio          IN DATE,
        p_id_convenio           IN NUMBER   DEFAULT NULL,
        p_id_tipo_aseguramiento IN NUMBER   DEFAULT NULL,
        p_modalidad             IN VARCHAR2 DEFAULT 'V',
        p_fecha_max             IN DATE     DEFAULT NULL,
        p_festivos_map          IN t_festivos_map DEFAULT c_festivos_vacio
    ) RETURN DATE IS
        v_fecha_ini         DATE := TRUNC(p_fecha_inicio);
        v_fecha_tope        DATE := TRUNC(p_fecha_inicio) + 59;
        v_fecha_cur         DATE;
        v_fecha_actual      DATE := f_fecha_actual;
        v_trunc_actual      DATE := TRUNC(v_fecha_actual);
        v_fecha_limite_hoy  DATE := v_fecha_actual + (3 / 24);
        v_trabaja_festivos  VARCHAR2(1) := 'N';
        v_duracion_min      NUMBER := 20;
        v_json_rango        CLOB;
        v_json_tiempo       CLOB;

        v_cur               SYS_REFCURSOR;
        v_turnos_all        t_turnos_rango_tab;
        v_ausencias         t_ausencias_tab;
        v_bitmaps_map       t_bitmap_map;
        v_festivos_loc      t_festivos_map;

        v_idx               PLS_INTEGER := 0;
        v_origen            VARCHAR2(1);
        v_dia_sem           VARCHAR2(10);
        v_id_t              NUMBER;
        v_h_desde           VARCHAR2(10);
        v_h_hasta           VARCHAR2(10);
        v_conv              NUMBER;
        v_aseg              NUMBER;
        v_f_ini             DATE;
        v_f_fin             DATE;
        v_bm_fecha          VARCHAR2(10);
        v_bm_val            VARCHAR2(288);

        v_fecha_key         VARCHAR2(10);
        v_bloqueado         BOOLEAN;
        v_es_domingo        BOOLEAN;
        v_es_festivo        BOOLEAN;
        v_origen_aplica     VARCHAR2(1);
        v_tiene_por_dia     BOOLEAN;
        v_tiene_pers        BOOLEAN;
        v_tiene_base        BOOLEAN;
        v_tipo_aplica       VARCHAR2(30);
        v_bitmap_ocupado    VARCHAR2(288);
        v_actual            NUMBER;
        v_slot_fin          NUMBER;
        v_idx_inicio        NUMBER;
        v_idx_fin           NUMBER;
        v_ocupado           BOOLEAN;
        v_fecha_hora_slot   DATE;
    BEGIN
        IF p_fecha_max IS NOT NULL AND TRUNC(p_fecha_max) < v_fecha_tope THEN
            v_fecha_tope := TRUNC(p_fecha_max);
        END IF;

        IF v_fecha_tope < v_fecha_ini THEN
            RETURN NULL;
        END IF;

        -- 1. Construir payload de rango una sola vez
        SELECT JSON_OBJECT(
                   'id_usuario'            VALUE p_id_usuario,
                   'fecha_inicio'          VALUE TO_CHAR(v_fecha_ini, 'YYYY-MM-DD'),
                   'fecha_fin'             VALUE TO_CHAR(v_fecha_tope, 'YYYY-MM-DD'),
                   'id_convenio'           VALUE p_id_convenio,
                   'id_tipo_aseguramiento' VALUE p_id_tipo_aseguramiento,
                   'modalidad'             VALUE p_modalidad
                   RETURNING CLOB
               )
          INTO v_json_rango
          FROM DUAL;

        -- 2. Precargar turnos del profesional (franjas 'F' y horarios 'H' en 1 sola consulta)
        v_cur := pkgcn_directorio_profesionales.f_consultar_turnos_rango(v_json_rango);
        LOOP
            FETCH v_cur INTO v_origen, v_dia_sem, v_id_t, v_h_desde, v_h_hasta, v_conv, v_aseg, v_f_ini, v_f_fin;
            EXIT WHEN v_cur%NOTFOUND;
            v_idx := v_idx + 1;
            v_turnos_all(v_idx).origen                := v_origen;
            v_turnos_all(v_idx).dia_semana            := v_dia_sem;
            v_turnos_all(v_idx).id                    := v_id_t;
            v_turnos_all(v_idx).hora_desde            := v_h_desde;
            v_turnos_all(v_idx).hora_hasta            := v_h_hasta;
            v_turnos_all(v_idx).min_inicio            := f_hora_a_minutos(v_h_desde);
            v_turnos_all(v_idx).min_fin               := f_hora_a_minutos(v_h_hasta);
            v_turnos_all(v_idx).id_convenio           := v_conv;
            v_turnos_all(v_idx).id_tipo_aseguramiento := v_aseg;
            v_turnos_all(v_idx).fecha_inicial         := TRUNC(v_f_ini);
            v_turnos_all(v_idx).fecha_final           := TRUNC(v_f_fin);
        END LOOP;
        CLOSE v_cur;

        IF v_turnos_all.COUNT = 0 THEN
            RETURN NULL;
        END IF;

        -- 3. Precargar metadatos y restricciones una sola vez
        v_trabaja_festivos := NVL(pkgca_tkr_usuarios.f_trabaja_festivos(p_id_usuario), 'N');

        SELECT JSON_OBJECT(
                   'id_usuario'            VALUE p_id_usuario,
                   'id_tipo_aseguramiento' VALUE NVL(p_id_tipo_aseguramiento, 1),
                   'modalidad'             VALUE NVL(p_modalidad, 'V')
                   RETURNING CLOB
               )
          INTO v_json_tiempo
          FROM DUAL;
        v_duracion_min := pkgca_tkr_tiempos_atencion.f_obtener_duracion_cita(v_json_tiempo);
        IF NVL(v_duracion_min, 0) <= 0 THEN
            v_duracion_min := 20;
        END IF;

        IF p_festivos_map.COUNT > 0 THEN
            v_festivos_loc := p_festivos_map;
        ELSE
            p_cargar_festivos_map(v_festivos_loc, 1);
        END IF;

        v_idx := 0;
        v_cur := pkgcn_directorio_profesionales.f_consultar_ausencias_rango(v_json_rango);
        LOOP
            FETCH v_cur INTO v_f_ini, v_f_fin;
            EXIT WHEN v_cur%NOTFOUND;
            v_idx := v_idx + 1;
            v_ausencias(v_idx).fecha_inicial := v_f_ini;
            v_ausencias(v_idx).fecha_final   := v_f_fin;
        END LOOP;
        CLOSE v_cur;

        v_cur := pkgcn_directorio_profesionales.f_consultar_bitmaps_rango(v_json_rango);
        LOOP
            FETCH v_cur INTO v_bm_fecha, v_bm_val;
            EXIT WHEN v_cur%NOTFOUND;
            IF v_bm_fecha IS NOT NULL THEN
                IF v_bitmaps_map.EXISTS(v_bm_fecha) THEN
                    v_bitmaps_map(v_bm_fecha) := f_combinar_bitmaps(v_bitmaps_map(v_bm_fecha), v_bm_val);
                ELSE
                    v_bitmaps_map(v_bm_fecha) := v_bm_val;
                END IF;
            END IF;
        END LOOP;
        CLOSE v_cur;

        -- 4. Evaluar en memoria día por día hasta el primer slot libre (o hasta v_fecha_tope)
        v_fecha_cur := v_fecha_ini;
        WHILE v_fecha_cur <= v_fecha_tope LOOP
            v_fecha_key := TO_CHAR(v_fecha_cur, 'YYYY-MM-DD');

            -- Ausencia programada
            v_bloqueado := FALSE;
            FOR k IN 1 .. v_ausencias.COUNT LOOP
                IF v_fecha_cur >= v_ausencias(k).fecha_inicial AND v_fecha_cur <= v_ausencias(k).fecha_final THEN
                    v_bloqueado := TRUE;
                    EXIT;
                END IF;
            END LOOP;

            IF NOT v_bloqueado THEN
                v_dia_sem       := f_obtener_dia_semana(v_fecha_cur);
                v_es_domingo    := (v_dia_sem = 'DO');
                v_es_festivo    := v_festivos_loc.EXISTS(v_fecha_key);

                -- Priorizar franjas ('F') vigentes para el día evaluado; si no hay franja vigente, aplicar horario ('H')
                v_origen_aplica := 'H';
                FOR i IN 1 .. v_turnos_all.COUNT LOOP
                    IF v_turnos_all(i).origen = 'F' AND v_turnos_all(i).dia_semana = v_dia_sem THEN
                        IF NVL(v_turnos_all(i).fecha_inicial, v_fecha_cur) <= v_fecha_cur
                           AND NVL(v_turnos_all(i).fecha_final, v_fecha_cur) >= v_fecha_cur THEN
                            v_origen_aplica := 'F';
                            EXIT;
                        END IF;
                    END IF;
                END LOOP;

                v_tiene_por_dia := FALSE;
                v_tiene_pers    := FALSE;
                v_tiene_base    := FALSE;

                FOR i IN 1 .. v_turnos_all.COUNT LOOP
                    IF v_turnos_all(i).origen = v_origen_aplica AND v_turnos_all(i).dia_semana = v_dia_sem THEN
                        IF v_turnos_all(i).fecha_inicial = v_fecha_cur AND v_turnos_all(i).fecha_final = v_fecha_cur THEN
                            v_tiene_por_dia := TRUE;
                        ELSIF v_turnos_all(i).fecha_inicial <= v_fecha_cur AND v_turnos_all(i).fecha_final >= v_fecha_cur AND v_turnos_all(i).fecha_inicial <> v_turnos_all(i).fecha_final THEN
                            v_tiene_pers := TRUE;
                        ELSIF v_turnos_all(i).fecha_inicial <= v_fecha_cur AND v_turnos_all(i).fecha_final IS NULL THEN
                            v_tiene_base := TRUE;
                        END IF;
                    END IF;
                END LOOP;

                IF v_tiene_por_dia THEN
                    v_tipo_aplica := 'POR_DIA';
                ELSIF (v_es_domingo OR v_es_festivo) AND v_trabaja_festivos = 'N' THEN
                    v_tipo_aplica := 'NINGUNO';
                ELSIF v_tiene_pers THEN
                    v_tipo_aplica := 'PERSONALIZADO';
                ELSIF v_tiene_base THEN
                    v_tipo_aplica := 'BASE';
                ELSE
                    v_tipo_aplica := 'NINGUNO';
                END IF;

                IF v_tipo_aplica <> 'NINGUNO' THEN
                    IF v_bitmaps_map.EXISTS(v_fecha_key) THEN
                        v_bitmap_ocupado := v_bitmaps_map(v_fecha_key);
                    ELSE
                        v_bitmap_ocupado := RPAD('0', 288, '0');
                    END IF;

                    FOR i IN 1 .. v_turnos_all.COUNT LOOP
                        IF v_turnos_all(i).origen = v_origen_aplica AND v_turnos_all(i).dia_semana = v_dia_sem AND (
                            (v_tipo_aplica = 'POR_DIA' AND v_turnos_all(i).fecha_inicial = v_fecha_cur AND v_turnos_all(i).fecha_final = v_fecha_cur)
                            OR (v_tipo_aplica = 'PERSONALIZADO' AND v_turnos_all(i).fecha_inicial <= v_fecha_cur AND v_turnos_all(i).fecha_final >= v_fecha_cur AND v_turnos_all(i).fecha_inicial <> v_turnos_all(i).fecha_final)
                            OR (v_tipo_aplica = 'BASE' AND v_turnos_all(i).fecha_inicial <= v_fecha_cur AND v_turnos_all(i).fecha_final IS NULL)
                        ) THEN
                            v_actual := v_turnos_all(i).min_inicio;
                            WHILE (v_actual + v_duracion_min) <= v_turnos_all(i).min_fin LOOP
                                v_slot_fin := v_actual + v_duracion_min;
                                v_fecha_hora_slot := v_fecha_cur + (v_actual / 1440);

                                IF (v_fecha_cur = v_trunc_actual AND v_fecha_hora_slot >= v_fecha_limite_hoy)
                                   OR (v_fecha_cur > v_trunc_actual) THEN
                                    v_idx_inicio := TRUNC(v_actual / 5) + 1;
                                    v_idx_fin    := TRUNC(v_slot_fin / 5);
                                    v_ocupado    := FALSE;

                                    FOR b_idx IN v_idx_inicio .. v_idx_fin LOOP
                                        IF b_idx BETWEEN 1 AND 288 THEN
                                            IF SUBSTR(v_bitmap_ocupado, b_idx, 1) = '1' THEN
                                                v_ocupado := TRUE;
                                                EXIT;
                                            END IF;
                                        END IF;
                                    END LOOP;

                                    IF NOT v_ocupado THEN
                                        RETURN v_fecha_cur;
                                    END IF;
                                END IF;

                                v_actual := v_slot_fin;
                            END LOOP;
                        END IF;
                    END LOOP;
                END IF;
            END IF;

            v_fecha_cur := v_fecha_cur + 1;
        END LOOP;

        RETURN NULL;
    EXCEPTION
        WHEN OTHERS THEN
            IF v_cur%ISOPEN THEN
                CLOSE v_cur;
            END IF;
            RETURN NULL;
    END f_fecha_mas_proxima_profesional;

    -- =========================================================================
    -- Helper interno para delegar consulta del directorio y filtrar 1 aleatorio para el día más próximo
    PROCEDURE p_delegar_consulta_directorio (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_obj_in        JSON_OBJECT_T;
        v_devolver_uno  VARCHAR2(5) := 'N';
        v_json_consulta CLOB;
    BEGIN
        IF p_json_entrada IS NOT NULL AND DBMS_LOB.GETLENGTH(p_json_entrada) > 0 THEN
            v_obj_in := JSON_OBJECT_T.parse(p_json_entrada);
            IF v_obj_in.has('p_devolver_uno') THEN
                v_devolver_uno := UPPER(TRIM(NVL(v_obj_in.get_string('p_devolver_uno'), 'N')));
            ELSIF v_obj_in.has('devolver_uno') THEN
                v_devolver_uno := UPPER(TRIM(NVL(v_obj_in.get_string('devolver_uno'), 'N')));
            END IF;
        END IF;

        IF v_devolver_uno = 'S' THEN
            DECLARE
                TYPE t_ids_tab IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
                v_ids_candidatos  t_ids_tab;
                v_ids_elegidos    t_ids_tab;
                v_cur_ids         SYS_REFCURSOR;
                v_id_tmp          NUMBER;
                v_idx_c           PLS_INTEGER := 0;
                v_idx_e           PLS_INTEGER := 0;
                v_idx_random      PLS_INTEGER;
                v_id_ganador      NUMBER;

                v_fecha_ini_eval  DATE;
                v_fecha_str       VARCHAR2(30);
                v_id_convenio_in  NUMBER(12);
                v_id_aseg_in      NUMBER(12);
                v_modalidad_in    VARCHAR2(10) := 'V';
                v_min_fecha       DATE := NULL;
                v_f_prox          DATE;
                v_festivos_map    t_festivos_map;

                v_obj_out         JSON_OBJECT_T;
                v_arr_profs       JSON_ARRAY_T;
                v_prof_obj        JSON_OBJECT_T;
            BEGIN
                IF v_obj_in IS NULL THEN
                    v_obj_in := JSON_OBJECT_T();
                END IF;

                IF NOT v_obj_in.has('fecha_a_partir_de') 
                   AND NOT v_obj_in.has('fecha_inicio') 
                   AND NOT v_obj_in.has('fecha_desde') 
                   AND NOT v_obj_in.has('fecha_inicial') 
                   AND NOT v_obj_in.has('fecha') THEN
                    v_obj_in.put('fecha_a_partir_de', TO_CHAR(TRUNC(f_fecha_actual + 1), 'YYYY-MM-DD'));
                    v_obj_in.put('fecha_inicio', TO_CHAR(TRUNC(f_fecha_actual + 1), 'YYYY-MM-DD'));
                END IF;

                IF v_obj_in.has('fecha_a_partir_de') THEN
                    v_fecha_str := v_obj_in.get_string('fecha_a_partir_de');
                ELSIF v_obj_in.has('fecha_inicio') THEN
                    v_fecha_str := v_obj_in.get_string('fecha_inicio');
                ELSIF v_obj_in.has('fecha_desde') THEN
                    v_fecha_str := v_obj_in.get_string('fecha_desde');
                ELSIF v_obj_in.has('fecha') THEN
                    v_fecha_str := v_obj_in.get_string('fecha');
                END IF;

                IF v_obj_in.has('id_convenio') THEN
                    v_id_convenio_in := v_obj_in.get_number('id_convenio');
                END IF;
                IF v_obj_in.has('id_tipo_aseguramiento') THEN
                    v_id_aseg_in := v_obj_in.get_number('id_tipo_aseguramiento');
                END IF;
                IF v_obj_in.has('modalidad') THEN
                    v_modalidad_in := NVL(v_obj_in.get_string('modalidad'), 'V');
                END IF;

                IF v_fecha_str IS NOT NULL THEN
                    IF INSTR(v_fecha_str, '/') > 0 THEN
                        v_fecha_ini_eval := TRUNC(TO_DATE(SUBSTR(v_fecha_str, 1, 10), 'DD/MM/YYYY'));
                    ELSE
                        v_fecha_ini_eval := TRUNC(TO_DATE(SUBSTR(v_fecha_str, 1, 10), 'YYYY-MM-DD'));
                    END IF;
                ELSE
                    v_fecha_ini_eval := TRUNC(f_fecha_actual + 1);
                END IF;

                v_json_consulta := v_obj_in.to_clob();

                -- 1. Obtener únicamente los IDs candidatos (sin fotos, reseñas ni days_of_service)
                v_cur_ids := pkgcn_directorio_profesionales.f_consultar_ids_candidatos(v_json_consulta);
                LOOP
                    FETCH v_cur_ids INTO v_id_tmp;
                    EXIT WHEN v_cur_ids%NOTFOUND;
                    v_idx_c := v_idx_c + 1;
                    v_ids_candidatos(v_idx_c) := v_id_tmp;
                END LOOP;
                CLOSE v_cur_ids;

                IF v_ids_candidatos.COUNT = 0 THEN
                    SELECT JSON_OBJECT(
                               'codigo'           VALUE 0,
                               'mensaje'          VALUE 'Directorio consultado exitosamente',
                               'total_registros'  VALUE 0,
                               'total_paginas'    VALUE 0,
                               'pagina_actual'    VALUE 1,
                               'registros_pagina' VALUE 1,
                               'profesionales'    VALUE JSON_ARRAY()
                               RETURNING CLOB
                           )
                      INTO p_json_salida
                      FROM DUAL;
                    RETURN;
                END IF;

                -- 2. Precargar festivos una sola vez y evaluar disponibilidad con corte temprano p_fecha_max
                p_cargar_festivos_map(v_festivos_map, 1);

                FOR i IN 1 .. v_ids_candidatos.COUNT LOOP
                    v_f_prox := f_fecha_mas_proxima_profesional(
                        p_id_usuario            => v_ids_candidatos(i),
                        p_fecha_inicio          => v_fecha_ini_eval,
                        p_id_convenio           => v_id_convenio_in,
                        p_id_tipo_aseguramiento => v_id_aseg_in,
                        p_modalidad             => v_modalidad_in,
                        p_fecha_max             => v_min_fecha,
                        p_festivos_map          => v_festivos_map
                    );

                    IF v_f_prox IS NOT NULL THEN
                        IF v_min_fecha IS NULL OR v_f_prox < v_min_fecha THEN
                            v_min_fecha := v_f_prox;
                            v_ids_elegidos.DELETE;
                            v_idx_e := 1;
                            v_ids_elegidos(v_idx_e) := v_ids_candidatos(i);
                        ELSIF v_f_prox = v_min_fecha THEN
                            v_idx_e := v_idx_e + 1;
                            v_ids_elegidos(v_idx_e) := v_ids_candidatos(i);
                        END IF;
                    END IF;
                END LOOP;

                -- 3. Elegir aleatoriamente 1 profesional ganador
                IF v_ids_elegidos.COUNT > 0 THEN
                    v_idx_random := TRUNC(DBMS_RANDOM.VALUE(1, v_ids_elegidos.COUNT + 1));
                    v_id_ganador := v_ids_elegidos(v_idx_random);
                ELSE
                    v_idx_random := TRUNC(DBMS_RANDOM.VALUE(1, v_ids_candidatos.COUNT + 1));
                    v_id_ganador := v_ids_candidatos(v_idx_random);
                END IF;

                -- 4. Construir JSON completo ÚNICAMENTE para el profesional ganador
                v_obj_in.put('id_profesional', v_id_ganador);
                v_obj_in.put('pagina', 1);
                v_obj_in.put('registros_pagina', 1);
                v_obj_in.put('p_devolver_uno', 'N');
                v_obj_in.put('devolver_uno', 'N');

                pkgcn_directorio_profesionales.p_consultar_profesionales_json(
                    p_json_entrada => v_obj_in.to_clob(),
                    p_json_salida  => p_json_salida
                );

                IF v_min_fecha IS NOT NULL AND p_json_salida IS NOT NULL THEN
                    v_obj_out := JSON_OBJECT_T.parse(p_json_salida);
                    IF v_obj_out.has('profesionales') THEN
                        v_arr_profs := v_obj_out.get_array('profesionales');
                        IF v_arr_profs IS NOT NULL AND v_arr_profs.get_size > 0 THEN
                            v_prof_obj := TREAT(v_arr_profs.get(0) AS JSON_OBJECT_T);
                            v_prof_obj.put('fecha_mas_proxima', TO_CHAR(v_min_fecha, 'YYYY-MM-DD'));
                            p_json_salida := v_obj_out.to_clob();
                        END IF;
                    END IF;
                END IF;
            END;
        ELSE
            IF v_obj_in IS NOT NULL THEN
                IF NOT v_obj_in.has('fecha_a_partir_de') 
                   AND NOT v_obj_in.has('fecha_inicio') 
                   AND NOT v_obj_in.has('fecha_desde') 
                   AND NOT v_obj_in.has('fecha_inicial') 
                   AND NOT v_obj_in.has('fecha') THEN
                    v_obj_in.put('fecha_a_partir_de', TO_CHAR(TRUNC(f_fecha_actual + 1), 'YYYY-MM-DD'));
                    v_obj_in.put('fecha_inicio', TO_CHAR(TRUNC(f_fecha_actual + 1), 'YYYY-MM-DD'));
                    v_json_consulta := v_obj_in.to_clob();
                ELSE
                    v_json_consulta := p_json_entrada;
                END IF;
            ELSE
                v_json_consulta := p_json_entrada;
            END IF;

            pkgcn_directorio_profesionales.p_consultar_profesionales_json(
                p_json_entrada => v_json_consulta,
                p_json_salida  => p_json_salida
            );
        END IF;
    END p_delegar_consulta_directorio;

    -- PROCEDIMIENTOS PÚBLICOS DEL ORQUESTADOR
    -- =========================================================================

    -- 1. Consultar directorio paginado de profesionales habilitados con filtros
    PROCEDURE p_consultar_directorio (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_obj_in                JSON_OBJECT_T;
        v_id_usuario_ejecutor   NUMBER(12);
        v_codigo_traza          VARCHAR2(100);
        v_ip_origen             VARCHAR2(50);
        
        v_id_especialidad       NUMBER(12);
        v_id_convenio           NUMBER(12);
        v_id_tipo_aseguramiento NUMBER(12);
        v_modalidad             VARCHAR2(10);
        v_busqueda                  VARCHAR2(200);
        v_id_profesionales_excluir  VARCHAR2(4000);
        v_pagina                    NUMBER := 1;
        v_registros_pagina      NUMBER := 12;

        v_traza_activa          BOOLEAN := FALSE;
        v_id_config_traza       NUMBER(12) := NULL;
        v_id_traza_ejecucion    NUMBER(12) := NULL;
        v_nivel_detalle_traza   VARCHAR2(30) := 'COMPLETO';
        v_grabar_payloads_traza NUMBER(1) := 1;
        v_fecha_inicio_traza    TIMESTAMP := SYSTIMESTAMP;
    BEGIN
        IF p_json_entrada IS NOT NULL AND DBMS_LOB.GETLENGTH(p_json_entrada) > 0 THEN
            v_obj_in := JSON_OBJECT_T.parse(p_json_entrada);
            
            IF v_obj_in.has('id_usuario_ejecutor') THEN
                v_id_usuario_ejecutor := v_obj_in.get_number('id_usuario_ejecutor');
            END IF;
            IF v_obj_in.has('codigo_traza') THEN
                v_codigo_traza := v_obj_in.get_string('codigo_traza');
            END IF;
            IF v_obj_in.has('id_especialidad') THEN
                v_id_especialidad := v_obj_in.get_number('id_especialidad');
            END IF;
            IF v_obj_in.has('id_convenio') THEN
                v_id_convenio := v_obj_in.get_number('id_convenio');
            END IF;
            IF v_obj_in.has('id_tipo_aseguramiento') THEN
                v_id_tipo_aseguramiento := v_obj_in.get_number('id_tipo_aseguramiento');
            END IF;
            IF v_obj_in.has('modalidad') THEN
                v_modalidad := v_obj_in.get_string('modalidad');
            END IF;
            IF v_obj_in.has('busqueda') THEN
                v_busqueda := v_obj_in.get_string('busqueda');
            END IF;
            IF v_obj_in.has('id_profesionales_excluir') THEN
                v_id_profesionales_excluir := v_obj_in.get_string('id_profesionales_excluir');
            END IF;
            IF v_obj_in.has('pagina') THEN
                v_pagina := NVL(v_obj_in.get_number('pagina'), 1);
            END IF;
            IF v_obj_in.has('registros_pagina') THEN
                v_registros_pagina := NVL(v_obj_in.get_number('registros_pagina'), 12);
            END IF;
        END IF;

        IF v_codigo_traza IS NULL THEN
            v_codigo_traza := RAWTOHEX(SYS_GUID());
        END IF;
        v_ip_origen := SYS_CONTEXT('USERENV', 'IP_ADDRESS');

        -- Telemetría
        v_traza_activa := uti_manejo_trazas_pkg.f_debe_trazar(
            p_nombre_paquete => 'pkgln_directorio_profesionales',
            p_nombre_metodo  => 'p_consultar_directorio',
            p_id_usuario     => v_id_usuario_ejecutor,
            p_id_config_out  => v_id_config_traza,
            p_nivel_out      => v_nivel_detalle_traza,
            p_grabar_pay_out => v_grabar_payloads_traza
        );

        IF v_traza_activa THEN
            uti_manejo_trazas_pkg.p_iniciar_traza(
                p_nombre_paquete   => 'pkgln_directorio_profesionales',
                p_nombre_metodo    => 'p_consultar_directorio',
                p_id_config        => v_id_config_traza,
                p_id_usuario       => v_id_usuario_ejecutor,
                p_codigo_traza     => v_codigo_traza,
                p_ip_origen        => v_ip_origen,
                p_json_entrada     => p_json_entrada,
                p_grabar_payload   => v_grabar_payloads_traza,
                p_id_ejecucion_out => v_id_traza_ejecucion
            );
        END IF;

        -- Delegar consulta relacional multi-tabla a pkgcn_
        p_delegar_consulta_directorio(
            p_json_entrada => p_json_entrada,
            p_json_salida  => p_json_salida
        );

        -- Cierre de telemetría
        IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
            uti_manejo_trazas_pkg.p_finalizar_traza(
                p_id_ejecucion   => v_id_traza_ejecucion,
                p_fecha_inicio   => v_fecha_inicio_traza,
                p_json_salida    => p_json_salida,
                p_grabar_payload => v_grabar_payloads_traza
            );
        END IF;

    EXCEPTION
        WHEN OTHERS THEN
            ROLLBACK;
            IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
                uti_manejo_trazas_pkg.p_finalizar_traza_error(
                    p_id_ejecucion  => v_id_traza_ejecucion,
                    p_fecha_inicio  => v_fecha_inicio_traza,
                    p_codigo_error  => SQLCODE,
                    p_mensaje_error => SQLERRM
                );
            END IF;

            vro_error.tipo                := 'E';
            vro_error.nombre_programa     := 'PKGLN_DIRECTORIO_PROFESIONALES';
            vro_error.nombre_metodo       := 'p_consultar_directorio';
            vro_error.parametros          := p_json_entrada;
            vro_error.codigo_error        := TO_CHAR(SQLCODE);
            vro_error.texto_error         := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
            vro_error.mensaje_error       := SUBSTR(SQLERRM, 1, 4000);
            vro_error.fecha               := f_fecha_actual;
            vro_error.usuario             := NVL(TO_CHAR(v_id_usuario_ejecutor), USER);
            vro_error.id_usuario_creacion := v_id_usuario_ejecutor;

            uti_ge_excepciones_pkg.p_grabar_log(vro_error);

            DECLARE
                v_res_err JSON_OBJECT_T := JSON_OBJECT_T();
            BEGIN
                v_res_err.put('codigo', -20000);
                v_res_err.put('error', -20000);
                v_res_err.put('mensaje', 'Error al consultar directorio: ' || vro_error.mensaje_error);
                p_json_salida := v_res_err.to_clob();
            END;
    END p_consultar_directorio;

    -- 2. Consultar disponibilidad y slots de un profesional (por día, semana o rango)
    PROCEDURE p_consultar_disponibilidad (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_obj_in                JSON_OBJECT_T;
        v_id_usuario            NUMBER(12);
        v_id_usuario_ejecutor   NUMBER(12);
        v_fecha_str             VARCHAR2(30);
        v_fecha                 DATE;
        v_fecha_ini_str         VARCHAR2(30);
        v_fecha_fin_str         VARCHAR2(30);
        v_fecha_inicio          DATE;
        v_fecha_fin             DATE;
        v_tipo_vista            VARCHAR2(20) := 'DIA';
        v_id_convenio           NUMBER(12);
        v_id_tipo_aseguramiento NUMBER(12) := 1;
        v_modalidad             VARCHAR2(10) := 'V';
        v_codigo_traza          VARCHAR2(100);

        v_traza_activa          BOOLEAN := FALSE;
        v_id_config_traza       NUMBER(12) := NULL;
        v_id_traza_ejecucion    NUMBER(12) := NULL;
        v_nivel_detalle_traza   VARCHAR2(30) := 'COMPLETO';
        v_grabar_payloads_traza NUMBER(1) := 1;
        v_fecha_inicio_traza    TIMESTAMP := SYSTIMESTAMP;
    BEGIN
        IF p_json_entrada IS NULL OR DBMS_LOB.GETLENGTH(p_json_entrada) = 0 THEN
            DECLARE
                v_res_err JSON_OBJECT_T := JSON_OBJECT_T();
            BEGIN
                v_res_err.put('codigo', -20001);
                v_res_err.put('error', -20001);
                v_res_err.put('mensaje', 'Payload requerido');
                p_json_salida := v_res_err.to_clob();
            END;
            RETURN;
        END IF;

        v_obj_in := JSON_OBJECT_T.parse(p_json_entrada);
        v_id_usuario := v_obj_in.get_number('id_usuario');
        IF v_id_usuario IS NULL THEN
            DECLARE
                v_res_err JSON_OBJECT_T := JSON_OBJECT_T();
            BEGIN
                v_res_err.put('codigo', -20002);
                v_res_err.put('error', -20002);
                v_res_err.put('mensaje', 'El id_usuario del profesional es obligatorio');
                p_json_salida := v_res_err.to_clob();
            END;
            RETURN;
        END IF;

        IF v_obj_in.has('id_usuario_ejecutor') THEN
            v_id_usuario_ejecutor := v_obj_in.get_number('id_usuario_ejecutor');
        END IF;
        IF v_obj_in.has('codigo_traza') THEN
            v_codigo_traza := v_obj_in.get_string('codigo_traza');
        END IF;
        IF v_codigo_traza IS NULL THEN
            v_codigo_traza := RAWTOHEX(SYS_GUID());
        END IF;

        IF v_obj_in.has('fecha') THEN
            v_fecha_str := v_obj_in.get_string('fecha');
        END IF;
        IF v_obj_in.has('fecha_inicio') THEN
            v_fecha_ini_str := v_obj_in.get_string('fecha_inicio');
        END IF;
        IF v_obj_in.has('fecha_fin') THEN
            v_fecha_fin_str := v_obj_in.get_string('fecha_fin');
        END IF;

        BEGIN
            v_fecha := TO_DATE(TRIM(v_fecha_str), 'YYYY-MM-DD');
        EXCEPTION
            WHEN OTHERS THEN
                v_fecha := TRUNC(f_fecha_actual);
        END;

        BEGIN
            v_fecha_inicio := TO_DATE(TRIM(NVL(v_fecha_ini_str, v_fecha_str)), 'YYYY-MM-DD');
        EXCEPTION
            WHEN OTHERS THEN
                v_fecha_inicio := v_fecha;
        END;

        BEGIN
            v_fecha_fin := TO_DATE(TRIM(NVL(v_fecha_fin_str, NVL(v_fecha_str, v_fecha_ini_str))), 'YYYY-MM-DD');
        EXCEPTION
            WHEN OTHERS THEN
                v_fecha_fin := v_fecha_inicio;
        END;

        IF v_obj_in.has('tipo_vista') THEN
            v_tipo_vista := UPPER(TRIM(v_obj_in.get_string('tipo_vista')));
        END IF;
        IF v_obj_in.has('id_convenio') THEN
            v_id_convenio := v_obj_in.get_number('id_convenio');
        END IF;
        IF v_obj_in.has('id_tipo_aseguramiento') THEN
            v_id_tipo_aseguramiento := v_obj_in.get_number('id_tipo_aseguramiento');
        END IF;
        IF v_obj_in.has('modalidad') THEN
            v_modalidad := v_obj_in.get_string('modalidad');
        END IF;

        -- Telemetría
        v_traza_activa := uti_manejo_trazas_pkg.f_debe_trazar(
            p_nombre_paquete => 'pkgln_directorio_profesionales',
            p_nombre_metodo  => 'p_consultar_disponibilidad',
            p_id_usuario     => v_id_usuario_ejecutor,
            p_id_config_out  => v_id_config_traza,
            p_nivel_out      => v_nivel_detalle_traza,
            p_grabar_pay_out => v_grabar_payloads_traza
        );

        IF v_traza_activa THEN
            uti_manejo_trazas_pkg.p_iniciar_traza(
                p_nombre_paquete   => 'pkgln_directorio_profesionales',
                p_nombre_metodo    => 'p_consultar_disponibilidad',
                p_id_config        => v_id_config_traza,
                p_id_usuario       => v_id_usuario_ejecutor,
                p_codigo_traza     => v_codigo_traza,
                p_ip_origen        => SYS_CONTEXT('USERENV', 'IP_ADDRESS'),
                p_json_entrada     => p_json_entrada,
                p_grabar_payload   => v_grabar_payloads_traza,
                p_id_ejecucion_out => v_id_traza_ejecucion
            );
        END IF;

        -- Orquestación según tipo de vista
        IF v_tipo_vista = 'RANGO' THEN
            DECLARE
                v_f_ini             DATE := TRUNC(v_fecha_inicio);
                v_f_fin             DATE := TRUNC(v_fecha_fin);
                v_f_cur             DATE;
                v_json_dia          CLOB;
                v_obj_dia           JSON_OBJECT_T;
                v_slots_arr         JSON_ARRAY_T;
                v_dias_arr          JSON_ARRAY_T := JSON_ARRAY_T();
                v_res_obj           JSON_OBJECT_T := JSON_OBJECT_T();
                v_total_slots_rango NUMBER := 0;
                v_total_slots_dia   NUMBER;
            BEGIN
                IF v_f_fin < v_f_ini THEN
                    v_f_fin := v_f_ini;
                END IF;
                IF (v_f_fin - v_f_ini) > 365 THEN
                    v_f_fin := v_f_ini + 365;
                END IF;

                v_f_cur := v_f_ini;
                WHILE v_f_cur <= v_f_fin LOOP
                    p_calcular_disponibilidad_dia(
                        p_id_usuario            => v_id_usuario,
                        p_fecha                 => v_f_cur,
                        p_id_convenio           => v_id_convenio,
                        p_id_tipo_aseguramiento => v_id_tipo_aseguramiento,
                        p_modalidad             => v_modalidad,
                        p_json_salida           => v_json_dia
                    );

                    IF v_json_dia IS NOT NULL THEN
                        BEGIN
                            v_obj_dia := JSON_OBJECT_T.parse(v_json_dia);
                            IF v_obj_dia.has('slots') THEN
                                v_slots_arr := v_obj_dia.get_array('slots');
                                IF v_slots_arr IS NOT NULL AND v_slots_arr.get_size > 0 THEN
                                    v_total_slots_dia := v_obj_dia.get_number('total_slots');
                                    v_total_slots_rango := v_total_slots_rango + NVL(v_total_slots_dia, v_slots_arr.get_size);
                                    v_dias_arr.append(v_obj_dia);
                                END IF;
                            END IF;
                        EXCEPTION
                            WHEN OTHERS THEN
                                NULL;
                        END;
                    END IF;

                    v_f_cur := v_f_cur + 1;
                END LOOP;

                v_res_obj.put('codigo', 0);
                v_res_obj.put('mensaje', 'Rango consultado exitosamente');
                v_res_obj.put('id_usuario', v_id_usuario);
                v_res_obj.put('fecha_inicio', TO_CHAR(v_f_ini, 'YYYY-MM-DD'));
                v_res_obj.put('fecha_fin', TO_CHAR(v_f_fin, 'YYYY-MM-DD'));
                v_res_obj.put('total_slots_rango', v_total_slots_rango);
                v_res_obj.put('dias_disponibles', v_dias_arr);
                p_json_salida := v_res_obj.to_clob();
            END;

        ELSIF v_tipo_vista = 'SEMANA' THEN
            DECLARE
                v_dias_arr JSON_ARRAY_T := JSON_ARRAY_T();
                v_json_dia CLOB;
                v_fecha_actual DATE := TRUNC(v_fecha);
            BEGIN
                FOR i IN 0..6 LOOP
                    p_calcular_disponibilidad_dia(
                        p_id_usuario            => v_id_usuario,
                        p_fecha                 => v_fecha_actual + i,
                        p_id_convenio           => v_id_convenio,
                        p_id_tipo_aseguramiento => v_id_tipo_aseguramiento,
                        p_modalidad             => v_modalidad,
                        p_json_salida           => v_json_dia
                    );
                    v_dias_arr.append(JSON_ELEMENT_T.parse(v_json_dia));
                END LOOP;

                DECLARE
                    v_sem_obj JSON_OBJECT_T := JSON_OBJECT_T();
                BEGIN
                    v_sem_obj.put('codigo', 0);
                    v_sem_obj.put('mensaje', 'Disponibilidad semanal recuperada exitosamente');
                    v_sem_obj.put('id_usuario', v_id_usuario);
                    v_sem_obj.put('fecha_inicio', TO_CHAR(v_fecha_actual, 'YYYY-MM-DD'));
                    v_sem_obj.put('fecha_fin', TO_CHAR(v_fecha_actual + 6, 'YYYY-MM-DD'));
                    v_sem_obj.put('semana', v_dias_arr);
                    p_json_salida := v_sem_obj.to_clob();
                END;
            END;

        ELSE
            -- Vista diaria por defecto
            p_calcular_disponibilidad_dia(
                p_id_usuario            => v_id_usuario,
                p_fecha                 => v_fecha,
                p_id_convenio           => v_id_convenio,
                p_id_tipo_aseguramiento => v_id_tipo_aseguramiento,
                p_modalidad             => v_modalidad,
                p_json_salida           => p_json_salida
            );
        END IF;

        -- Cierre de telemetría
        IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
            uti_manejo_trazas_pkg.p_finalizar_traza(
                p_id_ejecucion   => v_id_traza_ejecucion,
                p_fecha_inicio   => v_fecha_inicio_traza,
                p_json_salida    => p_json_salida,
                p_grabar_payload => v_grabar_payloads_traza
            );
        END IF;

    EXCEPTION
        WHEN OTHERS THEN
            vro_error.tipo                := 'E';
            vro_error.nombre_programa     := 'PKGLN_DIRECTORIO_PROFESIONALES';
            vro_error.nombre_metodo       := 'p_consultar_disponibilidad';
            vro_error.parametros          := p_json_entrada;
            vro_error.codigo_error        := TO_CHAR(SQLCODE);
            vro_error.texto_error         := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
            vro_error.mensaje_error       := SUBSTR(SQLERRM, 1, 4000);
            vro_error.fecha               := f_fecha_actual;
            vro_error.usuario             := NVL(TO_CHAR(v_id_usuario_ejecutor), USER);
            vro_error.id_usuario_creacion := v_id_usuario_ejecutor;

            uti_ge_excepciones_pkg.p_grabar_log(vro_error);

            IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
                uti_manejo_trazas_pkg.p_finalizar_traza_error(
                    p_id_ejecucion  => v_id_traza_ejecucion,
                    p_fecha_inicio  => v_fecha_inicio_traza,
                    p_codigo_error  => SQLCODE,
                    p_mensaje_error => SQLERRM
                );
            END IF;

            DECLARE
                v_res_err JSON_OBJECT_T := JSON_OBJECT_T();
            BEGIN
                v_res_err.put('codigo', -20000);
                v_res_err.put('error', -20000);
                v_res_err.put('mensaje', 'Error al consultar disponibilidad: ' || vro_error.mensaje_error);
                p_json_salida := v_res_err.to_clob();
            END;
    END p_consultar_disponibilidad;

    -- 3. Consultar catálogos maestros para los filtros del directorio
    PROCEDURE p_consultar_filtros (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_res_err JSON_OBJECT_T;
    BEGIN
        pkgcn_directorio_profesionales.p_consultar_filtros_catalogo_json(
            p_json_entrada => p_json_entrada,
            p_json_salida  => p_json_salida
        );
    EXCEPTION
        WHEN OTHERS THEN
            vro_error.tipo                := 'E';
            vro_error.nombre_programa     := 'PKGLN_DIRECTORIO_PROFESIONALES';
            vro_error.nombre_metodo       := 'p_consultar_filtros';
            vro_error.parametros          := p_json_entrada;
            vro_error.codigo_error        := TO_CHAR(SQLCODE);
            vro_error.texto_error         := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
            vro_error.mensaje_error       := SUBSTR(SQLERRM, 1, 4000);
            vro_error.fecha               := f_fecha_actual;
            vro_error.usuario             := USER;

            uti_ge_excepciones_pkg.p_grabar_log(vro_error);

            v_res_err := JSON_OBJECT_T();
            v_res_err.put('codigo', -20000);
            v_res_err.put('error', -20000);
            v_res_err.put('mensaje', 'Error al consultar filtros: ' || vro_error.mensaje_error);
            p_json_salida := v_res_err.to_clob();
    END p_consultar_filtros;

    -- 4. Consultar únicamente los intervalos disponibles de un día en formato 12h AM/PM
    -- Retorna: [{"INTERVALO":"08:20 PM"},{"INTERVALO":"08:40 PM"},...]
    PROCEDURE p_consultar_intervalos_dia (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_id_usuario            NUMBER;
        v_fecha_str             VARCHAR2(20);
        v_fecha                 DATE;
        v_aseg_letra            VARCHAR2(5);
        v_mod_letra             VARCHAR2(5);
        v_id_tipo_aseguramiento NUMBER := 1;
        v_modalidad             VARCHAR2(1) := 'V';
        v_id_convenio           NUMBER;

        v_json_dia_completo     CLOB;
        v_obj_dia               JSON_OBJECT_T;
        v_slots_arr             JSON_ARRAY_T;
        v_slot_item             JSON_OBJECT_T;
        v_hora_inicio           VARCHAR2(10);
        v_disponible            NUMBER;
        v_hora_12h              VARCHAR2(20);

        v_resultado_arr         JSON_ARRAY_T := JSON_ARRAY_T();
        v_item_res              JSON_OBJECT_T;
    BEGIN
        IF p_json_entrada IS NULL THEN
            p_json_salida := TO_CLOB('[]');
            RETURN;
        END IF;

        v_id_usuario  := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario'));
        v_fecha_str   := TRIM(JSON_VALUE(p_json_entrada, '$.fecha'));
        v_aseg_letra  := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.tipo_aseguramiento')));
        v_mod_letra   := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.clase_atencion')));
        v_id_convenio := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio'));

        IF v_id_usuario IS NULL OR v_fecha_str IS NULL THEN
            p_json_salida := TO_CLOB('[]');
            RETURN;
        END IF;

        BEGIN
            v_fecha := TO_DATE(v_fecha_str, 'YYYY-MM-DD');
        EXCEPTION
            WHEN OTHERS THEN
                p_json_salida := TO_CLOB('[]');
                RETURN;
        END;

        -- Regla: Tipo de aseguramiento: (V)oluntario = 1 por defecto, (O)bligatorio = 2
        IF v_aseg_letra = 'O' THEN
            v_id_tipo_aseguramiento := 2;
        ELSE
            v_id_tipo_aseguramiento := 1;
        END IF;

        -- Regla: Clase de atención: (V)irtual por defecto, (D)omiciliario
        IF v_mod_letra = 'D' THEN
            v_modalidad := 'D';
        ELSE
            v_modalidad := 'V';
        END IF;

        -- Ejecutar la lógica de disponibilidad en memoria
        p_calcular_disponibilidad_dia(
            p_id_usuario            => v_id_usuario,
            p_fecha                 => v_fecha,
            p_id_convenio           => v_id_convenio,
            p_id_tipo_aseguramiento => v_id_tipo_aseguramiento,
            p_modalidad             => v_modalidad,
            p_json_salida           => v_json_dia_completo
        );

        IF v_json_dia_completo IS NULL THEN
            p_json_salida := TO_CLOB('[]');
            RETURN;
        END IF;

        v_obj_dia := JSON_OBJECT_T.parse(v_json_dia_completo);
        IF NOT v_obj_dia.has('slots') THEN
            p_json_salida := TO_CLOB('[]');
            RETURN;
        END IF;

        v_slots_arr := v_obj_dia.get_array('slots');
        IF v_slots_arr IS NULL OR v_slots_arr.get_size = 0 THEN
            p_json_salida := TO_CLOB('[]');
            RETURN;
        END IF;

        FOR i IN 0 .. (v_slots_arr.get_size - 1) LOOP
            v_slot_item := JSON_OBJECT_T(v_slots_arr.get(i));
            v_disponible := 1;
            IF v_slot_item.has('disponible') THEN
                v_disponible := v_slot_item.get_number('disponible');
            END IF;

            IF v_disponible = 1 AND v_slot_item.has('hora_inicio') THEN
                v_hora_inicio := v_slot_item.get_string('hora_inicio');
                
                BEGIN
                    v_hora_12h := TO_CHAR(TO_DATE(v_hora_inicio, 'HH24:MI'), 'HH:MI AM');
                EXCEPTION
                    WHEN OTHERS THEN
                        v_hora_12h := v_hora_inicio;
                END;

                v_item_res := JSON_OBJECT_T();
                v_item_res.put('INTERVALO', v_hora_12h);
                v_resultado_arr.append(v_item_res);
            END IF;
        END LOOP;

        p_json_salida := v_resultado_arr.to_clob();
    EXCEPTION
        WHEN OTHERS THEN
            p_json_salida := TO_CLOB('[]');
    END p_consultar_intervalos_dia;

    -- 5. Consultar intervalos disponibles en un rango de fechas con formato dd/mm/yyyy
    -- Retorna: [{"fecha":"27/10/2026","intervalos":[{"INTERVALO":"08:20 PM"},...]},...]
    -- Optimizado: precarga turnos, festivos, ausencias y bitmaps una sola vez por rango (cero N+1 y cero parseo JSON intermedio)
    PROCEDURE p_consultar_intervalos_rango (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_id_usuario            NUMBER;
        v_fecha_ini_str         VARCHAR2(20);
        v_fecha_fin_str         VARCHAR2(20);
        v_fecha_inicio          DATE;
        v_fecha_fin             DATE;
        v_fecha_cur             DATE;
        v_aseg_letra            VARCHAR2(5);
        v_mod_letra             VARCHAR2(5);
        v_id_tipo_aseguramiento NUMBER;
        v_id_entidad            NUMBER;
        v_modalidad             VARCHAR2(1) := 'V';
        v_id_convenio           NUMBER;
        v_id_entidad_hijo       NUMBER;
        v_solo_disp_str         VARCHAR2(5);
        v_solo_disp             BOOLEAN := TRUE;

        v_fecha_actual          DATE := f_fecha_actual;
        v_trunc_actual          DATE := TRUNC(v_fecha_actual);
        v_fecha_limite_hoy      DATE := v_fecha_actual + (3 / 24);
        v_trabaja_festivos      VARCHAR2(1) := 'N';
        v_duracion_min          NUMBER := 20;
        v_json_rango            CLOB;
        v_json_tiempo           CLOB;

        v_cur                   SYS_REFCURSOR;
        v_turnos_all            t_turnos_rango_tab;
        v_ausencias             t_ausencias_tab;
        v_bitmaps_map           t_bitmap_map;
        v_festivos_map          t_festivos_map;

        v_idx                   PLS_INTEGER := 0;
        v_origen                VARCHAR2(1);
        v_dia_sem               VARCHAR2(10);
        v_id_t                  NUMBER;
        v_h_desde               VARCHAR2(10);
        v_h_hasta               VARCHAR2(10);
        v_conv                  NUMBER;
        v_aseg                  NUMBER;
        v_f_ini                 DATE;
        v_f_fin                 DATE;
        v_bm_fecha              VARCHAR2(10);
        v_bm_val                VARCHAR2(288);

        v_fecha_key             VARCHAR2(10);
        v_bloqueado             BOOLEAN;
        v_es_domingo            BOOLEAN;
        v_es_festivo            BOOLEAN;
        v_origen_aplica         VARCHAR2(1);
        v_tiene_por_dia         BOOLEAN;
        v_tiene_pers            BOOLEAN;
        v_tiene_base            BOOLEAN;
        v_tipo_aplica           VARCHAR2(30);
        v_bitmap_ocupado        VARCHAR2(288);
        v_actual                NUMBER;
        v_slot_fin              NUMBER;
        v_idx_inicio            NUMBER;
        v_idx_fin               NUMBER;
        v_ocupado               BOOLEAN;
        v_fecha_hora_slot       DATE;
        v_hora_12h              VARCHAR2(20);

        v_resultado_arr         JSON_ARRAY_T := JSON_ARRAY_T();
        v_intervalos_arr        JSON_ARRAY_T;
        v_dia_obj               JSON_OBJECT_T;
        v_item_res              JSON_OBJECT_T;
        vro_entidad             tkr_entidades%ROWTYPE;
    BEGIN
        IF p_json_entrada IS NULL THEN
            p_json_salida := TO_CLOB('[]');
            RETURN;
        END IF;

        v_id_usuario    := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario'));
        v_id_entidad    := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_entidad'));
        v_fecha_ini_str := TRIM(JSON_VALUE(p_json_entrada, '$.fecha_inicio'));
        IF v_fecha_ini_str IS NULL THEN
            v_fecha_ini_str := TRIM(JSON_VALUE(p_json_entrada, '$.fecha'));
        END IF;
        v_fecha_fin_str := TRIM(JSON_VALUE(p_json_entrada, '$.fecha_fin'));
        v_aseg_letra    := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.tipo_aseguramiento')));
        v_mod_letra     := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.clase_atencion')));
        -- Nota: en v_id_convenio se esta enviando el id_entidad_hijo y no el id_convenio
        v_id_entidad_hijo := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio'));
        v_solo_disp_str   := UPPER(TRIM(JSON_VALUE(p_json_entrada, '$.solo_disponibles')));

        IF v_id_usuario IS NULL OR v_fecha_ini_str IS NULL THEN
            p_json_salida := TO_CLOB('[]');
            RETURN;
        END IF;

        BEGIN
            IF INSTR(v_fecha_ini_str, '/') > 0 THEN
                v_fecha_inicio := TRUNC(TO_DATE(v_fecha_ini_str, 'DD/MM/YYYY'));
            ELSE
                v_fecha_inicio := TRUNC(TO_DATE(v_fecha_ini_str, 'YYYY-MM-DD'));
            END IF;
        EXCEPTION
            WHEN OTHERS THEN
                p_json_salida := TO_CLOB('[]');
                RETURN;
        END;

        IF v_fecha_fin_str IS NOT NULL THEN
            BEGIN
                IF INSTR(v_fecha_fin_str, '/') > 0 THEN
                    v_fecha_fin := TRUNC(TO_DATE(v_fecha_fin_str, 'DD/MM/YYYY'));
                ELSE
                    v_fecha_fin := TRUNC(TO_DATE(v_fecha_fin_str, 'YYYY-MM-DD'));
                END IF;
            EXCEPTION
                WHEN OTHERS THEN
                    v_fecha_fin := v_fecha_inicio;
            END;
        ELSE
            v_fecha_fin := v_fecha_inicio;
        END IF;

        IF v_fecha_fin < v_fecha_inicio THEN
            DECLARE
                v_tmp DATE := v_fecha_inicio;
            BEGIN
                v_fecha_inicio := v_fecha_fin;
                v_fecha_fin := v_tmp;
            END;
        END IF;

        IF (v_fecha_fin - v_fecha_inicio) > 365 THEN
            v_fecha_fin := v_fecha_inicio + 365;
        END IF;

        IF v_aseg_letra IS NOT NULL AND v_id_entidad_hijo IS NOT NULL AND pkgtkr_entidades_dao.f_existe(v_id_entidad_hijo, vro_entidad) = TRUE THEN
            v_id_tipo_aseguramiento := vro_entidad.id_tipo_aseguramiento;
        END IF;
        IF v_id_entidad IS NOT NULL AND v_id_tipo_aseguramiento IS NULL THEN
            IF pkgtkr_entidades_dao.f_existe(v_id_entidad, vro_entidad) = TRUE THEN
                v_id_tipo_aseguramiento := vro_entidad.id_tipo_aseguramiento;
            END IF;
        END IF;
        IF v_id_tipo_aseguramiento IS NULL THEN
            IF v_aseg_letra = 'O' THEN
                v_id_tipo_aseguramiento := 2;
            ELSE
                v_id_tipo_aseguramiento := 1;
            END IF;
        END IF;

        pkgca_tkr_convenios.p_convenio_entidad_hijo(v_id_entidad_hijo, v_id_convenio);
        IF v_mod_letra = 'D' THEN
            v_modalidad := 'D';
        ELSE
            v_modalidad := 'V';
        END IF;

        IF v_solo_disp_str = 'N' THEN
            v_solo_disp := FALSE;
        ELSE
            v_solo_disp := TRUE;
        END IF;

        -- 1. Construir payload de rango y precargar turnos una sola vez
        SELECT JSON_OBJECT(
                   'id_usuario'            VALUE v_id_usuario,
                   'fecha_inicio'          VALUE TO_CHAR(v_fecha_inicio, 'YYYY-MM-DD'),
                   'fecha_fin'             VALUE TO_CHAR(v_fecha_fin, 'YYYY-MM-DD'),
                   'id_convenio'           VALUE v_id_entidad_hijo,
                   'id_tipo_aseguramiento' VALUE v_id_tipo_aseguramiento,
                   'modalidad'             VALUE v_modalidad
                   RETURNING CLOB
               )
          INTO v_json_rango
          FROM DUAL;

        v_cur := pkgcn_directorio_profesionales.f_consultar_turnos_rango(v_json_rango);
        LOOP
            FETCH v_cur INTO v_origen, v_dia_sem, v_id_t, v_h_desde, v_h_hasta, v_conv, v_aseg, v_f_ini, v_f_fin;
            EXIT WHEN v_cur%NOTFOUND;
            v_idx := v_idx + 1;
            v_turnos_all(v_idx).origen                := v_origen;
            v_turnos_all(v_idx).dia_semana            := v_dia_sem;
            v_turnos_all(v_idx).id                    := v_id_t;
            v_turnos_all(v_idx).hora_desde            := v_h_desde;
            v_turnos_all(v_idx).hora_hasta            := v_h_hasta;
            v_turnos_all(v_idx).min_inicio            := f_hora_a_minutos(v_h_desde);
            v_turnos_all(v_idx).min_fin               := f_hora_a_minutos(v_h_hasta);
            v_turnos_all(v_idx).id_convenio           := v_conv;
            v_turnos_all(v_idx).id_tipo_aseguramiento := v_aseg;
            v_turnos_all(v_idx).fecha_inicial         := TRUNC(v_f_ini);
            v_turnos_all(v_idx).fecha_final           := TRUNC(v_f_fin);
        END LOOP;
        CLOSE v_cur;

        IF v_turnos_all.COUNT = 0 AND v_solo_disp THEN
            p_json_salida := TO_CLOB('[]');
            RETURN;
        END IF;

        -- 2. Precargar metadatos, festivos, ausencias y bitmaps una sola vez para todo el rango
        v_trabaja_festivos := NVL(pkgca_tkr_usuarios.f_trabaja_festivos(v_id_usuario), 'N');

        SELECT JSON_OBJECT(
                   'id_usuario'            VALUE v_id_usuario,
                   'id_tipo_aseguramiento' VALUE v_id_tipo_aseguramiento,
                   'modalidad'             VALUE v_modalidad
                   RETURNING CLOB
               )
          INTO v_json_tiempo
          FROM DUAL;
        v_duracion_min := pkgca_tkr_tiempos_atencion.f_obtener_duracion_cita(v_json_tiempo);
        IF NVL(v_duracion_min, 0) <= 0 THEN
            v_duracion_min := 20;
        END IF;

        p_cargar_festivos_map(v_festivos_map, 1);

        v_idx := 0;
        v_cur := pkgcn_directorio_profesionales.f_consultar_ausencias_rango(v_json_rango);
        LOOP
            FETCH v_cur INTO v_f_ini, v_f_fin;
            EXIT WHEN v_cur%NOTFOUND;
            v_idx := v_idx + 1;
            v_ausencias(v_idx).fecha_inicial := v_f_ini;
            v_ausencias(v_idx).fecha_final   := v_f_fin;
        END LOOP;
        CLOSE v_cur;

        v_cur := pkgcn_directorio_profesionales.f_consultar_bitmaps_rango(v_json_rango);
        LOOP
            FETCH v_cur INTO v_bm_fecha, v_bm_val;
            EXIT WHEN v_cur%NOTFOUND;
            IF v_bm_fecha IS NOT NULL THEN
                IF v_bitmaps_map.EXISTS(v_bm_fecha) THEN
                    v_bitmaps_map(v_bm_fecha) := f_combinar_bitmaps(v_bitmaps_map(v_bm_fecha), v_bm_val);
                ELSE
                    v_bitmaps_map(v_bm_fecha) := v_bm_val;
                END IF;
            END IF;
        END LOOP;
        CLOSE v_cur;

        -- 3. Calcular intervalos día por día en memoria
        v_fecha_cur := v_fecha_inicio;
        WHILE v_fecha_cur <= v_fecha_fin LOOP
            v_intervalos_arr := JSON_ARRAY_T();
            v_fecha_key      := TO_CHAR(v_fecha_cur, 'YYYY-MM-DD');

            v_bloqueado := FALSE;
            FOR k IN 1 .. v_ausencias.COUNT LOOP
                IF v_fecha_cur >= v_ausencias(k).fecha_inicial AND v_fecha_cur <= v_ausencias(k).fecha_final THEN
                    v_bloqueado := TRUE;
                    EXIT;
                END IF;
            END LOOP;

            IF NOT v_bloqueado AND v_turnos_all.COUNT > 0 THEN
                v_dia_sem       := f_obtener_dia_semana(v_fecha_cur);
                v_es_domingo    := (v_dia_sem = 'DO');
                v_es_festivo    := v_festivos_map.EXISTS(v_fecha_key);

                -- Priorizar franjas ('F') vigentes para el día evaluado; si no hay franja vigente, aplicar horario ('H')
                v_origen_aplica := 'H';
                FOR i IN 1 .. v_turnos_all.COUNT LOOP
                    IF v_turnos_all(i).origen = 'F' AND v_turnos_all(i).dia_semana = v_dia_sem THEN
                        IF NVL(v_turnos_all(i).fecha_inicial, v_fecha_cur) <= v_fecha_cur
                           AND NVL(v_turnos_all(i).fecha_final, v_fecha_cur) >= v_fecha_cur THEN
                            v_origen_aplica := 'F';
                            EXIT;
                        END IF;
                    END IF;
                END LOOP;

                v_tiene_por_dia := FALSE;
                v_tiene_pers    := FALSE;
                v_tiene_base    := FALSE;

                FOR i IN 1 .. v_turnos_all.COUNT LOOP
                    IF v_turnos_all(i).origen = v_origen_aplica AND v_turnos_all(i).dia_semana = v_dia_sem THEN
                        IF v_turnos_all(i).fecha_inicial = v_fecha_cur AND v_turnos_all(i).fecha_final = v_fecha_cur THEN
                            v_tiene_por_dia := TRUE;
                        ELSIF v_turnos_all(i).fecha_inicial <= v_fecha_cur AND v_turnos_all(i).fecha_final >= v_fecha_cur AND v_turnos_all(i).fecha_inicial <> v_turnos_all(i).fecha_final THEN
                            v_tiene_pers := TRUE;
                        ELSIF v_turnos_all(i).fecha_inicial <= v_fecha_cur AND v_turnos_all(i).fecha_final IS NULL THEN
                            v_tiene_base := TRUE;
                        END IF;
                    END IF;
                END LOOP;

                IF v_tiene_por_dia THEN
                    v_tipo_aplica := 'POR_DIA';
                ELSIF (v_es_domingo OR v_es_festivo) AND v_trabaja_festivos = 'N' THEN
                    v_tipo_aplica := 'NINGUNO';
                ELSIF v_tiene_pers THEN
                    v_tipo_aplica := 'PERSONALIZADO';
                ELSIF v_tiene_base THEN
                    v_tipo_aplica := 'BASE';
                ELSE
                    v_tipo_aplica := 'NINGUNO';
                END IF;

                IF v_tipo_aplica <> 'NINGUNO' THEN
                    IF v_bitmaps_map.EXISTS(v_fecha_key) THEN
                        v_bitmap_ocupado := v_bitmaps_map(v_fecha_key);
                    ELSE
                        v_bitmap_ocupado := RPAD('0', 288, '0');
                    END IF;

                    FOR i IN 1 .. v_turnos_all.COUNT LOOP
                        IF v_turnos_all(i).origen = v_origen_aplica AND v_turnos_all(i).dia_semana = v_dia_sem AND (
                            (v_tipo_aplica = 'POR_DIA' AND v_turnos_all(i).fecha_inicial = v_fecha_cur AND v_turnos_all(i).fecha_final = v_fecha_cur)
                            OR (v_tipo_aplica = 'PERSONALIZADO' AND v_turnos_all(i).fecha_inicial <= v_fecha_cur AND v_turnos_all(i).fecha_final >= v_fecha_cur AND v_turnos_all(i).fecha_inicial <> v_turnos_all(i).fecha_final)
                            OR (v_tipo_aplica = 'BASE' AND v_turnos_all(i).fecha_inicial <= v_fecha_cur AND v_turnos_all(i).fecha_final IS NULL)
                        ) THEN
                            v_actual := v_turnos_all(i).min_inicio;
                            WHILE (v_actual + v_duracion_min) <= v_turnos_all(i).min_fin LOOP
                                v_slot_fin := v_actual + v_duracion_min;
                                v_fecha_hora_slot := v_fecha_cur + (v_actual / 1440);

                                IF (v_fecha_cur = v_trunc_actual AND v_fecha_hora_slot >= v_fecha_limite_hoy)
                                   OR (v_fecha_cur > v_trunc_actual) THEN
                                    v_idx_inicio := TRUNC(v_actual / 5) + 1;
                                    v_idx_fin    := TRUNC(v_slot_fin / 5);
                                    v_ocupado    := FALSE;

                                    FOR b_idx IN v_idx_inicio .. v_idx_fin LOOP
                                        IF b_idx BETWEEN 1 AND 288 THEN
                                            IF SUBSTR(v_bitmap_ocupado, b_idx, 1) = '1' THEN
                                                v_ocupado := TRUE;
                                                EXIT;
                                            END IF;
                                        END IF;
                                    END LOOP;

                                    IF NOT v_ocupado THEN
                                        v_hora_12h := TO_CHAR(v_fecha_hora_slot, 'HH:MI AM');
                                        v_item_res := JSON_OBJECT_T();
                                        v_item_res.put('INTERVALO', v_hora_12h);
                                        v_intervalos_arr.append(v_item_res);
                                    END IF;
                                END IF;

                                v_actual := v_slot_fin;
                            END LOOP;
                        END IF;
                    END LOOP;
                END IF;
            END IF;

            IF NOT v_solo_disp OR v_intervalos_arr.get_size > 0 THEN
                v_dia_obj := JSON_OBJECT_T();
                v_dia_obj.put('fecha', TO_CHAR(v_fecha_cur, 'DD/MM/YYYY'));
                v_dia_obj.put('intervalos', v_intervalos_arr);
                v_resultado_arr.append(v_dia_obj);
            END IF;

            v_fecha_cur := v_fecha_cur + 1;
        END LOOP;

        p_json_salida := v_resultado_arr.to_clob();
    EXCEPTION
        WHEN OTHERS THEN
            IF v_cur%ISOPEN THEN
                CLOSE v_cur;
            END IF;
            p_json_salida := TO_CLOB('[]');
    END p_consultar_intervalos_rango;

    -- 6. Orquestar la actualización de slots de cita (Marcar/Desmarcar) en el bitmap
    PROCEDURE p_actualizar_slots_cita (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_id_usuario            NUMBER;
        v_fecha_hora_str        VARCHAR2(50);
        v_fecha_hora            DATE;
        v_fecha_dia_str         VARCHAR2(10);
        v_duracion_min          NUMBER;
        v_tipo_operacion        VARCHAR2(2);
        v_id_convenio           NUMBER;
        v_id_tipo_aseguramiento NUMBER;
        v_modalidad             VARCHAR2(5);

        v_min_inicio            NUMBER;
        v_min_fin               NUMBER;
        v_idx_inicio            NUMBER;
        v_idx_fin               NUMBER;
        v_caracter_bit          VARCHAR2(1);
        v_filas_afectadas       NUMBER := 0;

        v_json_ca               CLOB;

        v_traza_activa          BOOLEAN := FALSE;
        v_id_config_traza       NUMBER(12) := NULL;
        v_id_traza_ejecucion    NUMBER(12) := NULL;
        v_nivel_detalle_traza   VARCHAR2(30) := 'COMPLETO';
        v_grabar_payloads_traza NUMBER(1) := 1;
        v_codigo_traza          VARCHAR2(100);
        v_ip_origen             VARCHAR2(50) := 'LOCAL';
        v_id_usuario_ejecutor   NUMBER(12) := NULL;
        v_fecha_inicio_traza    TIMESTAMP := SYSTIMESTAMP;

        v_res_json              JSON_OBJECT_T;
    BEGIN
        IF p_json_entrada IS NULL THEN
            v_res_json := JSON_OBJECT_T();
            v_res_json.put('codigo', -20001);
            v_res_json.put('error', -20001);
            v_res_json.put('mensaje', 'Payload JSON de entrada es obligatorio');
            p_json_salida := v_res_json.to_clob();
            RETURN;
        END IF;

        v_id_usuario            := NVL(TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_profesional')),
                                       TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario')));
        v_fecha_hora_str        := TRIM(JSON_VALUE(p_json_entrada, '$.fecha_hora'));
        v_tipo_operacion        := UPPER(TRIM(NVL(JSON_VALUE(p_json_entrada, '$.tipo_operacion'), 'M')));
        v_id_convenio           := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio'));
        v_id_tipo_aseguramiento := NVL(TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_tipo_aseguramiento')), 1);
        v_modalidad             := UPPER(TRIM(NVL(JSON_VALUE(p_json_entrada, '$.modalidad'),
                                                  NVL(JSON_VALUE(p_json_entrada, '$.clase_atencion'), 'V'))));
        v_duracion_min          := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.duracion_minutos'));
        v_codigo_traza          := NVL(JSON_VALUE(p_json_entrada, '$.codigo_traza'), SYS_GUID());
        v_id_usuario_ejecutor   := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario_ejecutor'));

        v_traza_activa := uti_manejo_trazas_pkg.f_debe_trazar(
            p_nombre_paquete   => 'PKGLN_DIRECTORIO_PROFESIONALES',
            p_nombre_metodo    => 'p_actualizar_slots_cita',
            p_id_usuario       => v_id_usuario_ejecutor,
            p_id_config_out    => v_id_config_traza,
            p_nivel_out        => v_nivel_detalle_traza,
            p_grabar_pay_out   => v_grabar_payloads_traza
        );

        IF v_traza_activa THEN
            uti_manejo_trazas_pkg.p_iniciar_traza(
                p_nombre_paquete   => 'PKGLN_DIRECTORIO_PROFESIONALES',
                p_nombre_metodo    => 'p_actualizar_slots_cita',
                p_id_config        => v_id_config_traza,
                p_id_usuario       => v_id_usuario_ejecutor,
                p_codigo_traza     => v_codigo_traza,
                p_ip_origen        => v_ip_origen,
                p_json_entrada     => CASE WHEN v_grabar_payloads_traza = 1 THEN p_json_entrada ELSE NULL END,
                p_grabar_payload   => v_grabar_payloads_traza,
                p_id_ejecucion_out => v_id_traza_ejecucion
            );
        END IF;

        IF v_id_usuario IS NULL OR v_fecha_hora_str IS NULL THEN
            v_res_json := JSON_OBJECT_T();
            v_res_json.put('codigo', -20002);
            v_res_json.put('error', -20002);
            v_res_json.put('mensaje', 'Los campos id_profesional/id_usuario y fecha_hora son obligatorios');
            p_json_salida := v_res_json.to_clob();
            RETURN;
        END IF;

        IF v_tipo_operacion NOT IN ('M', 'D') THEN
            v_res_json := JSON_OBJECT_T();
            v_res_json.put('codigo', -20003);
            v_res_json.put('error', -20003);
            v_res_json.put('mensaje', 'tipo_operacion invalido. Debe ser M (Marcar) o D (Desmarcar)');
            p_json_salida := v_res_json.to_clob();
            RETURN;
        END IF;

        IF v_duracion_min IS NULL OR v_duracion_min <= 0 THEN
            DECLARE
                v_obj_tiempo JSON_OBJECT_T := JSON_OBJECT_T();
            BEGIN
                v_obj_tiempo.put('id_usuario', v_id_usuario);
                v_obj_tiempo.put('id_tipo_aseguramiento', v_id_tipo_aseguramiento);
                v_obj_tiempo.put('modalidad', v_modalidad);
                v_duracion_min := pkgca_tkr_tiempos_atencion.f_obtener_duracion_cita(v_obj_tiempo.to_clob());
            END;

            IF v_duracion_min IS NULL OR v_duracion_min <= 0 THEN
                v_duracion_min := 20;
            END IF;
        END IF;

        DECLARE
            v_err_fecha VARCHAR2(1000);
        BEGIN
            IF INSTR(v_fecha_hora_str, 'T') > 0 THEN
                v_fecha_hora := TO_DATE(SUBSTR(v_fecha_hora_str, 1, 19), 'YYYY-MM-DD"T"HH24:MI:SS');
            ELSIF LENGTH(v_fecha_hora_str) >= 16 THEN
                v_fecha_hora := TO_DATE(SUBSTR(v_fecha_hora_str, 1, 16), 'YYYY-MM-DD HH24:MI');
            ELSE
                v_res_json := JSON_OBJECT_T();
                v_res_json.put('codigo', -20004);
                v_res_json.put('error', -20004);
                v_res_json.put('mensaje', 'Formato de fecha_hora invalido. Use YYYY-MM-DD HH24:MI');
                p_json_salida := v_res_json.to_clob();
                RETURN;
            END IF;
        EXCEPTION
            WHEN OTHERS THEN
                v_err_fecha := SUBSTR(SQLERRM, 1, 1000);
                v_res_json := JSON_OBJECT_T();
                v_res_json.put('codigo', -20004);
                v_res_json.put('error', -20004);
                v_res_json.put('mensaje', 'Error al interpretar fecha_hora: ' || v_err_fecha);
                p_json_salida := v_res_json.to_clob();
                RETURN;
        END;

        v_fecha_dia_str := TO_CHAR(v_fecha_hora, 'YYYY-MM-DD');
        v_min_inicio    := TO_NUMBER(TO_CHAR(v_fecha_hora, 'HH24')) * 60 + TO_NUMBER(TO_CHAR(v_fecha_hora, 'MI'));
        v_min_fin       := v_min_inicio + v_duracion_min;

        v_idx_inicio := TRUNC(v_min_inicio / 5) + 1;
        v_idx_fin    := TRUNC(v_min_fin / 5);

        IF v_idx_inicio < 1 THEN v_idx_inicio := 1; END IF;
        IF v_idx_fin > 288 THEN v_idx_fin := 288; END IF;

        IF v_tipo_operacion = 'M' THEN
            v_caracter_bit := '1';
        ELSE
            v_caracter_bit := '0';
        END IF;

        DECLARE
            v_obj_ca JSON_OBJECT_T := JSON_OBJECT_T();
        BEGIN
            v_obj_ca.put('id_usuario', v_id_usuario);
            v_obj_ca.put('fecha', v_fecha_dia_str);
            v_obj_ca.put('idx_inicio', v_idx_inicio);
            v_obj_ca.put('idx_fin', v_idx_fin);
            v_obj_ca.put('caracter_bit', v_caracter_bit);
            v_obj_ca.put('id_convenio', v_id_convenio);
            v_obj_ca.put('id_tipo_aseguramiento', v_id_tipo_aseguramiento);
            v_obj_ca.put('modalidad', v_modalidad);
            v_json_ca := v_obj_ca.to_clob();
        END;

        -- Invocación DML mono-tabla
        pkgca_tkr_disponibilidad_bitmap.p_actualizar_bitmap_ocupado(
            p_json_entrada    => v_json_ca,
            p_filas_afectadas => v_filas_afectadas
        );

        -- Confirmación controlada exclusiva de la capa pkgln_
        p_do_commit('pkgln_directorio_profesionales.p_actualizar_slots_cita');

        IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
            uti_manejo_trazas_pkg.p_finalizar_traza(
                p_id_ejecucion   => v_id_traza_ejecucion,
                p_fecha_inicio   => v_fecha_inicio_traza,
                p_json_salida    => '{"codigo": 0, "filas_afectadas": ' || v_filas_afectadas || '}',
                p_grabar_payload => v_grabar_payloads_traza
            );
        END IF;

        v_res_json := JSON_OBJECT_T();
        v_res_json.put('codigo', 0);
        v_res_json.put('mensaje', CASE 
                                     WHEN v_tipo_operacion = 'M' THEN 'Slots de cita reservados/marcados exitosamente'
                                     ELSE 'Slots de cita liberados/desmarcados exitosamente'
                                 END);
        v_res_json.put('id_profesional', v_id_usuario);
        v_res_json.put('id_usuario', v_id_usuario);
        v_res_json.put('fecha', v_fecha_dia_str);
        v_res_json.put('hora_inicio', TO_CHAR(v_fecha_hora, 'HH24:MI'));
        v_res_json.put('duracion_minutos', v_duracion_min);
        v_res_json.put('idx_inicio', v_idx_inicio);
        v_res_json.put('idx_fin', v_idx_fin);
        v_res_json.put('tipo_operacion', v_tipo_operacion);
        v_res_json.put('filas_afectadas', v_filas_afectadas);
        p_json_salida := v_res_json.to_clob();

    EXCEPTION
        WHEN OTHERS THEN
            ROLLBACK;

            vro_error.tipo                := 'E';
            vro_error.nombre_programa     := 'PKGLN_DIRECTORIO_PROFESIONALES';
            vro_error.nombre_metodo       := 'p_actualizar_slots_cita';
            vro_error.parametros          := p_json_entrada;
            vro_error.codigo_error        := TO_CHAR(SQLCODE);
            vro_error.texto_error         := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
            vro_error.mensaje_error       := SUBSTR(SQLERRM, 1, 4000);
            vro_error.fecha               := f_fecha_actual;
            vro_error.usuario             := NVL(TO_CHAR(v_id_usuario_ejecutor), USER);
            vro_error.id_usuario_creacion := v_id_usuario_ejecutor;

            uti_ge_excepciones_pkg.p_grabar_log(vro_error);

            IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
                uti_manejo_trazas_pkg.p_finalizar_traza_error(
                    p_id_ejecucion  => v_id_traza_ejecucion,
                    p_fecha_inicio  => v_fecha_inicio_traza,
                    p_codigo_error  => SQLCODE,
                    p_mensaje_error => SQLERRM
                );
            END IF;

            v_res_json := JSON_OBJECT_T();
            v_res_json.put('codigo', -20000);
            v_res_json.put('error', -20000);
            v_res_json.put('mensaje', 'Error al actualizar slots de cita: ' || vro_error.mensaje_error);
            p_json_salida := v_res_json.to_clob();
    END p_actualizar_slots_cita;

    -- 7. Marcar o desmarcar un rango explícito de slots pasando id_usuario, fecha_hora y duracion_minutos
    PROCEDURE p_marcar_desmarcar_slots (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_id_usuario            NUMBER;
        v_fecha_hora_str        VARCHAR2(50);
        v_fecha_hora            DATE;
        v_fecha_dia_str         VARCHAR2(10);
        v_duracion_min          NUMBER;
        v_tipo_operacion        VARCHAR2(2);
        v_id_convenio           NUMBER;
        v_id_tipo_aseguramiento NUMBER;
        v_modalidad             VARCHAR2(5);

        v_min_inicio            NUMBER;
        v_min_fin               NUMBER;
        v_idx_inicio            NUMBER;
        v_idx_fin               NUMBER;
        v_caracter_bit          VARCHAR2(1);
        v_filas_afectadas       NUMBER := 0;

        v_obj_ca                JSON_OBJECT_T;
        v_json_ca               CLOB;
        v_res_json              JSON_OBJECT_T;
    BEGIN
        IF p_json_entrada IS NULL THEN
            v_res_json := JSON_OBJECT_T();
            v_res_json.put('codigo', -20001);
            v_res_json.put('error', -20001);
            v_res_json.put('mensaje', 'Payload JSON de entrada es obligatorio');
            p_json_salida := v_res_json.to_clob();
            RETURN;
        END IF;

        v_id_usuario            := NVL(TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_profesional')),
                                       TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_usuario')));
        v_fecha_hora_str        := TRIM(JSON_VALUE(p_json_entrada, '$.fecha_hora'));
        v_duracion_min          := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.duracion_minutos'));
        
        v_tipo_operacion        := UPPER(TRIM(NVL(JSON_VALUE(p_json_entrada, '$.tipo_operacion'),
                                              NVL(JSON_VALUE(p_json_entrada, '$.operacion'),
                                              NVL(JSON_VALUE(p_json_entrada, '$.accion'), 'M')))));
        IF v_tipo_operacion IN ('DESMARCAR', 'LIBERAR', 'CANCELAR', 'D', '0') THEN
            v_tipo_operacion := 'D';
        ELSE
            v_tipo_operacion := 'M';
        END IF;

        v_id_convenio           := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_convenio'));
        v_id_tipo_aseguramiento := TO_NUMBER(JSON_VALUE(p_json_entrada, '$.id_tipo_aseguramiento'));
        v_modalidad             := UPPER(TRIM(NVL(JSON_VALUE(p_json_entrada, '$.modalidad'),
                                                  JSON_VALUE(p_json_entrada, '$.clase_atencion'))));

        IF v_id_usuario IS NULL OR v_fecha_hora_str IS NULL OR v_duracion_min IS NULL OR v_duracion_min <= 0 THEN
            v_res_json := JSON_OBJECT_T();
            v_res_json.put('codigo', -20002);
            v_res_json.put('error', -20002);
            v_res_json.put('mensaje', 'Los parametros id_usuario, fecha_hora y duracion_minutos son obligatorios');
            p_json_salida := v_res_json.to_clob();
            RETURN;
        END IF;

        BEGIN
            IF INSTR(v_fecha_hora_str, 'T') > 0 THEN
                v_fecha_hora := TO_DATE(SUBSTR(v_fecha_hora_str, 1, 19), 'YYYY-MM-DD"T"HH24:MI:SS');
            ELSIF LENGTH(v_fecha_hora_str) >= 16 THEN
                v_fecha_hora := TO_DATE(SUBSTR(v_fecha_hora_str, 1, 16), 'YYYY-MM-DD HH24:MI');
            ELSE
                v_res_json := JSON_OBJECT_T();
                v_res_json.put('codigo', -20004);
                v_res_json.put('error', -20004);
                v_res_json.put('mensaje', 'Formato de fecha_hora invalido. Use YYYY-MM-DD HH24:MI');
                p_json_salida := v_res_json.to_clob();
                RETURN;
            END IF;
        EXCEPTION
            WHEN OTHERS THEN
                v_res_json := JSON_OBJECT_T();
                v_res_json.put('codigo', -20004);
                v_res_json.put('error', -20004);
                v_res_json.put('mensaje', 'Error al interpretar fecha_hora: ' || SUBSTR(SQLERRM, 1, 500));
                p_json_salida := v_res_json.to_clob();
                RETURN;
        END;

        v_fecha_dia_str := TO_CHAR(v_fecha_hora, 'YYYY-MM-DD');
        v_min_inicio    := TO_NUMBER(TO_CHAR(v_fecha_hora, 'HH24')) * 60 + TO_NUMBER(TO_CHAR(v_fecha_hora, 'MI'));
        v_min_fin       := v_min_inicio + v_duracion_min;

        v_idx_inicio := TRUNC(v_min_inicio / 5) + 1;
        v_idx_fin    := TRUNC(v_min_fin / 5);

        IF v_idx_inicio < 1 THEN v_idx_inicio := 1; END IF;
        IF v_idx_fin > 288 THEN v_idx_fin := 288; END IF;

        IF v_tipo_operacion = 'M' THEN
            v_caracter_bit := '1';
        ELSE
            v_caracter_bit := '0';
        END IF;

        v_obj_ca := JSON_OBJECT_T();
        v_obj_ca.put('id_usuario', v_id_usuario);
        v_obj_ca.put('fecha', v_fecha_dia_str);
        v_obj_ca.put('idx_inicio', v_idx_inicio);
        v_obj_ca.put('idx_fin', v_idx_fin);
        v_obj_ca.put('caracter_bit', v_caracter_bit);
        IF v_id_convenio IS NOT NULL THEN
            v_obj_ca.put('id_convenio', v_id_convenio);
        END IF;
        IF v_id_tipo_aseguramiento IS NOT NULL THEN
            v_obj_ca.put('id_tipo_aseguramiento', v_id_tipo_aseguramiento);
        END IF;
        IF v_modalidad IS NOT NULL THEN
            v_obj_ca.put('modalidad', v_modalidad);
        END IF;
        v_json_ca := v_obj_ca.to_clob();

        pkgca_tkr_disponibilidad_bitmap.p_actualizar_bitmap_ocupado(
            p_json_entrada    => v_json_ca,
            p_filas_afectadas => v_filas_afectadas
        );

        p_do_commit('pkgln_directorio_profesionales.p_marcar_desmarcar_slots');

        v_res_json := JSON_OBJECT_T();
        v_res_json.put('codigo', 0);
        v_res_json.put('mensaje', CASE 
                                     WHEN v_tipo_operacion = 'M' THEN 'Slots reservados/marcados exitosamente'
                                     ELSE 'Slots liberados/desmarcados exitosamente'
                                 END);
        v_res_json.put('id_profesional', v_id_usuario);
        v_res_json.put('id_usuario', v_id_usuario);
        v_res_json.put('fecha', v_fecha_dia_str);
        v_res_json.put('hora_inicio', TO_CHAR(v_fecha_hora, 'HH24:MI'));
        v_res_json.put('duracion_minutos', v_duracion_min);
        v_res_json.put('idx_inicio', v_idx_inicio);
        v_res_json.put('idx_fin', v_idx_fin);
        v_res_json.put('tipo_operacion', v_tipo_operacion);
        v_res_json.put('filas_afectadas', v_filas_afectadas);
        p_json_salida := v_res_json.to_clob();

    EXCEPTION
        WHEN OTHERS THEN
            ROLLBACK;

            vro_error.tipo                := 'E';
            vro_error.nombre_programa     := 'PKGLN_DIRECTORIO_PROFESIONALES';
            vro_error.nombre_metodo       := 'p_marcar_desmarcar_slots';
            vro_error.parametros          := p_json_entrada;
            vro_error.codigo_error        := TO_CHAR(SQLCODE);
            vro_error.texto_error         := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
            vro_error.mensaje_error       := SUBSTR(SQLERRM, 1, 4000);
            vro_error.fecha               := f_fecha_actual;
            vro_error.usuario             := USER;
            vro_error.id_usuario_creacion := NULL;

            uti_ge_excepciones_pkg.p_grabar_log(vro_error);

            v_res_json := JSON_OBJECT_T();
            v_res_json.put('codigo', -20000);
            v_res_json.put('error', -20000);
            v_res_json.put('mensaje', 'Error al marcar/desmarcar slots: ' || vro_error.mensaje_error);
            p_json_salida := v_res_json.to_clob();
    END p_marcar_desmarcar_slots;

    -- 8. Consultar detalle del profesional seleccionado
    PROCEDURE p_consultar_detalle_profesional (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_obj_in              JSON_OBJECT_T;
        v_res_err             JSON_OBJECT_T;
        v_id_usuario          NUMBER(12);
        v_id_usuario_ejecutor NUMBER(12);
        v_codigo_traza        VARCHAR2(100);

        v_traza_activa          BOOLEAN := FALSE;
        v_id_config_traza       NUMBER(12) := NULL;
        v_id_traza_ejecucion    NUMBER(12) := NULL;
        v_nivel_detalle_traza   VARCHAR2(30) := 'COMPLETO';
        v_grabar_payloads_traza NUMBER(1) := 1;
        v_fecha_inicio_traza    TIMESTAMP := SYSTIMESTAMP;
    BEGIN
        IF p_json_entrada IS NULL OR DBMS_LOB.GETLENGTH(p_json_entrada) = 0 THEN
            v_res_err := JSON_OBJECT_T();
            v_res_err.put('codigo', -20001);
            v_res_err.put('error', -20001);
            v_res_err.put('mensaje', 'Payload requerido');
            p_json_salida := v_res_err.to_clob();
            RETURN;
        END IF;

        v_obj_in     := JSON_OBJECT_T.parse(p_json_entrada);
        v_id_usuario := NVL(v_obj_in.get_number('id_usuario'), v_obj_in.get_number('id'));

        IF v_id_usuario IS NULL THEN
            v_res_err := JSON_OBJECT_T();
            v_res_err.put('codigo', -20002);
            v_res_err.put('error', -20002);
            v_res_err.put('mensaje', 'El id_usuario o id del profesional es obligatorio');
            p_json_salida := v_res_err.to_clob();
            RETURN;
        END IF;

        IF v_obj_in.has('id_usuario_ejecutor') THEN
            v_id_usuario_ejecutor := v_obj_in.get_number('id_usuario_ejecutor');
        END IF;
        IF v_obj_in.has('codigo_traza') THEN
            v_codigo_traza := v_obj_in.get_string('codigo_traza');
        END IF;
        IF v_codigo_traza IS NULL THEN
            v_codigo_traza := RAWTOHEX(SYS_GUID());
        END IF;

        -- Telemetría institucional
        v_traza_activa := uti_manejo_trazas_pkg.f_debe_trazar(
            p_nombre_paquete => 'PKGLN_DIRECTORIO_PROFESIONALES',
            p_nombre_metodo  => 'p_consultar_detalle_profesional',
            p_id_usuario     => v_id_usuario_ejecutor,
            p_id_config_out  => v_id_config_traza,
            p_nivel_out      => v_nivel_detalle_traza,
            p_grabar_pay_out => v_grabar_payloads_traza
        );

        IF v_traza_activa THEN
            uti_manejo_trazas_pkg.p_iniciar_traza(
                p_nombre_paquete   => 'PKGLN_DIRECTORIO_PROFESIONALES',
                p_nombre_metodo    => 'p_consultar_detalle_profesional',
                p_id_config        => v_id_config_traza,
                p_id_usuario       => v_id_usuario_ejecutor,
                p_codigo_traza     => v_codigo_traza,
                p_ip_origen        => SYS_CONTEXT('USERENV', 'IP_ADDRESS'),
                p_json_entrada     => p_json_entrada,
                p_grabar_payload   => v_grabar_payloads_traza,
                p_id_ejecucion_out => v_id_traza_ejecucion
            );
        END IF;

        -- Delegar consulta relacional multi-tabla a pkgcn_
        pkgcn_directorio_profesionales.p_consultar_detalle_profesional(
            p_json_entrada => p_json_entrada,
            p_json_salida  => p_json_salida
        );

        IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
            uti_manejo_trazas_pkg.p_finalizar_traza(
                p_id_ejecucion   => v_id_traza_ejecucion,
                p_fecha_inicio   => v_fecha_inicio_traza,
                p_json_salida    => p_json_salida,
                p_grabar_payload => v_grabar_payloads_traza
            );
        END IF;

    EXCEPTION
        WHEN OTHERS THEN
            vro_error.tipo                := 'E';
            vro_error.nombre_programa     := 'PKGLN_DIRECTORIO_PROFESIONALES';
            vro_error.nombre_metodo       := 'p_consultar_detalle_profesional';
            vro_error.parametros          := p_json_entrada;
            vro_error.codigo_error        := TO_CHAR(SQLCODE);
            vro_error.texto_error         := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
            vro_error.mensaje_error       := SUBSTR(SQLERRM, 1, 4000);
            vro_error.fecha               := f_fecha_actual;
            vro_error.usuario             := NVL(TO_CHAR(v_id_usuario_ejecutor), USER);
            vro_error.id_usuario_creacion := v_id_usuario_ejecutor;

            uti_ge_excepciones_pkg.p_grabar_log(vro_error);

            IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
                uti_manejo_trazas_pkg.p_finalizar_traza_error(
                    p_id_ejecucion  => v_id_traza_ejecucion,
                    p_fecha_inicio  => v_fecha_inicio_traza,
                    p_codigo_error  => SQLCODE,
                    p_mensaje_error => SQLERRM
                );
            END IF;

            v_res_err := JSON_OBJECT_T();
            v_res_err.put('codigo', -20000);
            v_res_err.put('error', -20000);
            v_res_err.put('mensaje', 'Error al consultar detalle del profesional: ' || vro_error.mensaje_error);
            p_json_salida := v_res_err.to_clob();
    END p_consultar_detalle_profesional;

    -- 9. Consultar profesionales sin disponibilidad horaria en un rango de fechas agrupados por especialidad
    PROCEDURE p_consultar_sin_disponibilidad (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_obj_in                    JSON_OBJECT_T;
        v_res_out                   JSON_OBJECT_T;
        v_res_err                   JSON_OBJECT_T;
        v_arr_especialidades        JSON_ARRAY_T := JSON_ARRAY_T();
        v_arr_doctores              JSON_ARRAY_T;
        v_obj_esp                   JSON_OBJECT_T;
        v_obj_doc                   JSON_OBJECT_T;

        v_fecha_ini_str             VARCHAR2(30);
        v_fecha_fin_str             VARCHAR2(30);
        v_fecha_inicio              DATE;
        v_fecha_fin                 DATE;
        v_id_convenio               NUMBER(12);
        v_id_tipo_aseguramiento     NUMBER(12);
        v_modalidad                 VARCHAR2(2);
        v_id_especialidad_fil       NUMBER(12);
        v_id_profesionales_excluir  VARCHAR2(4000);

        v_id_usuario_ejecutor       NUMBER(12) := 1;
        v_codigo_traza              VARCHAR2(100);
        v_id_traza_ejecucion        NUMBER(12);
        v_id_config_traza           NUMBER(12);
        v_nivel_detalle_traza       VARCHAR2(20);
        v_grabar_payloads_traza     VARCHAR2(1);
        v_traza_activa              BOOLEAN;
        v_fecha_inicio_traza        TIMESTAMP := SYSTIMESTAMP;

        -- Cursor de todas las especialidades del sistema
        CURSOR c_todas_especialidades IS
            SELECT e.id AS id_especialidad,
                   e.nombre_especialidad
              FROM tkr_especialidades e
             WHERE (v_id_especialidad_fil IS NULL OR e.id = v_id_especialidad_fil)
             ORDER BY e.nombre_especialidad ASC;

        -- Cursor de médicos habilitados
        CURSOR c_profesionales IS
            SELECT u.id AS id_usuario,
                   TRIM(u.nombres || ' ' || u.apellidos) AS nombre_completo,
                   u.correo_electronico,
                   u.telefono
              FROM tkr_usuarios u
             WHERE u.estado = 'A'
               AND NVL(u.ocultar_directorio, 'N') = 'N'
               AND (
                   v_id_profesionales_excluir IS NULL
                   OR INSTR(',' || REPLACE(v_id_profesionales_excluir, ' ', '') || ',', ',' || TO_CHAR(u.id) || ',') = 0
               )
             ORDER BY u.nombres, u.apellidos;

        -- Cursor de especialidades asignadas al médico
        CURSOR c_especialidades_doc (cp_id_usuario NUMBER) IS
            SELECT eu.id_especialidad,
                   e.nombre_especialidad
              FROM tkr_especialidades_usuario eu,
                   tkr_especialidades         e
             WHERE eu.id_usuario      = cp_id_usuario
               AND e.id               = eu.id_especialidad;

        v_payload_disp              JSON_OBJECT_T;
        v_salida_disp               CLOB;
        v_obj_disp                  JSON_OBJECT_T;
        v_total_slots_rango         NUMBER := 0;
        v_dias_servicio             VARCHAR2(200);
        v_motivo                    VARCHAR2(200);

        TYPE t_doctor_sin_disp IS RECORD (
            id_usuario      NUMBER(12),
            nombre_completo VARCHAR2(200),
            correo          VARCHAR2(200),
            telefono        VARCHAR2(50),
            days_of_service VARCHAR2(200),
            motivo          VARCHAR2(200),
            id_especialidad NUMBER(12),
            nombre_esp      VARCHAR2(150)
        );
        TYPE t_tab_doctores IS TABLE OF t_doctor_sin_disp INDEX BY PLS_INTEGER;
        v_doctores_sin_disp         t_tab_doctores;
        v_idx_doc                   PLS_INTEGER := 0;

        v_total_sin_disp            NUMBER := 0;
        v_total_esp_sin_medicos     NUMBER := 0;
        v_total_med_sin_cupos       NUMBER := 0;
        v_docs_en_esp               PLS_INTEGER := 0;
    BEGIN
        IF p_json_entrada IS NOT NULL THEN
            v_obj_in := JSON_OBJECT_T.parse(p_json_entrada);
            IF v_obj_in.has('fecha_inicio') THEN
                v_fecha_ini_str := v_obj_in.get_string('fecha_inicio');
            END IF;
            IF v_obj_in.has('fecha_fin') THEN
                v_fecha_fin_str := v_obj_in.get_string('fecha_fin');
            END IF;
            IF v_obj_in.has('id_convenio') THEN
                v_id_convenio := v_obj_in.get_number('id_convenio');
            END IF;
            IF v_obj_in.has('id_tipo_aseguramiento') THEN
                v_id_tipo_aseguramiento := v_obj_in.get_number('id_tipo_aseguramiento');
            END IF;
            IF v_obj_in.has('modalidad') THEN
                v_modalidad := v_obj_in.get_string('modalidad');
            END IF;
            IF v_obj_in.has('codigo_traza') THEN
                v_codigo_traza := v_obj_in.get_string('codigo_traza');
            END IF;
            IF v_obj_in.has('id_usuario_ejecutor') THEN
                v_id_usuario_ejecutor := v_obj_in.get_number('id_usuario_ejecutor');
            END IF;
            IF v_obj_in.has('id_especialidad') THEN
                v_id_especialidad_fil := v_obj_in.get_number('id_especialidad');
            END IF;
            IF v_obj_in.has('id_profesionales_excluir') THEN
                v_id_profesionales_excluir := v_obj_in.get_string('id_profesionales_excluir');
            END IF;
        END IF;

        IF v_codigo_traza IS NULL THEN
            v_codigo_traza := RAWTOHEX(SYS_GUID());
        END IF;

        IF v_fecha_ini_str IS NOT NULL THEN
            IF INSTR(v_fecha_ini_str, '/') > 0 THEN
                v_fecha_inicio := TRUNC(TO_DATE(SUBSTR(v_fecha_ini_str, 1, 10), 'DD/MM/YYYY'));
            ELSE
                v_fecha_inicio := TRUNC(TO_DATE(SUBSTR(v_fecha_ini_str, 1, 10), 'YYYY-MM-DD'));
            END IF;
        ELSE
            v_fecha_inicio := TRUNC(f_fecha_actual);
        END IF;

        IF v_fecha_fin_str IS NOT NULL THEN
            IF INSTR(v_fecha_fin_str, '/') > 0 THEN
                v_fecha_fin := TRUNC(TO_DATE(SUBSTR(v_fecha_fin_str, 1, 10), 'DD/MM/YYYY'));
            ELSE
                v_fecha_fin := TRUNC(TO_DATE(SUBSTR(v_fecha_fin_str, 1, 10), 'YYYY-MM-DD'));
            END IF;
        ELSE
            v_fecha_fin := v_fecha_inicio + 6;
        END IF;

        IF v_fecha_fin < v_fecha_inicio THEN
            v_fecha_fin := v_fecha_inicio;
        END IF;

        -- Telemetría
        v_traza_activa := uti_manejo_trazas_pkg.f_debe_trazar(
            p_nombre_paquete => 'PKGLN_DIRECTORIO_PROFESIONALES',
            p_nombre_metodo  => 'p_consultar_sin_disponibilidad',
            p_id_usuario     => v_id_usuario_ejecutor,
            p_id_config_out  => v_id_config_traza,
            p_nivel_out      => v_nivel_detalle_traza,
            p_grabar_pay_out => v_grabar_payloads_traza
        );

        IF v_traza_activa THEN
            uti_manejo_trazas_pkg.p_iniciar_traza(
                p_nombre_paquete   => 'PKGLN_DIRECTORIO_PROFESIONALES',
                p_nombre_metodo    => 'p_consultar_sin_disponibilidad',
                p_id_config        => v_id_config_traza,
                p_id_usuario       => v_id_usuario_ejecutor,
                p_codigo_traza     => v_codigo_traza,
                p_ip_origen        => SYS_CONTEXT('USERENV', 'IP_ADDRESS'),
                p_json_entrada     => p_json_entrada,
                p_grabar_payload   => v_grabar_payloads_traza,
                p_id_ejecucion_out => v_id_traza_ejecucion
            );
        END IF;

        -- 1. Evaluar disponibilidad de cada médico habilitado
        FOR r_prof IN c_profesionales LOOP
            v_payload_disp := JSON_OBJECT_T();
            v_payload_disp.put('id_usuario', r_prof.id_usuario);
            v_payload_disp.put('tipo_vista', 'RANGO');
            v_payload_disp.put('fecha_inicio', TO_CHAR(v_fecha_inicio, 'YYYY-MM-DD'));
            v_payload_disp.put('fecha_fin', TO_CHAR(v_fecha_fin, 'YYYY-MM-DD'));
            IF v_id_convenio IS NOT NULL THEN
                v_payload_disp.put('id_convenio', v_id_convenio);
            END IF;
            IF v_id_tipo_aseguramiento IS NOT NULL THEN
                v_payload_disp.put('id_tipo_aseguramiento', v_id_tipo_aseguramiento);
            END IF;
            IF v_modalidad IS NOT NULL THEN
                v_payload_disp.put('modalidad', v_modalidad);
            END IF;

            p_consultar_disponibilidad(
                p_json_entrada => v_payload_disp.to_clob(),
                p_json_salida  => v_salida_disp
            );

            v_obj_disp := JSON_OBJECT_T.parse(v_salida_disp);
            v_total_slots_rango := NVL(v_obj_disp.get_number('total_slots_rango'), 0);

            -- Si no tiene intervalos disponibles en el rango
            IF v_total_slots_rango = 0 THEN
                v_dias_servicio := pkgcn_directorio_profesionales.f_dias_servicio_profesional(
                    r_prof.id_usuario,
                    TO_CHAR(v_fecha_inicio, 'YYYY-MM-DD'),
                    TO_CHAR(v_fecha_fin, 'YYYY-MM-DD'),
                    v_id_convenio,
                    v_id_tipo_aseguramiento
                );

                IF v_dias_servicio IS NULL THEN
                    v_motivo := 'Sin horarios programados en el rango';
                ELSE
                    v_motivo := 'Horarios configurados (' || v_dias_servicio || ') pero sin slots libres';
                END IF;

                -- Asociar a las especialidades asignadas al médico
                FOR r_esp IN c_especialidades_doc(r_prof.id_usuario) LOOP
                    IF v_id_especialidad_fil IS NULL OR r_esp.id_especialidad = v_id_especialidad_fil THEN
                        v_idx_doc := v_idx_doc + 1;
                        v_doctores_sin_disp(v_idx_doc).id_usuario      := r_prof.id_usuario;
                        v_doctores_sin_disp(v_idx_doc).nombre_completo := r_prof.nombre_completo;
                        v_doctores_sin_disp(v_idx_doc).correo          := r_prof.correo_electronico;
                        v_doctores_sin_disp(v_idx_doc).telefono        := r_prof.telefono;
                        v_doctores_sin_disp(v_idx_doc).days_of_service := NVL(v_dias_servicio, 'Sin horarios');
                        v_doctores_sin_disp(v_idx_doc).motivo          := v_motivo;
                        v_doctores_sin_disp(v_idx_doc).id_especialidad := r_esp.id_especialidad;
                        v_doctores_sin_disp(v_idx_doc).nombre_esp      := r_esp.nombre_especialidad;
                    END IF;
                END LOOP;

                v_total_med_sin_cupos := v_total_med_sin_cupos + 1;
            END IF;
        END LOOP;

        -- 2. Recorrer TODAS las especialidades del sistema e incluir tanto las que no tienen médicos
        -- como las que tienen médicos con 0 cupos
        FOR r_todas IN c_todas_especialidades LOOP
            v_docs_en_esp := 0;
            v_arr_doctores := JSON_ARRAY_T();

            FOR j IN 1..v_idx_doc LOOP
                IF v_doctores_sin_disp(j).id_especialidad = r_todas.id_especialidad THEN
                    v_docs_en_esp := v_docs_en_esp + 1;
                    v_obj_doc := JSON_OBJECT_T();
                    v_obj_doc.put('id', v_doctores_sin_disp(j).id_usuario);
                    v_obj_doc.put('id_usuario', v_doctores_sin_disp(j).id_usuario);
                    v_obj_doc.put('fullName', v_doctores_sin_disp(j).nombre_completo);
                    v_obj_doc.put('nombre_completo', v_doctores_sin_disp(j).nombre_completo);
                    v_obj_doc.put('correo', v_doctores_sin_disp(j).correo);
                    v_obj_doc.put('telefono', v_doctores_sin_disp(j).telefono);
                    v_obj_doc.put('days_of_service', v_doctores_sin_disp(j).days_of_service);
                    v_obj_doc.put('motivo', v_doctores_sin_disp(j).motivo);
                    v_arr_doctores.append(v_obj_doc);
                END IF;
            END LOOP;

            -- Verificar si la especialidad tiene profesionales asignados en BD
            DECLARE
                v_cant_asignados NUMBER := 0;
            BEGIN
                SELECT COUNT(1)
                  INTO v_cant_asignados
                  FROM tkr_especialidades_usuario eu,
                       tkr_usuarios               u
                 WHERE eu.id_especialidad = r_todas.id_especialidad
                   AND u.id               = eu.id_usuario
                   AND u.estado           = 'A'
                   AND NVL(u.ocultar_directorio, 'N') = 'N';

                IF v_cant_asignados = 0 THEN
                    -- Caso: Especialidad sin médicos asignados
                    v_total_esp_sin_medicos := v_total_esp_sin_medicos + 1;
                    v_total_sin_disp        := v_total_sin_disp + 1;

                    v_obj_esp := JSON_OBJECT_T();
                    v_obj_esp.put('id_especialidad', r_todas.id_especialidad);
                    v_obj_esp.put('nombre_especialidad', r_todas.nombre_especialidad);
                    v_obj_esp.put('tiene_profesionales', false);
                    v_obj_esp.put('tipo', 'SIN_PROFESIONALES');
                    v_obj_esp.put('total_profesionales', 0);
                    v_obj_esp.put('profesionales', JSON_ARRAY_T());
                    v_arr_especialidades.append(v_obj_esp);

                ELSIF v_docs_en_esp > 0 THEN
                    -- Caso: Especialidad con médicos pero sin cupos libres en el rango
                    v_total_sin_disp := v_total_sin_disp + 1;

                    v_obj_esp := JSON_OBJECT_T();
                    v_obj_esp.put('id_especialidad', r_todas.id_especialidad);
                    v_obj_esp.put('nombre_especialidad', r_todas.nombre_especialidad);
                    v_obj_esp.put('tiene_profesionales', true);
                    v_obj_esp.put('tipo', 'CON_PROFESIONALES_SIN_DISPONIBILIDAD');
                    v_obj_esp.put('total_profesionales', v_docs_en_esp);
                    v_obj_esp.put('profesionales', v_arr_doctores);
                    v_arr_especialidades.append(v_obj_esp);
                END IF;
            END;
        END LOOP;

        v_res_out := JSON_OBJECT_T();
        v_res_out.put('codigo', 0);
        v_res_out.put('mensaje', 'Consulta de especialidades y profesionales sin disponibilidad completada exitosamente');
        v_res_out.put('fecha_inicio', TO_CHAR(v_fecha_inicio, 'YYYY-MM-DD'));
        v_res_out.put('fecha_fin', TO_CHAR(v_fecha_fin, 'YYYY-MM-DD'));
        v_res_out.put('total_sin_disponibilidad', v_total_sin_disp);
        v_res_out.put('total_especialidades_sin_medicos', v_total_esp_sin_medicos);
        v_res_out.put('total_medicos_sin_cupos', v_total_med_sin_cupos);
        v_res_out.put('especialidades', v_arr_especialidades);

        p_json_salida := v_res_out.to_clob();

        IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
            uti_manejo_trazas_pkg.p_finalizar_traza(
                p_id_ejecucion   => v_id_traza_ejecucion,
                p_fecha_inicio   => v_fecha_inicio_traza,
                p_json_salida    => p_json_salida,
                p_grabar_payload => v_grabar_payloads_traza
            );
        END IF;

    EXCEPTION
        WHEN OTHERS THEN
            vro_error.tipo                := 'E';
            vro_error.nombre_programa     := 'PKGLN_DIRECTORIO_PROFESIONALES';
            vro_error.nombre_metodo       := 'p_consultar_sin_disponibilidad';
            vro_error.parametros          := p_json_entrada;
            vro_error.codigo_error        := TO_CHAR(SQLCODE);
            vro_error.texto_error         := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
            vro_error.mensaje_error       := SUBSTR(SQLERRM, 1, 4000);
            vro_error.fecha               := f_fecha_actual;
            vro_error.usuario             := NVL(TO_CHAR(v_id_usuario_ejecutor), USER);
            vro_error.id_usuario_creacion := v_id_usuario_ejecutor;

            uti_ge_excepciones_pkg.p_grabar_log(vro_error);

            IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
                uti_manejo_trazas_pkg.p_finalizar_traza_error(
                    p_id_ejecucion  => v_id_traza_ejecucion,
                    p_fecha_inicio  => v_fecha_inicio_traza,
                    p_codigo_error  => SQLCODE,
                    p_mensaje_error => SQLERRM
                );
            END IF;

            v_res_err := JSON_OBJECT_T();
            v_res_err.put('codigo', -20000);
            v_res_err.put('error', -20000);
            v_res_err.put('mensaje', 'Error al consultar profesionales sin disponibilidad: ' || vro_error.mensaje_error);
            p_json_salida := v_res_err.to_clob();
    END p_consultar_sin_disponibilidad;

    -- 10. Calcular capacidades de atención de un profesional en un rango de fechas según franjas horarias
    FUNCTION f_consultar_capacidades_profesional (
        p_json_entrada IN CLOB
    ) RETURN CLOB IS
        v_obj_in                JSON_OBJECT_T;
        v_id_usuario            NUMBER(12);
        v_id_usuario_ejecutor   NUMBER(12);
        v_fecha_ini_str         VARCHAR2(30);
        v_fecha_fin_str         VARCHAR2(30);
        v_fecha_inicio          DATE;
        v_fecha_fin             DATE;
        v_fecha_cur             DATE;
        v_modalidad             VARCHAR2(10) := 'V';
        v_codigo_traza          VARCHAR2(100);

        v_traza_activa          BOOLEAN := FALSE;
        v_id_config_traza       NUMBER(12) := NULL;
        v_id_traza_ejecucion    NUMBER(12) := NULL;
        v_nivel_detalle_traza   VARCHAR2(30) := 'COMPLETO';
        v_grabar_payloads_traza NUMBER(1) := 1;
        v_fecha_inicio_traza    TIMESTAMP := SYSTIMESTAMP;

        v_duracion_vol          NUMBER := 20;
        v_duracion_obl          NUMBER := 20;
        v_trabaja_festivos      VARCHAR2(1) := 'N';
        v_dia_semana            VARCHAR2(10);
        v_es_domingo            BOOLEAN;
        v_es_festivo            BOOLEAN;
        v_bloqueado_ausencia    BOOLEAN;

        v_dias_habiles          NUMBER := 0;
        v_minutos_totales       NUMBER := 0;
        v_cap_todo_vol          NUMBER := 0;
        v_cap_todo_obl          NUMBER := 0;
        v_cap_franja_vol        NUMBER := 0;
        v_cap_franja_obl        NUMBER := 0;

        TYPE t_franja_rec IS RECORD (
            id                    NUMBER,
            hora_desde            VARCHAR2(10),
            hora_hasta            VARCHAR2(10),
            id_convenio           NUMBER,
            nombre_convenio       VARCHAR2(200),
            id_tipo_aseguramiento NUMBER,
            tipo_aseguramiento    VARCHAR2(100),
            fecha_inicial         DATE,
            fecha_final           DATE,
            tipo_vigencia         VARCHAR2(30)
        );
        TYPE t_franjas_tab IS TABLE OF t_franja_rec INDEX BY PLS_INTEGER;

        TYPE t_conv_cap_rec IS RECORD (
            id_convenio           NUMBER,
            nombre_convenio       VARCHAR2(200),
            id_tipo_aseguramiento NUMBER,
            tipo_aseguramiento    VARCHAR2(100),
            duracion_minutos      NUMBER,
            atenciones            NUMBER,
            minutos_totales       NUMBER
        );
        TYPE t_conv_cap_tab IS TABLE OF t_conv_cap_rec INDEX BY PLS_INTEGER;
        v_conv_caps             t_conv_cap_tab;
        v_conv_idx              PLS_INTEGER;

        v_cur_franjas           SYS_REFCURSOR;
        v_franjas_dia           t_franjas_tab;
        v_idx_f                 PLS_INTEGER;
        v_tiene_por_dia         BOOLEAN;
        v_tiene_personalizado   BOOLEAN;
        v_tiene_base            BOOLEAN;
        v_tipo_aplica           VARCHAR2(30);

        v_rec_id                NUMBER;
        v_rec_h_desde           VARCHAR2(10);
        v_rec_h_hasta           VARCHAR2(10);
        v_rec_conv              NUMBER;
        v_rec_nom_conv          VARCHAR2(200);
        v_rec_aseg              NUMBER;
        v_rec_nom_aseg          VARCHAR2(100);
        v_rec_f_ini             DATE;
        v_rec_f_fin             DATE;

        v_min_turno             NUMBER;
        v_dur_turno             NUMBER;
        v_atenc_turno           NUMBER;
        v_obj_tiempo            JSON_OBJECT_T;
        v_obj_franja_in         JSON_OBJECT_T;

        v_res_obj               JSON_OBJECT_T;
        v_arr_aseg              JSON_ARRAY_T;
        v_arr_conv              JSON_ARRAY_T;
        v_item_obj              JSON_OBJECT_T;
        v_json_salida           CLOB;
    BEGIN
        IF p_json_entrada IS NULL OR DBMS_LOB.GETLENGTH(p_json_entrada) = 0 THEN
            v_res_obj := JSON_OBJECT_T();
            v_res_obj.put('codigo', -20001);
            v_res_obj.put('error', -20001);
            v_res_obj.put('mensaje', 'El payload JSON de entrada es obligatorio');
            RETURN v_res_obj.to_clob();
        END IF;

        v_obj_in := JSON_OBJECT_T.parse(p_json_entrada);

        IF v_obj_in.has('id_profesional') AND NOT v_obj_in.get('id_profesional').is_null THEN
            v_id_usuario := v_obj_in.get_number('id_profesional');
        ELSIF v_obj_in.has('id_usuario') AND NOT v_obj_in.get('id_usuario').is_null THEN
            v_id_usuario := v_obj_in.get_number('id_usuario');
        END IF;

        IF v_id_usuario IS NULL THEN
            v_res_obj := JSON_OBJECT_T();
            v_res_obj.put('codigo', -20002);
            v_res_obj.put('error', -20002);
            v_res_obj.put('mensaje', 'El campo id_profesional (o id_usuario) es obligatorio');
            RETURN v_res_obj.to_clob();
        END IF;

        IF v_obj_in.has('fecha_inicio') AND NOT v_obj_in.get('fecha_inicio').is_null THEN
            v_fecha_ini_str := TRIM(v_obj_in.get_string('fecha_inicio'));
        END IF;
        IF v_obj_in.has('fecha_fin') AND NOT v_obj_in.get('fecha_fin').is_null THEN
            v_fecha_fin_str := TRIM(v_obj_in.get_string('fecha_fin'));
        END IF;

        IF v_fecha_ini_str IS NULL THEN
            v_res_obj := JSON_OBJECT_T();
            v_res_obj.put('codigo', -20003);
            v_res_obj.put('error', -20003);
            v_res_obj.put('mensaje', 'El campo fecha_inicio (YYYY-MM-DD) es obligatorio');
            RETURN v_res_obj.to_clob();
        END IF;

        BEGIN
            v_fecha_inicio := TRUNC(TO_DATE(SUBSTR(v_fecha_ini_str, 1, 10), 'YYYY-MM-DD'));
        EXCEPTION
            WHEN OTHERS THEN
                v_res_obj := JSON_OBJECT_T();
                v_res_obj.put('codigo', -20004);
                v_res_obj.put('error', -20004);
                v_res_obj.put('mensaje', 'Formato inválido en fecha_inicio. Use YYYY-MM-DD');
                RETURN v_res_obj.to_clob();
        END;

        IF v_fecha_fin_str IS NOT NULL THEN
            BEGIN
                v_fecha_fin := TRUNC(TO_DATE(SUBSTR(v_fecha_fin_str, 1, 10), 'YYYY-MM-DD'));
            EXCEPTION
                WHEN OTHERS THEN
                    v_res_obj := JSON_OBJECT_T();
                    v_res_obj.put('codigo', -20004);
                    v_res_obj.put('error', -20004);
                    v_res_obj.put('mensaje', 'Formato inválido en fecha_fin. Use YYYY-MM-DD');
                    RETURN v_res_obj.to_clob();
            END;
        ELSE
            v_fecha_fin := v_fecha_inicio;
        END IF;

        IF v_fecha_fin < v_fecha_inicio THEN
            v_fecha_fin := v_fecha_inicio;
        END IF;
        IF (v_fecha_fin - v_fecha_inicio) > 365 THEN
            v_fecha_fin := v_fecha_inicio + 365;
        END IF;

        IF v_obj_in.has('modalidad') AND NOT v_obj_in.get('modalidad').is_null THEN
            v_modalidad := NVL(UPPER(TRIM(v_obj_in.get_string('modalidad'))), 'V');
        END IF;
        IF v_obj_in.has('id_usuario_ejecutor') AND NOT v_obj_in.get('id_usuario_ejecutor').is_null THEN
            v_id_usuario_ejecutor := v_obj_in.get_number('id_usuario_ejecutor');
        END IF;
        IF v_obj_in.has('codigo_traza') AND NOT v_obj_in.get('codigo_traza').is_null THEN
            v_codigo_traza := v_obj_in.get_string('codigo_traza');
        END IF;
        IF v_codigo_traza IS NULL THEN
            v_codigo_traza := RAWTOHEX(SYS_GUID());
        END IF;

        -- Telemetría
        v_traza_activa := uti_manejo_trazas_pkg.f_debe_trazar(
            p_nombre_paquete => 'pkgln_directorio_profesionales',
            p_nombre_metodo  => 'f_consultar_capacidades_profesional',
            p_id_usuario     => v_id_usuario_ejecutor,
            p_id_config_out  => v_id_config_traza,
            p_nivel_out      => v_nivel_detalle_traza,
            p_grabar_pay_out => v_grabar_payloads_traza
        );

        IF v_traza_activa THEN
            uti_manejo_trazas_pkg.p_iniciar_traza(
                p_nombre_paquete   => 'pkgln_directorio_profesionales',
                p_nombre_metodo    => 'f_consultar_capacidades_profesional',
                p_id_config        => v_id_config_traza,
                p_id_usuario       => v_id_usuario_ejecutor,
                p_codigo_traza     => v_codigo_traza,
                p_ip_origen        => SYS_CONTEXT('USERENV', 'IP_ADDRESS'),
                p_json_entrada     => p_json_entrada,
                p_grabar_payload   => v_grabar_payloads_traza,
                p_id_ejecucion_out => v_id_traza_ejecucion
            );
        END IF;

        -- Duración de cita para Voluntario (1) y Obligatorio (2)
        v_obj_tiempo := JSON_OBJECT_T();
        v_obj_tiempo.put('id_usuario', v_id_usuario);
        v_obj_tiempo.put('id_tipo_aseguramiento', 1);
        v_obj_tiempo.put('modalidad', v_modalidad);
        v_duracion_vol := NVL(pkgca_tkr_tiempos_atencion.f_obtener_duracion_cita(v_obj_tiempo.to_clob()), 20);
        IF v_duracion_vol <= 0 THEN v_duracion_vol := 20; END IF;

        v_obj_tiempo := JSON_OBJECT_T();
        v_obj_tiempo.put('id_usuario', v_id_usuario);
        v_obj_tiempo.put('id_tipo_aseguramiento', 2);
        v_obj_tiempo.put('modalidad', v_modalidad);
        v_duracion_obl := NVL(pkgca_tkr_tiempos_atencion.f_obtener_duracion_cita(v_obj_tiempo.to_clob()), 20);
        IF v_duracion_obl <= 0 THEN v_duracion_obl := 20; END IF;

        v_trabaja_festivos := pkgca_tkr_usuarios.f_trabaja_festivos(v_id_usuario);

        -- Evaluar cada día del rango
        v_fecha_cur := v_fecha_inicio;
        WHILE v_fecha_cur <= v_fecha_fin LOOP
            v_bloqueado_ausencia := pkgca_tkr_ausencias_profesional.f_existe_ausencia(v_id_usuario, v_fecha_cur, v_fecha_cur);

            IF NOT v_bloqueado_ausencia THEN
                v_dia_semana := f_obtener_dia_semana(v_fecha_cur);
                v_es_domingo := (v_dia_semana = 'DO');
                v_es_festivo := pkgca_tkr_festivos.f_es_festivo(v_fecha_cur, 1);

                v_obj_franja_in := JSON_OBJECT_T();
                v_obj_franja_in.put('id_usuario', v_id_usuario);
                v_obj_franja_in.put('dia_semana', v_dia_semana);
                v_obj_franja_in.put('modalidad', v_modalidad);

                v_cur_franjas := pkgcn_directorio_profesionales.f_consultar_franjas_capacidad(
                    p_json_entrada => v_obj_franja_in.to_clob()
                );

                v_franjas_dia.DELETE;
                v_idx_f := 0;
                v_tiene_por_dia := FALSE;
                v_tiene_personalizado := FALSE;
                v_tiene_base := FALSE;

                LOOP
                    FETCH v_cur_franjas
                     INTO v_rec_id, v_rec_h_desde, v_rec_h_hasta, v_rec_conv, v_rec_nom_conv,
                          v_rec_aseg, v_rec_nom_aseg, v_rec_f_ini, v_rec_f_fin;
                    EXIT WHEN v_cur_franjas%NOTFOUND;

                    v_idx_f := v_idx_f + 1;
                    v_franjas_dia(v_idx_f).id                    := v_rec_id;
                    v_franjas_dia(v_idx_f).hora_desde            := v_rec_h_desde;
                    v_franjas_dia(v_idx_f).hora_hasta            := v_rec_h_hasta;
                    v_franjas_dia(v_idx_f).id_convenio           := v_rec_conv;
                    v_franjas_dia(v_idx_f).nombre_convenio       := v_rec_nom_conv;
                    v_franjas_dia(v_idx_f).id_tipo_aseguramiento := v_rec_aseg;
                    v_franjas_dia(v_idx_f).tipo_aseguramiento    := v_rec_nom_aseg;
                    v_franjas_dia(v_idx_f).fecha_inicial         := v_rec_f_ini;
                    v_franjas_dia(v_idx_f).fecha_final           := v_rec_f_fin;

                    IF TRUNC(v_rec_f_ini) = v_fecha_cur AND TRUNC(v_rec_f_fin) = v_fecha_cur THEN
                        v_franjas_dia(v_idx_f).tipo_vigencia := 'POR_DIA';
                        v_tiene_por_dia := TRUE;
                    ELSIF TRUNC(v_rec_f_ini) <= v_fecha_cur AND TRUNC(v_rec_f_fin) >= v_fecha_cur AND TRUNC(v_rec_f_ini) <> TRUNC(v_rec_f_fin) THEN
                        v_franjas_dia(v_idx_f).tipo_vigencia := 'PERSONALIZADO';
                        v_tiene_personalizado := TRUE;
                    ELSIF TRUNC(v_rec_f_ini) <= v_fecha_cur AND v_rec_f_fin IS NULL THEN
                        v_franjas_dia(v_idx_f).tipo_vigencia := 'BASE';
                        v_tiene_base := TRUE;
                    ELSE
                        v_franjas_dia(v_idx_f).tipo_vigencia := 'FUERA_RANGO';
                    END IF;
                END LOOP;
                CLOSE v_cur_franjas;

                -- Jerarquía: POR_DIA > PERSONALIZADO > BASE
                IF v_tiene_por_dia THEN
                    v_tipo_aplica := 'POR_DIA';
                ELSIF (v_es_domingo OR v_es_festivo) AND v_trabaja_festivos = 'N' THEN
                    v_tipo_aplica := 'NINGUNO';
                ELSIF v_tiene_personalizado THEN
                    v_tipo_aplica := 'PERSONALIZADO';
                ELSIF v_tiene_base THEN
                    v_tipo_aplica := 'BASE';
                ELSE
                    v_tipo_aplica := 'NINGUNO';
                END IF;

                IF v_tipo_aplica <> 'NINGUNO' THEN
                    v_dias_habiles := v_dias_habiles + 1;

                    FOR i IN 1 .. v_franjas_dia.COUNT LOOP
                        IF v_franjas_dia(i).tipo_vigencia = v_tipo_aplica THEN
                            v_min_turno := GREATEST(f_hora_a_minutos(v_franjas_dia(i).hora_hasta) - f_hora_a_minutos(v_franjas_dia(i).hora_desde), 0);

                            IF v_min_turno > 0 THEN
                                v_minutos_totales := v_minutos_totales + v_min_turno;
                                v_cap_todo_vol    := v_cap_todo_vol + TRUNC(v_min_turno / v_duracion_vol);
                                v_cap_todo_obl    := v_cap_todo_obl + TRUNC(v_min_turno / v_duracion_obl);

                                IF v_franjas_dia(i).id_tipo_aseguramiento = 2 THEN
                                    v_dur_turno      := v_duracion_obl;
                                    v_atenc_turno    := TRUNC(v_min_turno / v_duracion_obl);
                                    v_cap_franja_obl := v_cap_franja_obl + v_atenc_turno;
                                ELSE
                                    v_dur_turno      := v_duracion_vol;
                                    v_atenc_turno    := TRUNC(v_min_turno / v_duracion_vol);
                                    v_cap_franja_vol := v_cap_franja_vol + v_atenc_turno;
                                END IF;

                                -- Acumulación por convenio si está definido en la franja
                                IF v_franjas_dia(i).id_convenio IS NOT NULL THEN
                                    v_conv_idx := v_franjas_dia(i).id_convenio;
                                    IF NOT v_conv_caps.EXISTS(v_conv_idx) THEN
                                        v_conv_caps(v_conv_idx).id_convenio           := v_conv_idx;
                                        v_conv_caps(v_conv_idx).nombre_convenio       := NVL(v_franjas_dia(i).nombre_convenio, 'Convenio ' || v_conv_idx);
                                        v_conv_caps(v_conv_idx).id_tipo_aseguramiento := NVL(v_franjas_dia(i).id_tipo_aseguramiento, 1);
                                        v_conv_caps(v_conv_idx).tipo_aseguramiento    := NVL(v_franjas_dia(i).tipo_aseguramiento, 'Voluntario');
                                        v_conv_caps(v_conv_idx).duracion_minutos      := v_dur_turno;
                                        v_conv_caps(v_conv_idx).atenciones            := 0;
                                        v_conv_caps(v_conv_idx).minutos_totales       := 0;
                                    END IF;
                                    v_conv_caps(v_conv_idx).atenciones      := v_conv_caps(v_conv_idx).atenciones + v_atenc_turno;
                                    v_conv_caps(v_conv_idx).minutos_totales := v_conv_caps(v_conv_idx).minutos_totales + v_min_turno;
                                END IF;
                            END IF;
                        END IF;
                    END LOOP;
                END IF;
            END IF;

            v_fecha_cur := v_fecha_cur + 1;
        END LOOP;

        -- Construir arreglo de capacidades por tipo de aseguramiento
        v_arr_aseg := JSON_ARRAY_T();

        v_item_obj := JSON_OBJECT_T();
        v_item_obj.put('id_tipo_aseguramiento', 1);
        v_item_obj.put('tipo_aseguramiento', 'Voluntario');
        v_item_obj.put('duracion_minutos', v_duracion_vol);
        v_item_obj.put('atenciones_franja', v_cap_franja_vol);
        v_item_obj.put('atenciones_si_fuera_todo', v_cap_todo_vol);
        v_arr_aseg.append(v_item_obj);

        v_item_obj := JSON_OBJECT_T();
        v_item_obj.put('id_tipo_aseguramiento', 2);
        v_item_obj.put('tipo_aseguramiento', 'Obligatorio');
        v_item_obj.put('duracion_minutos', v_duracion_obl);
        v_item_obj.put('atenciones_franja', v_cap_franja_obl);
        v_item_obj.put('atenciones_si_fuera_todo', v_cap_todo_obl);
        v_arr_aseg.append(v_item_obj);

        -- Construir arreglo de capacidades por convenio definido en franjas
        v_arr_conv := JSON_ARRAY_T();
        v_conv_idx := v_conv_caps.FIRST;
        WHILE v_conv_idx IS NOT NULL LOOP
            v_item_obj := JSON_OBJECT_T();
            v_item_obj.put('id_convenio', v_conv_caps(v_conv_idx).id_convenio);
            v_item_obj.put('nombre_convenio', v_conv_caps(v_conv_idx).nombre_convenio);
            v_item_obj.put('id_tipo_aseguramiento', v_conv_caps(v_conv_idx).id_tipo_aseguramiento);
            v_item_obj.put('tipo_aseguramiento', v_conv_caps(v_conv_idx).tipo_aseguramiento);
            v_item_obj.put('duracion_minutos', v_conv_caps(v_conv_idx).duracion_minutos);
            v_item_obj.put('atenciones', v_conv_caps(v_conv_idx).atenciones);
            v_item_obj.put('minutos_totales', v_conv_caps(v_conv_idx).minutos_totales);
            v_arr_conv.append(v_item_obj);
            v_conv_idx := v_conv_caps.NEXT(v_conv_idx);
        END LOOP;

        v_res_obj := JSON_OBJECT_T();
        v_res_obj.put('codigo', 0);
        v_res_obj.put('mensaje', 'Capacidades del profesional calculadas exitosamente');
        v_res_obj.put('id_profesional', v_id_usuario);
        v_res_obj.put('fecha_inicio', TO_CHAR(v_fecha_inicio, 'YYYY-MM-DD'));
        v_res_obj.put('fecha_fin', TO_CHAR(v_fecha_fin, 'YYYY-MM-DD'));
        v_res_obj.put('modalidad', v_modalidad);
        v_res_obj.put('dias_habiles_evaluados', v_dias_habiles);
        v_res_obj.put('minutos_totales_disponibles', v_minutos_totales);
        v_res_obj.put('capacidad_por_tipo_aseguramiento', v_arr_aseg);
        v_res_obj.put('capacidad_por_convenio', v_arr_conv);
        v_json_salida := v_res_obj.to_clob();

        IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
            uti_manejo_trazas_pkg.p_finalizar_traza(
                p_id_ejecucion   => v_id_traza_ejecucion,
                p_fecha_inicio   => v_fecha_inicio_traza,
                p_json_salida    => v_json_salida,
                p_grabar_payload => v_grabar_payloads_traza
            );
        END IF;

        RETURN v_json_salida;
    EXCEPTION
        WHEN OTHERS THEN
            IF v_cur_franjas%ISOPEN THEN
                CLOSE v_cur_franjas;
            END IF;

            vro_error.tipo                := 'E';
            vro_error.nombre_programa     := 'PKGLN_DIRECTORIO_PROFESIONALES';
            vro_error.nombre_metodo       := 'f_consultar_capacidades_profesional';
            vro_error.parametros          := DBMS_LOB.SUBSTR(p_json_entrada, 4000, 1);
            vro_error.codigo_error        := TO_CHAR(SQLCODE);
            vro_error.texto_error         := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
            vro_error.mensaje_error       := SUBSTR(SQLERRM, 1, 4000);
            vro_error.fecha               := f_fecha_actual;
            vro_error.usuario             := NVL(TO_CHAR(v_id_usuario_ejecutor), USER);
            vro_error.id_usuario_creacion := v_id_usuario_ejecutor;
            uti_ge_excepciones_pkg.p_grabar_log(vro_error);

            IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
                uti_manejo_trazas_pkg.p_finalizar_traza_error(
                    p_id_ejecucion  => v_id_traza_ejecucion,
                    p_fecha_inicio  => v_fecha_inicio_traza,
                    p_codigo_error  => SQLCODE,
                    p_mensaje_error => SQLERRM
                );
            END IF;

            v_res_obj := JSON_OBJECT_T();
            v_res_obj.put('codigo', -20000);
            v_res_obj.put('error', -20000);
            v_res_obj.put('mensaje', 'Error al calcular capacidades del profesional: ' || vro_error.mensaje_error);
            RETURN v_res_obj.to_clob();
    END f_consultar_capacidades_profesional;

    -- 11. Calcular capacidades consolidadas de atención de una especialidad en un rango de fechas
    FUNCTION f_consultar_capacidades_especialidad (
        p_json_entrada IN CLOB
    ) RETURN CLOB IS
        v_obj_in                JSON_OBJECT_T;
        v_id_especialidad       NUMBER(12);
        v_nombre_especialidad   VARCHAR2(200);
        v_id_usuario_ejecutor   NUMBER(12);
        v_fecha_ini_str         VARCHAR2(30);
        v_fecha_fin_str         VARCHAR2(30);
        v_fecha_inicio          DATE;
        v_fecha_fin             DATE;
        v_modalidad             VARCHAR2(10) := 'V';
        v_codigo_traza          VARCHAR2(100);

        v_traza_activa          BOOLEAN := FALSE;
        v_id_config_traza       NUMBER(12) := NULL;
        v_id_traza_ejecucion    NUMBER(12) := NULL;
        v_nivel_detalle_traza   VARCHAR2(30) := 'COMPLETO';
        v_grabar_payloads_traza NUMBER(1) := 1;
        v_fecha_inicio_traza    TIMESTAMP := SYSTIMESTAMP;

        v_cur_profs             SYS_REFCURSOR;
        v_id_prof               NUMBER(12);
        v_nom_esp_cur           VARCHAR2(200);
        v_total_profesionales   NUMBER := 0;

        v_minutos_totales       NUMBER := 0;
        v_cap_franja_vol        NUMBER := 0;
        v_cap_todo_vol          NUMBER := 0;
        v_cap_franja_obl        NUMBER := 0;
        v_cap_todo_obl          NUMBER := 0;

        TYPE t_conv_cap_rec IS RECORD (
            id_convenio           NUMBER,
            nombre_convenio       VARCHAR2(200),
            id_tipo_aseguramiento NUMBER,
            tipo_aseguramiento    VARCHAR2(100),
            atenciones            NUMBER,
            minutos_totales       NUMBER
        );
        TYPE t_conv_cap_tab IS TABLE OF t_conv_cap_rec INDEX BY PLS_INTEGER;
        v_conv_caps             t_conv_cap_tab;
        v_conv_idx              PLS_INTEGER;

        v_obj_prof_in           JSON_OBJECT_T;
        v_json_prof_out         CLOB;
        v_obj_prof_out          JSON_OBJECT_T;
        v_arr_p_aseg            JSON_ARRAY_T;
        v_arr_p_conv            JSON_ARRAY_T;
        v_elem_obj              JSON_OBJECT_T;
        v_id_aseg_item          NUMBER;

        v_res_obj               JSON_OBJECT_T;
        v_arr_aseg              JSON_ARRAY_T;
        v_arr_conv              JSON_ARRAY_T;
        v_item_obj              JSON_OBJECT_T;
        v_json_salida           CLOB;
    BEGIN
        IF p_json_entrada IS NULL OR DBMS_LOB.GETLENGTH(p_json_entrada) = 0 THEN
            v_res_obj := JSON_OBJECT_T();
            v_res_obj.put('codigo', -20001);
            v_res_obj.put('error', -20001);
            v_res_obj.put('mensaje', 'El payload JSON de entrada es obligatorio');
            RETURN v_res_obj.to_clob();
        END IF;

        v_obj_in := JSON_OBJECT_T.parse(p_json_entrada);

        IF v_obj_in.has('id_especialidad') AND NOT v_obj_in.get('id_especialidad').is_null THEN
            v_id_especialidad := v_obj_in.get_number('id_especialidad');
        END IF;

        IF v_id_especialidad IS NULL THEN
            v_res_obj := JSON_OBJECT_T();
            v_res_obj.put('codigo', -20002);
            v_res_obj.put('error', -20002);
            v_res_obj.put('mensaje', 'El campo id_especialidad es obligatorio');
            RETURN v_res_obj.to_clob();
        END IF;

        IF v_obj_in.has('fecha_inicio') AND NOT v_obj_in.get('fecha_inicio').is_null THEN
            v_fecha_ini_str := TRIM(v_obj_in.get_string('fecha_inicio'));
        END IF;
        IF v_obj_in.has('fecha_fin') AND NOT v_obj_in.get('fecha_fin').is_null THEN
            v_fecha_fin_str := TRIM(v_obj_in.get_string('fecha_fin'));
        END IF;

        IF v_fecha_ini_str IS NULL THEN
            v_res_obj := JSON_OBJECT_T();
            v_res_obj.put('codigo', -20003);
            v_res_obj.put('error', -20003);
            v_res_obj.put('mensaje', 'El campo fecha_inicio (YYYY-MM-DD) es obligatorio');
            RETURN v_res_obj.to_clob();
        END IF;

        BEGIN
            v_fecha_inicio := TRUNC(TO_DATE(SUBSTR(v_fecha_ini_str, 1, 10), 'YYYY-MM-DD'));
        EXCEPTION
            WHEN OTHERS THEN
                v_res_obj := JSON_OBJECT_T();
                v_res_obj.put('codigo', -20004);
                v_res_obj.put('error', -20004);
                v_res_obj.put('mensaje', 'Formato inválido en fecha_inicio. Use YYYY-MM-DD');
                RETURN v_res_obj.to_clob();
        END;

        IF v_fecha_fin_str IS NOT NULL THEN
            BEGIN
                v_fecha_fin := TRUNC(TO_DATE(SUBSTR(v_fecha_fin_str, 1, 10), 'YYYY-MM-DD'));
            EXCEPTION
                WHEN OTHERS THEN
                    v_res_obj := JSON_OBJECT_T();
                    v_res_obj.put('codigo', -20004);
                    v_res_obj.put('error', -20004);
                    v_res_obj.put('mensaje', 'Formato inválido en fecha_fin. Use YYYY-MM-DD');
                    RETURN v_res_obj.to_clob();
            END;
        ELSE
            v_fecha_fin := v_fecha_inicio;
        END IF;

        IF v_fecha_fin < v_fecha_inicio THEN
            v_fecha_fin := v_fecha_inicio;
        END IF;
        IF (v_fecha_fin - v_fecha_inicio) > 365 THEN
            v_fecha_fin := v_fecha_inicio + 365;
        END IF;

        IF v_obj_in.has('modalidad') AND NOT v_obj_in.get('modalidad').is_null THEN
            v_modalidad := NVL(UPPER(TRIM(v_obj_in.get_string('modalidad'))), 'V');
        END IF;
        IF v_obj_in.has('id_usuario_ejecutor') AND NOT v_obj_in.get('id_usuario_ejecutor').is_null THEN
            v_id_usuario_ejecutor := v_obj_in.get_number('id_usuario_ejecutor');
        END IF;
        IF v_obj_in.has('codigo_traza') AND NOT v_obj_in.get('codigo_traza').is_null THEN
            v_codigo_traza := v_obj_in.get_string('codigo_traza');
        END IF;
        IF v_codigo_traza IS NULL THEN
            v_codigo_traza := RAWTOHEX(SYS_GUID());
        END IF;

        -- Telemetría
        v_traza_activa := uti_manejo_trazas_pkg.f_debe_trazar(
            p_nombre_paquete => 'pkgln_directorio_profesionales',
            p_nombre_metodo  => 'f_consultar_capacidades_especialidad',
            p_id_usuario     => v_id_usuario_ejecutor,
            p_id_config_out  => v_id_config_traza,
            p_nivel_out      => v_nivel_detalle_traza,
            p_grabar_pay_out => v_grabar_payloads_traza
        );

        IF v_traza_activa THEN
            uti_manejo_trazas_pkg.p_iniciar_traza(
                p_nombre_paquete   => 'pkgln_directorio_profesionales',
                p_nombre_metodo    => 'f_consultar_capacidades_especialidad',
                p_id_config        => v_id_config_traza,
                p_id_usuario       => v_id_usuario_ejecutor,
                p_codigo_traza     => v_codigo_traza,
                p_ip_origen        => SYS_CONTEXT('USERENV', 'IP_ADDRESS'),
                p_json_entrada     => p_json_entrada,
                p_grabar_payload   => v_grabar_payloads_traza,
                p_id_ejecucion_out => v_id_traza_ejecucion
            );
        END IF;

        -- Consultar profesionales activos de la especialidad
        v_cur_profs := pkgcn_directorio_profesionales.f_consultar_prof_x_especialidad(
            p_json_entrada => p_json_entrada
        );

        LOOP
            FETCH v_cur_profs INTO v_id_prof, v_nom_esp_cur;
            EXIT WHEN v_cur_profs%NOTFOUND;

            IF v_nombre_especialidad IS NULL THEN
                v_nombre_especialidad := v_nom_esp_cur;
            END IF;
            v_total_profesionales := v_total_profesionales + 1;

            v_obj_prof_in := JSON_OBJECT_T();
            v_obj_prof_in.put('id_profesional', v_id_prof);
            v_obj_prof_in.put('fecha_inicio', TO_CHAR(v_fecha_inicio, 'YYYY-MM-DD'));
            v_obj_prof_in.put('fecha_fin', TO_CHAR(v_fecha_fin, 'YYYY-MM-DD'));
            v_obj_prof_in.put('modalidad', v_modalidad);

            v_json_prof_out := f_consultar_capacidades_profesional(v_obj_prof_in.to_clob());

            IF v_json_prof_out IS NOT NULL THEN
                v_obj_prof_out := JSON_OBJECT_T.parse(v_json_prof_out);
                IF v_obj_prof_out.has('codigo') AND v_obj_prof_out.get_number('codigo') = 0 THEN
                    v_minutos_totales := v_minutos_totales + NVL(v_obj_prof_out.get_number('minutos_totales_disponibles'), 0);

                    IF v_obj_prof_out.has('capacidad_por_tipo_aseguramiento') THEN
                        v_arr_p_aseg := v_obj_prof_out.get_array('capacidad_por_tipo_aseguramiento');
                        FOR i IN 0 .. v_arr_p_aseg.get_size - 1 LOOP
                            v_elem_obj := JSON_OBJECT_T(v_arr_p_aseg.get(i));
                            v_id_aseg_item := v_elem_obj.get_number('id_tipo_aseguramiento');
                            IF v_id_aseg_item = 1 THEN
                                v_cap_franja_vol := v_cap_franja_vol + NVL(v_elem_obj.get_number('atenciones_franja'), 0);
                                v_cap_todo_vol   := v_cap_todo_vol   + NVL(v_elem_obj.get_number('atenciones_si_fuera_todo'), 0);
                            ELSIF v_id_aseg_item = 2 THEN
                                v_cap_franja_obl := v_cap_franja_obl + NVL(v_elem_obj.get_number('atenciones_franja'), 0);
                                v_cap_todo_obl   := v_cap_todo_obl   + NVL(v_elem_obj.get_number('atenciones_si_fuera_todo'), 0);
                            END IF;
                        END LOOP;
                    END IF;

                    IF v_obj_prof_out.has('capacidad_por_convenio') THEN
                        v_arr_p_conv := v_obj_prof_out.get_array('capacidad_por_convenio');
                        FOR i IN 0 .. v_arr_p_conv.get_size - 1 LOOP
                            v_elem_obj := JSON_OBJECT_T(v_arr_p_conv.get(i));
                            v_conv_idx := v_elem_obj.get_number('id_convenio');
                            IF v_conv_idx IS NOT NULL THEN
                                IF NOT v_conv_caps.EXISTS(v_conv_idx) THEN
                                    v_conv_caps(v_conv_idx).id_convenio           := v_conv_idx;
                                    v_conv_caps(v_conv_idx).nombre_convenio       := v_elem_obj.get_string('nombre_convenio');
                                    v_conv_caps(v_conv_idx).id_tipo_aseguramiento := v_elem_obj.get_number('id_tipo_aseguramiento');
                                    v_conv_caps(v_conv_idx).tipo_aseguramiento    := v_elem_obj.get_string('tipo_aseguramiento');
                                    v_conv_caps(v_conv_idx).atenciones            := 0;
                                    v_conv_caps(v_conv_idx).minutos_totales       := 0;
                                END IF;
                                v_conv_caps(v_conv_idx).atenciones      := v_conv_caps(v_conv_idx).atenciones + NVL(v_elem_obj.get_number('atenciones'), 0);
                                v_conv_caps(v_conv_idx).minutos_totales := v_conv_caps(v_conv_idx).minutos_totales + NVL(v_elem_obj.get_number('minutos_totales'), 0);
                            END IF;
                        END LOOP;
                    END IF;
                END IF;
            END IF;
        END LOOP;
        CLOSE v_cur_profs;

        v_arr_aseg := JSON_ARRAY_T();

        v_item_obj := JSON_OBJECT_T();
        v_item_obj.put('id_tipo_aseguramiento', 1);
        v_item_obj.put('tipo_aseguramiento', 'Voluntario');
        v_item_obj.put('atenciones_franja', v_cap_franja_vol);
        v_item_obj.put('atenciones_si_fuera_todo', v_cap_todo_vol);
        v_arr_aseg.append(v_item_obj);

        v_item_obj := JSON_OBJECT_T();
        v_item_obj.put('id_tipo_aseguramiento', 2);
        v_item_obj.put('tipo_aseguramiento', 'Obligatorio');
        v_item_obj.put('atenciones_franja', v_cap_franja_obl);
        v_item_obj.put('atenciones_si_fuera_todo', v_cap_todo_obl);
        v_arr_aseg.append(v_item_obj);

        v_arr_conv := JSON_ARRAY_T();
        v_conv_idx := v_conv_caps.FIRST;
        WHILE v_conv_idx IS NOT NULL LOOP
            v_item_obj := JSON_OBJECT_T();
            v_item_obj.put('id_convenio', v_conv_caps(v_conv_idx).id_convenio);
            v_item_obj.put('nombre_convenio', v_conv_caps(v_conv_idx).nombre_convenio);
            v_item_obj.put('id_tipo_aseguramiento', v_conv_caps(v_conv_idx).id_tipo_aseguramiento);
            v_item_obj.put('tipo_aseguramiento', v_conv_caps(v_conv_idx).tipo_aseguramiento);
            v_item_obj.put('atenciones', v_conv_caps(v_conv_idx).atenciones);
            v_item_obj.put('minutos_totales', v_conv_caps(v_conv_idx).minutos_totales);
            v_arr_conv.append(v_item_obj);
            v_conv_idx := v_conv_caps.NEXT(v_conv_idx);
        END LOOP;

        v_res_obj := JSON_OBJECT_T();
        v_res_obj.put('codigo', 0);
        v_res_obj.put('mensaje', 'Capacidades de la especialidad calculadas exitosamente');
        v_res_obj.put('id_especialidad', v_id_especialidad);
        v_res_obj.put('nombre_especialidad', v_nombre_especialidad);
        v_res_obj.put('total_profesionales', v_total_profesionales);
        v_res_obj.put('fecha_inicio', TO_CHAR(v_fecha_inicio, 'YYYY-MM-DD'));
        v_res_obj.put('fecha_fin', TO_CHAR(v_fecha_fin, 'YYYY-MM-DD'));
        v_res_obj.put('modalidad', v_modalidad);
        v_res_obj.put('minutos_totales_disponibles', v_minutos_totales);
        v_res_obj.put('capacidad_por_tipo_aseguramiento', v_arr_aseg);
        v_res_obj.put('capacidad_por_convenio', v_arr_conv);
        v_json_salida := v_res_obj.to_clob();

        IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
            uti_manejo_trazas_pkg.p_finalizar_traza(
                p_id_ejecucion   => v_id_traza_ejecucion,
                p_fecha_inicio   => v_fecha_inicio_traza,
                p_json_salida    => v_json_salida,
                p_grabar_payload => v_grabar_payloads_traza
            );
        END IF;

        RETURN v_json_salida;
    EXCEPTION
        WHEN OTHERS THEN
            IF v_cur_profs%ISOPEN THEN
                CLOSE v_cur_profs;
            END IF;

            vro_error.tipo                := 'E';
            vro_error.nombre_programa     := 'PKGLN_DIRECTORIO_PROFESIONALES';
            vro_error.nombre_metodo       := 'f_consultar_capacidades_especialidad';
            vro_error.parametros          := DBMS_LOB.SUBSTR(p_json_entrada, 4000, 1);
            vro_error.codigo_error        := TO_CHAR(SQLCODE);
            vro_error.texto_error         := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
            vro_error.mensaje_error       := SUBSTR(SQLERRM, 1, 4000);
            vro_error.fecha               := f_fecha_actual;
            vro_error.usuario             := NVL(TO_CHAR(v_id_usuario_ejecutor), USER);
            vro_error.id_usuario_creacion := v_id_usuario_ejecutor;
            uti_ge_excepciones_pkg.p_grabar_log(vro_error);

            IF v_traza_activa AND v_id_traza_ejecucion IS NOT NULL THEN
                uti_manejo_trazas_pkg.p_finalizar_traza_error(
                    p_id_ejecucion  => v_id_traza_ejecucion,
                    p_fecha_inicio  => v_fecha_inicio_traza,
                    p_codigo_error  => SQLCODE,
                    p_mensaje_error => SQLERRM
                );
            END IF;

            v_res_obj := JSON_OBJECT_T();
            v_res_obj.put('codigo', -20000);
            v_res_obj.put('error', -20000);
            v_res_obj.put('mensaje', 'Error al calcular capacidades de la especialidad: ' || vro_error.mensaje_error);
            RETURN v_res_obj.to_clob();
    END f_consultar_capacidades_especialidad;

    -- 12. Consultar los rangos horarios (hora_desde, hora_hasta) de tkr_horarios_profesional aplicables a un día
    PROCEDURE p_consultar_rangos_horario_dia (
        p_json_entrada IN  CLOB,
        p_json_salida  OUT CLOB
    ) IS
        v_id_profesional      NUMBER;
        v_fecha_str           VARCHAR2(20);
        v_fecha               DATE;
        v_dia_semana          VARCHAR2(10);
        v_es_domingo          BOOLEAN := FALSE;
        v_es_festivo          BOOLEAN := FALSE;
        v_trabaja_festivos    VARCHAR2(1) := 'N';
        v_bloqueado_ausencia  BOOLEAN := FALSE;
        v_tipo_horario_aplica VARCHAR2(30) := 'NINGUNO';

        TYPE t_rango_rec IS RECORD (
            id                    NUMBER,
            hora_desde            VARCHAR2(10),
            hora_hasta            VARCHAR2(10),
            fecha_inicial         DATE,
            fecha_final           DATE,
            id_tipo_aseguramiento NUMBER,
            tipo_vigencia         VARCHAR2(30)
        );
        TYPE t_rangos_tab IS TABLE OF t_rango_rec INDEX BY PLS_INTEGER;
        v_rangos_all          t_rangos_tab;
        v_cur                 SYS_REFCURSOR;
        v_idx                 PLS_INTEGER := 0;
        v_id_h                NUMBER;
        v_h_desde             VARCHAR2(10);
        v_h_hasta             VARCHAR2(10);
        v_f_ini               DATE;
        v_f_fin               DATE;
        v_id_aseg             NUMBER;

        v_tiene_por_dia       BOOLEAN := FALSE;
        v_tiene_personalizado BOOLEAN := FALSE;
        v_tiene_base          BOOLEAN := FALSE;

        v_res_obj             JSON_OBJECT_T := JSON_OBJECT_T();
        v_rangos_arr          JSON_ARRAY_T  := JSON_ARRAY_T();
        v_item_obj            JSON_OBJECT_T;
    BEGIN
        IF p_json_entrada IS NULL OR DBMS_LOB.GETLENGTH(p_json_entrada) = 0 THEN
            v_res_obj.put('codigo', -20001);
            v_res_obj.put('error', -20001);
            v_res_obj.put('mensaje', 'El payload de entrada es obligatorio');
            p_json_salida := v_res_obj.to_clob();
            RETURN;
        END IF;

        v_id_profesional := TO_NUMBER(COALESCE(
            JSON_VALUE(p_json_entrada, '$.id_profesional'),
            JSON_VALUE(p_json_entrada, '$.id_usuario')
        ));
        v_fecha_str := TRIM(JSON_VALUE(p_json_entrada, '$.fecha'));

        IF v_id_profesional IS NULL THEN
            v_res_obj.put('codigo', -20002);
            v_res_obj.put('error', -20002);
            v_res_obj.put('mensaje', 'El campo id_profesional es obligatorio');
            p_json_salida := v_res_obj.to_clob();
            RETURN;
        END IF;

        IF v_fecha_str IS NOT NULL THEN
            BEGIN
                v_fecha := TRUNC(TO_DATE(SUBSTR(v_fecha_str, 1, 10), 'YYYY-MM-DD'));
            EXCEPTION
                WHEN OTHERS THEN
                    v_res_obj.put('codigo', -20003);
                    v_res_obj.put('error', -20003);
                    v_res_obj.put('mensaje', 'Formato de fecha inválido. Use YYYY-MM-DD');
                    p_json_salida := v_res_obj.to_clob();
                    RETURN;
            END;
        ELSE
            v_fecha := TRUNC(f_fecha_actual);
        END IF;

        v_dia_semana         := f_obtener_dia_semana(v_fecha);
        v_es_domingo         := (v_dia_semana = 'DO');
        v_es_festivo         := pkgca_tkr_festivos.f_es_festivo(v_fecha, 1);
        v_trabaja_festivos   := NVL(pkgca_tkr_usuarios.f_trabaja_festivos(v_id_profesional), 'N');
        v_bloqueado_ausencia := pkgca_tkr_ausencias_profesional.f_existe_ausencia(v_id_profesional, v_fecha, v_fecha);

        IF v_bloqueado_ausencia THEN
            v_res_obj.put('codigo', 0);
            v_res_obj.put('mensaje', 'Día no disponible por ausencia programada del profesional');
            v_res_obj.put('id_profesional', v_id_profesional);
            v_res_obj.put('fecha', TO_CHAR(v_fecha, 'YYYY-MM-DD'));
            v_res_obj.put('dia_semana', v_dia_semana);
            v_res_obj.put('tipo_horario_aplica', 'NINGUNO');
            v_res_obj.put('motivo_bloqueo', 'AUSENCIA_PROGRAMADA');
            v_res_obj.put('rangos', v_rangos_arr);
            p_json_salida := v_res_obj.to_clob();
            RETURN;
        END IF;

        v_cur := pkgca_tkr_horarios_profesional.f_consultar_vigentes_dia(
            p_id_usuario => v_id_profesional,
            p_fecha      => v_fecha,
            p_dia_semana => v_dia_semana
        );

        LOOP
            FETCH v_cur INTO v_id_h, v_h_desde, v_h_hasta, v_f_ini, v_f_fin, v_id_aseg;
            EXIT WHEN v_cur%NOTFOUND;

            v_idx := v_idx + 1;
            v_rangos_all(v_idx).id                    := v_id_h;
            v_rangos_all(v_idx).hora_desde            := v_h_desde;
            v_rangos_all(v_idx).hora_hasta            := v_h_hasta;
            v_rangos_all(v_idx).fecha_inicial         := TRUNC(v_f_ini);
            v_rangos_all(v_idx).fecha_final           := TRUNC(v_f_fin);
            v_rangos_all(v_idx).id_tipo_aseguramiento := v_id_aseg;

            IF TRUNC(v_f_ini) = v_fecha AND TRUNC(v_f_fin) = v_fecha THEN
                v_rangos_all(v_idx).tipo_vigencia := 'POR_DIA';
                v_tiene_por_dia := TRUE;
            ELSIF TRUNC(v_f_ini) <= v_fecha AND TRUNC(v_f_fin) >= v_fecha AND TRUNC(v_f_ini) <> TRUNC(v_f_fin) THEN
                v_rangos_all(v_idx).tipo_vigencia := 'PERSONALIZADO';
                v_tiene_personalizado := TRUE;
            ELSIF TRUNC(v_f_ini) <= v_fecha AND v_f_fin IS NULL THEN
                v_rangos_all(v_idx).tipo_vigencia := 'BASE';
                v_tiene_base := TRUE;
            ELSE
                v_rangos_all(v_idx).tipo_vigencia := 'FUERA_RANGO';
            END IF;
        END LOOP;
        CLOSE v_cur;

        -- Jerarquía de vigencias: POR_DIA > PERSONALIZADO > BASE
        IF v_tiene_por_dia THEN
            v_tipo_horario_aplica := 'POR_DIA';
        ELSIF (v_es_domingo OR v_es_festivo) AND v_trabaja_festivos = 'N' THEN
            v_res_obj.put('codigo', 0);
            v_res_obj.put('mensaje', 'Profesional no labora domingos ni festivos');
            v_res_obj.put('id_profesional', v_id_profesional);
            v_res_obj.put('fecha', TO_CHAR(v_fecha, 'YYYY-MM-DD'));
            v_res_obj.put('dia_semana', v_dia_semana);
            v_res_obj.put('tipo_horario_aplica', 'NINGUNO');
            v_res_obj.put('motivo_bloqueo', 'FESTIVO_NO_LABORAL');
            v_res_obj.put('rangos', v_rangos_arr);
            p_json_salida := v_res_obj.to_clob();
            RETURN;
        ELSIF v_tiene_personalizado THEN
            v_tipo_horario_aplica := 'PERSONALIZADO';
        ELSIF v_tiene_base THEN
            v_tipo_horario_aplica := 'BASE';
        ELSE
            v_tipo_horario_aplica := 'NINGUNO';
        END IF;

        IF v_tipo_horario_aplica <> 'NINGUNO' THEN
            FOR i IN 1 .. v_rangos_all.COUNT LOOP
                IF v_rangos_all(i).tipo_vigencia = v_tipo_horario_aplica THEN
                    v_item_obj := JSON_OBJECT_T();
                    v_item_obj.put('id', v_rangos_all(i).id);
                    v_item_obj.put('hora_desde', v_rangos_all(i).hora_desde);
                    v_item_obj.put('hora_hasta', v_rangos_all(i).hora_hasta);
                    v_item_obj.put('fecha_inicial', TO_CHAR(v_rangos_all(i).fecha_inicial, 'YYYY-MM-DD'));
                    IF v_rangos_all(i).fecha_final IS NOT NULL THEN
                        v_item_obj.put('fecha_final', TO_CHAR(v_rangos_all(i).fecha_final, 'YYYY-MM-DD'));
                    ELSE
                        v_item_obj.put_null('fecha_final');
                    END IF;
                    IF v_rangos_all(i).id_tipo_aseguramiento IS NOT NULL THEN
                        v_item_obj.put('id_tipo_aseguramiento', v_rangos_all(i).id_tipo_aseguramiento);
                    ELSE
                        v_item_obj.put_null('id_tipo_aseguramiento');
                    END IF;
                    v_rangos_arr.append(v_item_obj);
                END IF;
            END LOOP;
        END IF;

        v_res_obj.put('codigo', 0);
        v_res_obj.put('mensaje', 'Rangos de horario consultados exitosamente');
        v_res_obj.put('id_profesional', v_id_profesional);
        v_res_obj.put('fecha', TO_CHAR(v_fecha, 'YYYY-MM-DD'));
        v_res_obj.put('dia_semana', v_dia_semana);
        v_res_obj.put('tipo_horario_aplica', v_tipo_horario_aplica);
        v_res_obj.put('rangos', v_rangos_arr);
        p_json_salida := v_res_obj.to_clob();
    EXCEPTION
        WHEN OTHERS THEN
            IF v_cur%ISOPEN THEN
                CLOSE v_cur;
            END IF;

            vro_error.tipo                := 'E';
            vro_error.nombre_programa     := 'PKGLN_DIRECTORIO_PROFESIONALES';
            vro_error.nombre_metodo       := 'p_consultar_rangos_horario_dia';
            vro_error.parametros          := DBMS_LOB.SUBSTR(p_json_entrada, 4000, 1);
            vro_error.codigo_error        := TO_CHAR(SQLCODE);
            vro_error.texto_error         := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
            vro_error.mensaje_error       := SUBSTR(SQLERRM, 1, 4000);
            vro_error.fecha               := f_fecha_actual;
            vro_error.usuario             := USER;
            uti_ge_excepciones_pkg.p_grabar_log(vro_error);

            v_res_obj := JSON_OBJECT_T();
            v_res_obj.put('codigo', -20000);
            v_res_obj.put('error', -20000);
            v_res_obj.put('mensaje', 'Error al consultar rangos de horario: ' || vro_error.mensaje_error);
            p_json_salida := v_res_obj.to_clob();
    END p_consultar_rangos_horario_dia;

END pkgln_directorio_profesionales;
/
