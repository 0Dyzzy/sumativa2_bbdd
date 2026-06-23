VAR b_fecha  VARCHAR2(6)
VAR b_limite NUMBER
 
-- periodo de trabajo s
-- no se utiliza una función para la fecha ya que se especifica 
-- que la fecha de trabajo será junio del 2021
EXEC :b_fecha  := '062021'
-- limite mensual
EXEC :b_limite := 250000

DECLARE

  -- ===================================================
  -- VARRAY: porcentajes de asignación de movilización
  -- extra según comuna de residencia del profesional
  -- Índice 1 -> Santiago  (2%)
  -- Índice 2 -> Ñuñoa     (4%)
  -- Índice 3 -> La Reina  (5%)
  -- Índice 4 -> La Florida (7%)
  -- Índice 5 -> Macul     (9%)
  -- ===================================================
  TYPE tp_varray_porc_movil IS VARRAY(5) OF NUMBER(4,2);
  varray_porc_movil tp_varray_porc_movil;

  -- almacena todos los valores calculados de un profesional antes de
  -- insertarlos en DETALLE_ASIGNACION_MES
  TYPE tp_reg_detalle IS RECORD (
    mes_proceso              detalle_asignacion_mes.mes_proceso%TYPE,
    anno_proceso             detalle_asignacion_mes.anno_proceso%TYPE,
    run_profesional          detalle_asignacion_mes.run_profesional%TYPE,
    nombre_profesional       detalle_asignacion_mes.nombre_profesional%TYPE,
    profesion                detalle_asignacion_mes.profesion%TYPE,
    nro_asesorias            detalle_asignacion_mes.nro_asesorias%TYPE,
    monto_honorarios         detalle_asignacion_mes.monto_honorarios%TYPE,
    monto_movil_extra        detalle_asignacion_mes.monto_movil_extra%TYPE,
    monto_asig_tipocont      detalle_asignacion_mes.monto_asig_tipocont%TYPE,
    monto_asig_profesion     detalle_asignacion_mes.monto_asig_profesion%TYPE,
    monto_total_asignaciones detalle_asignacion_mes.monto_total_asignaciones%TYPE
  );
  reg_detalle tp_reg_detalle;

  -- obtiene los datos básicos de cada profesional que tenga asesorias con 
  -- inicio_asesoria en el mes/año del proceso
  CURSOR cur_profesionales IS
    SELECT p.numrun_prof,
           p.dvrun_prof,
           p.appaterno,
           p.apmaterno,
           p.nombre,
           p.sueldo,
           p.cod_tpcontrato,
           p.cod_profesion,
           pr.nombre_profesion,
           p.cod_comuna
    FROM   profesional   p
    JOIN   profesion     pr ON pr.cod_profesion = p.cod_profesion
    WHERE  EXISTS (
             SELECT 1
             FROM   asesoria a
             WHERE  a.numrun_prof = p.numrun_prof
             AND    TO_CHAR(a.inicio_asesoria, 'MMYYYY') = :b_fecha
           )
    ORDER BY pr.nombre_profesion ASC,
             p.appaterno         ASC,
             p.nombre            ASC;

  -- Período descompuesto
  v_mes_proceso        NUMBER(2);
  v_anno_proceso       NUMBER(4);

  -- Resultados de SELECTs separados dentro del loop
  v_nro_asesorias      NUMBER(3);
  v_monto_honorarios   NUMBER(8);
  v_incentivo_tc       NUMBER(4,2);   -- % incentivo tipo contrato
  v_porc_profesion     NUMBER(5,2);   -- % asignación profesión

  -- Montos calculados en PL/SQL
  v_monto_movil_extra      NUMBER(8);
  v_monto_asig_tipocont    NUMBER(8);
  v_monto_asig_profesion   NUMBER(8);
  v_monto_total_asig       NUMBER(8);

  -- Variables para manejo de errores
  -- v_error_id: se obtiene via EXECUTE IMMEDIATE porque la secuencia
  -- SQ_ERRORES se crea en runtime; el SQL estático no puede referenciarla
  -- v_mensaje_oracle: SQLERRM no puede usarse dentro de un VALUES de SQL,
  -- debe asignarse a variable PL/SQL primero
  v_error_id               NUMBER;
  v_mensaje_oracle         VARCHAR2(300);
  v_mensaje_usr            VARCHAR2(300);

  -- crea excepción que será lanzada cuando el total de asignaciones
  -- supera el límite mensual establecido
  ex_limite_excedido EXCEPTION;

BEGIN

  -- inicializa el vararray
  varray_porc_movil := tp_varray_porc_movil(2, 4, 5, 7, 9);

  -- descompone el periodo de ejecución en mes y año
  v_mes_proceso  := TO_NUMBER(SUBSTR(:b_fecha, 1, 2));
  v_anno_proceso := TO_NUMBER(SUBSTR(:b_fecha, 3, 4));

  -- trunca las tablas con execute inmediate
  EXECUTE IMMEDIATE 'TRUNCATE TABLE DETALLE_ASIGNACION_MES';
  EXECUTE IMMEDIATE 'TRUNCATE TABLE RESUMEN_MES_PROFESION';
  EXECUTE IMMEDIATE 'TRUNCATE TABLE ERRORES_PROCESO';

  -- elimina y recrea la seq de errores para que siempre inicie con 1
  BEGIN
    EXECUTE IMMEDIATE 'DROP SEQUENCE SQ_ERRORES';
  EXCEPTION
    WHEN OTHERS THEN NULL;
  END;
  EXECUTE IMMEDIATE 'CREATE SEQUENCE SQ_ERRORES START WITH 1 INCREMENT BY 1';

  -- recocre todos los profesionales que tienen asesorias en el periodo
  FOR reg_prof IN cur_profesionales LOOP

    SELECT COUNT(a.numrun_prof),
           NVL(SUM(a.honorario), 0)
    INTO   v_nro_asesorias,
           v_monto_honorarios
    FROM   asesoria a
    WHERE  a.numrun_prof = reg_prof.numrun_prof
    AND    TO_CHAR(a.inicio_asesoria, 'MMYYYY') = :b_fecha;

    v_monto_movil_extra := 0;   -- valor por defecto (otras comunas)

    -- Comparación por cod_comuna (NUMBER)
    -- 82=Santiago | 83=Ñuñoa | 85=La Reina | 86=La Florida | 89=Macul
    IF    reg_prof.cod_comuna = 82 AND v_monto_honorarios < 350000 THEN
      -- 2% para Santiago con honorarios < $350.000
      v_monto_movil_extra := ROUND(v_monto_honorarios * varray_porc_movil(1) / 100);

    ELSIF reg_prof.cod_comuna = 83 THEN
      -- 4% para Ñuñoa sin condición de monto
      v_monto_movil_extra := ROUND(v_monto_honorarios * varray_porc_movil(2) / 100);

    ELSIF reg_prof.cod_comuna = 85 AND v_monto_honorarios < 400000 THEN
      -- 5% para La Reina con honorarios < $400.000
      v_monto_movil_extra := ROUND(v_monto_honorarios * varray_porc_movil(3) / 100);

    ELSIF reg_prof.cod_comuna = 86 AND v_monto_honorarios < 800000 THEN
      -- 7% para La Florida con honorarios < $800.000
      v_monto_movil_extra := ROUND(v_monto_honorarios * varray_porc_movil(4) / 100);

    ELSIF reg_prof.cod_comuna = 89 AND v_monto_honorarios < 680000 THEN
      -- 9% para Macul con honorarios < $680.000
      v_monto_movil_extra := ROUND(v_monto_honorarios * varray_porc_movil(5) / 100);
    END IF;

    -- utiliza un bloque anidado para el calculo del porcentaje de incentivo
    -- segun el tipo de contrato que tiene el profesional
    BEGIN
      SELECT tc.incentivo
      INTO   v_incentivo_tc
      FROM   tipo_contrato tc
      WHERE  tc.cod_tpcontrato = reg_prof.cod_tpcontrato;
    EXCEPTION
      WHEN OTHERS THEN
        -- Sin tipo de contrato o no encontrado → incentivo 0
        v_mensaje_oracle := SQLERRM;
        v_mensaje_usr    := 'Error al obtener incentivo tipo contrato para profesional RUN: '
                          || reg_prof.numrun_prof || '-' || reg_prof.dvrun_prof;
        EXECUTE IMMEDIATE 'SELECT SQ_ERRORES.NEXTVAL FROM DUAL' INTO v_error_id;
        INSERT INTO errores_proceso (error_id, mensaje_error_oracle, mensaje_error_usr)
        VALUES (v_error_id, v_mensaje_oracle, v_mensaje_usr);
        v_incentivo_tc := 0;
    END;

    v_monto_asig_tipocont := ROUND(v_monto_honorarios * v_incentivo_tc / 100);

    -- obtiene el porcentaje de asignación por profesión
    BEGIN

      -- porcentaje de asignación asociado a la profesión (se aplica sobre sueldo)
      SELECT pp.asignacion
      INTO   v_porc_profesion
      FROM   porcentaje_profesion pp
      WHERE  pp.cod_profesion = reg_prof.cod_profesion;

      -- % sobre sueldo del profesional
      v_monto_asig_profesion := ROUND(reg_prof.sueldo * v_porc_profesion / 100);

    -- utiliza WITH OTHERS para capturar cualquier error de Oracle
    EXCEPTION
      WHEN OTHERS THEN
        -- guarda el mensaje de error en variable antes de insertar
        v_mensaje_oracle := SQLERRM;
        v_mensaje_usr    := 'Error al obtener porcentaje de profesión para profesional RUN: '
                          || reg_prof.numrun_prof || '-' || reg_prof.dvrun_prof;
        -- Obtener NEXTVAL via EXECUTE IMMEDIATE porque la secuencia
        -- fue creada en runtime y el SQL estático no la reconoce
        EXECUTE IMMEDIATE 'SELECT SQ_ERRORES.NEXTVAL FROM DUAL' INTO v_error_id;
        INSERT INTO errores_proceso (error_id, mensaje_error_oracle, mensaje_error_usr)
        VALUES (v_error_id, v_mensaje_oracle, v_mensaje_usr);
        -- Asignar cero y continuar procesando al profesional
        v_monto_asig_profesion := 0;
    END;

    -- calcula el total de asignaciones
    -- total = movilizacion + tipo contrato + profesion
    v_monto_total_asig := v_monto_movil_extra
                        + v_monto_asig_tipocont
                        + v_monto_asig_profesion;

    -- contra si el tital supera el límite establecido en la variable BIND
    BEGIN

      IF v_monto_total_asig > :b_limite THEN
        RAISE ex_limite_excedido;
      END IF;

    EXCEPTION
      WHEN ex_limite_excedido THEN
        -- Construir mensaje y obtener NEXTVAL via EXECUTE IMMEDIATE
        v_mensaje_usr := 'Asignaciones calculadas (' || v_monto_total_asig
                       || ') superan el límite (' || :b_limite
                       || ') para profesional RUN: '
                       || reg_prof.numrun_prof || '-' || reg_prof.dvrun_prof
                       || '. Se asigna el valor límite.';
        EXECUTE IMMEDIATE 'SELECT SQ_ERRORES.NEXTVAL FROM DUAL' INTO v_error_id;
        INSERT INTO errores_proceso (error_id, mensaje_error_oracle, mensaje_error_usr)
        VALUES (v_error_id, 'TOPE_SUPERADO', v_mensaje_usr);
        v_monto_total_asig := :b_limite;
    END;

    
    -- puebla el record con los valores calculados antes de insertar en la tabla
    reg_detalle.mes_proceso              := v_mes_proceso;
    reg_detalle.anno_proceso             := v_anno_proceso;
    reg_detalle.run_profesional          := reg_prof.numrun_prof || '-' || reg_prof.dvrun_prof;
    reg_detalle.nombre_profesional       := reg_prof.appaterno || ' '
                                          || reg_prof.apmaterno || ' '
                                          || reg_prof.nombre;
    reg_detalle.profesion                := reg_prof.nombre_profesion;
    reg_detalle.nro_asesorias            := v_nro_asesorias;
    reg_detalle.monto_honorarios         := ROUND(v_monto_honorarios);
    reg_detalle.monto_movil_extra        := v_monto_movil_extra;
    reg_detalle.monto_asig_tipocont      := v_monto_asig_tipocont;
    reg_detalle.monto_asig_profesion     := v_monto_asig_profesion;
    reg_detalle.monto_total_asignaciones := v_monto_total_asig;

    -- inserta el detalle de asignación del mes utilizando el record
    INSERT INTO detalle_asignacion_mes (
      mes_proceso,
      anno_proceso,
      run_profesional,
      nombre_profesional,
      profesion,
      nro_asesorias,
      monto_honorarios,
      monto_movil_extra,
      monto_asig_tipocont,
      monto_asig_profesion,
      monto_total_asignaciones
    ) VALUES (
      reg_detalle.mes_proceso,
      reg_detalle.anno_proceso,
      reg_detalle.run_profesional,
      reg_detalle.nombre_profesional,
      reg_detalle.profesion,
      reg_detalle.nro_asesorias,
      reg_detalle.monto_honorarios,
      reg_detalle.monto_movil_extra,
      reg_detalle.monto_asig_tipocont,
      reg_detalle.monto_asig_profesion,
      reg_detalle.monto_total_asignaciones
    );

  END LOOP;
  -- en este punto ya todos los profesionales han sido procesados

  -- hace el insert sobre la tabla resumen_mes_profesion
  INSERT INTO resumen_mes_profesion (
    anno_mes_proceso,
    profesion,
    total_asesorias,
    monto_total_honorarios,
    monto_total_movil_extra,
    monto_total_asig_tipocont,
    monto_total_asig_prof,
    monto_total_asignaciones
  )
  SELECT TO_NUMBER(:b_fecha),
         profesion,
         SUM(nro_asesorias),
         SUM(monto_honorarios),
         SUM(monto_movil_extra),
         SUM(monto_asig_tipocont),
         SUM(monto_asig_profesion),
         SUM(monto_total_asignaciones)
  FROM   detalle_asignacion_mes
  WHERE  mes_proceso  = v_mes_proceso
  AND    anno_proceso = v_anno_proceso
  GROUP  BY profesion
  ORDER  BY profesion ASC;

  -- ahora recien confirma la transacción de los cambios realizados
  COMMIT;

  DBMS_OUTPUT.PUT_LINE('=== Proceso completado exitosamente ===');
  DBMS_OUTPUT.PUT_LINE('Período procesado: ' || :b_fecha);

EXCEPTION
  -- Captura cualquier error no controlado en el bloque principal
  WHEN OTHERS THEN
    ROLLBACK;
    DBMS_OUTPUT.PUT_LINE('ERROR GENERAL NO CONTROLADO: ' || SQLCODE || ' - ' || SQLERRM);
END;
/