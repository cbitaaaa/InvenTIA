-- InvenTia: modelo relacional equivalente de la base de datos de una empresa (PostgreSQL 14 o superior)
--
-- La aplicación real guarda estos datos en Cloud Firestore (documentos, sin tablas). Este script es el mismo modelo llevado a SQL:
-- cada colección es una tabla, cada arreglo anidado es una tabla hija y cada referencia por id es una clave foránea.
-- No incluye los datos del plano de control (empresas, planes, cobros): esos viven en otra base, la de InvenTia como servicio.
--
-- Uso:  psql -d <base> -f 01-esquema.sql

DROP SCHEMA IF EXISTS inventia CASCADE;
CREATE SCHEMA inventia;
SET search_path TO inventia;

-- Personas y accesos

CREATE TABLE usuarios (
  id            text PRIMARY KEY,                       -- UID de Firebase Auth
  email         text NOT NULL UNIQUE,
  nombre        text NOT NULL,
  rol           text CHECK (rol IN ('operador', 'supervisor', 'admin')),   -- NULL = sin acceso todavía
  activo        boolean NOT NULL DEFAULT true,
  cargo         text,
  telefono      text,
  tema          text NOT NULL DEFAULT 'terracota' CHECK (tema IN ('terracota', 'agronomia')),
  creado_en     timestamptz NOT NULL DEFAULT now(),
  ultimo_acceso timestamptz
);

CREATE TABLE auditoria (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  accion        text NOT NULL CHECK (accion IN ('invitar', 'rol', 'estado', 'invitacion', 'eliminar')),
  detalle       text NOT NULL,
  actor_id      text REFERENCES usuarios (id) ON DELETE SET NULL,
  actor_email   text NOT NULL,                          -- se copia: el registro sobrevive aunque se elimine la cuenta
  usuario_id    text REFERENCES usuarios (id) ON DELETE SET NULL,
  usuario_email text,
  fecha         timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE notif_preferencias (
  usuario_id     text PRIMARY KEY REFERENCES usuarios (id) ON DELETE CASCADE,
  canal_app      boolean NOT NULL DEFAULT true,
  canal_correo   boolean NOT NULL DEFAULT true,
  hora           smallint NOT NULL DEFAULT 8 CHECK (hora BETWEEN 0 AND 23),
  dia_semana     smallint NOT NULL DEFAULT 1 CHECK (dia_semana BETWEEN 0 AND 6),   -- 0 = domingo
  umbral_salida  bigint
);

CREATE TABLE notificaciones (
  id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  usuario_id text NOT NULL REFERENCES usuarios (id) ON DELETE CASCADE,
  evento     text NOT NULL,
  titulo     text NOT NULL,
  cuerpo     text,
  enlace     text,
  leida      boolean NOT NULL DEFAULT false,
  leida_en   timestamptz,
  creado_en  timestamptz NOT NULL DEFAULT now()
);

-- Inventario

CREATE TABLE productos (
  id              text PRIMARY KEY,
  sku             text NOT NULL UNIQUE,
  nombre          text NOT NULL,
  unidad          text NOT NULL CHECK (unidad IN ('unidad', 'caja', 'pallet')),
  stock           bigint NOT NULL DEFAULT 0 CHECK (stock >= 0),
  stock_minimo    bigint NOT NULL DEFAULT 0 CHECK (stock_minimo >= 0),     -- desde aquí hacia abajo: stock bajo
  stock_critico   bigint NOT NULL DEFAULT 0 CHECK (stock_critico >= 0),    -- desde aquí hacia abajo: quiebre
  dias_reposicion integer CHECK (dias_reposicion BETWEEN 1 AND 365),
  costo_unitario  bigint CHECK (costo_unitario BETWEEN 0 AND 1000000000),  -- pesos; lo trae el ERP
  actualizado_en  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE pedidos (
  id             text PRIMARY KEY,
  producto_id    text NOT NULL REFERENCES productos (id),
  cantidad       bigint NOT NULL CHECK (cantidad > 0),
  recibido       bigint NOT NULL DEFAULT 0 CHECK (recibido >= 0),
  fecha_pedido   date NOT NULL,
  fecha_esperada date,
  proveedor      text,
  nota           text,
  creado_en      timestamptz NOT NULL DEFAULT now(),
  CHECK (fecha_esperada IS NULL OR fecha_esperada >= fecha_pedido)
);

CREATE TABLE movimientos (
  id            text PRIMARY KEY,                       -- los de la cola sin conexión llevan prefijo off-: reenviarlos no duplica
  producto_id   text NOT NULL REFERENCES productos (id),
  tipo          text NOT NULL CHECK (tipo IN ('entrada', 'salida')),
  cantidad      bigint NOT NULL CHECK (cantidad > 0),   -- siempre positiva; el signo lo da el tipo
  usuario_id    text REFERENCES usuarios (id) ON DELETE SET NULL,   -- el historial se conserva si se elimina la persona
  fecha         timestamptz NOT NULL,                   -- cuándo ocurrió (lo pone el dispositivo)
  registrado_en timestamptz NOT NULL DEFAULT now(),     -- cuándo lo recibió el servidor
  origen        text NOT NULL DEFAULT 'app' CHECK (origen IN ('app', 'offline', 'conteo', 'ia')),
  motivo        text,
  conteo_id     text,                                   -- FK más abajo (referencia circular con conteos)
  pedido_id     text REFERENCES pedidos (id)
);

CREATE TABLE conteos (
  id             text PRIMARY KEY,
  producto_id    text NOT NULL REFERENCES productos (id),
  stock_sistema  bigint NOT NULL,
  stock_contado  bigint NOT NULL CHECK (stock_contado >= 0),
  diferencia     bigint GENERATED ALWAYS AS (stock_contado - stock_sistema) STORED,
  motivo         text NOT NULL,
  usuario_id     text REFERENCES usuarios (id) ON DELETE SET NULL,
  fecha          timestamptz NOT NULL DEFAULT now(),
  movimiento_id  text                                   -- el ajuste, si hubo diferencia
);

ALTER TABLE movimientos ADD CONSTRAINT movimientos_conteo_fk FOREIGN KEY (conteo_id) REFERENCES conteos (id) DEFERRABLE INITIALLY DEFERRED;
ALTER TABLE conteos     ADD CONSTRAINT conteos_movimiento_fk FOREIGN KEY (movimiento_id) REFERENCES movimientos (id) DEFERRABLE INITIALLY DEFERRED;

-- Temporadas y predicción (las llena el job nocturno de Python)

CREATE TABLE temporadas (
  producto_id            text NOT NULL REFERENCES productos (id) ON DELETE CASCADE,
  temporada              text NOT NULL CHECK (temporada ~ '^[0-9]{4}-[0-9]{4}$'),
  consumo_total          bigint NOT NULL DEFAULT 0,
  semanas_con_movimiento integer NOT NULL DEFAULT 0,
  calculado_en           timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (producto_id, temporada)
);

CREATE TABLE temporada_semanas (                         -- el arreglo porSemana de 53 números, una fila por semana
  producto_id text NOT NULL,
  temporada   text NOT NULL,
  semana      smallint NOT NULL CHECK (semana BETWEEN 1 AND 53),
  consumo     bigint NOT NULL DEFAULT 0,
  PRIMARY KEY (producto_id, temporada, semana),
  FOREIGN KEY (producto_id, temporada) REFERENCES temporadas (producto_id, temporada) ON DELETE CASCADE
);

CREATE TABLE predicciones (
  producto_id            text PRIMARY KEY REFERENCES productos (id) ON DELETE CASCADE,   -- una predicción vigente por producto
  demanda_estimada       bigint NOT NULL,               -- consumo estimado de las próximas 4 semanas
  semanas_historial      integer NOT NULL DEFAULT 0,
  calculado_en           timestamptz NOT NULL DEFAULT now(),
  eval_demanda_estimada  bigint,                        -- evaluación de la corrida anterior (NULL con menos de 8 semanas)
  eval_demanda_real      bigint,
  eval_error_absoluto    bigint,
  eval_semanas_evaluadas integer
);

-- Cosecha y recetas

CREATE TABLE recetas (
  id           text PRIMARY KEY,
  nombre       text NOT NULL,
  fruta        text,
  formato      text,
  mercado      text,
  peso_caja_kg numeric(8, 3) NOT NULL CHECK (peso_caja_kg > 0),
  merma        numeric(4, 3) NOT NULL DEFAULT 0 CHECK (merma BETWEEN 0 AND 0.5)
);

CREATE TABLE receta_insumos (                            -- qué insumos lleva cada formato de caja
  receta_id   text NOT NULL REFERENCES recetas (id) ON DELETE CASCADE,
  producto_id text NOT NULL REFERENCES productos (id),
  por_mil_kg  numeric(12, 3) NOT NULL CHECK (por_mil_kg >= 0),   -- cantidad por cada 1.000 kg de fruta
  PRIMARY KEY (receta_id, producto_id)
);

CREATE TABLE planes_cosecha (
  temporada           text PRIMARY KEY CHECK (temporada ~ '^[0-9]{4}-[0-9]{4}$'),
  capacidad_diaria_kg bigint CHECK (capacidad_diaria_kg > 0)    -- NULL = sin límite
);

CREATE TABLE plan_cosecha_lineas (
  id         text PRIMARY KEY,
  temporada  text NOT NULL REFERENCES planes_cosecha (temporada) ON DELETE CASCADE,
  variedad   text NOT NULL,
  receta_id  text REFERENCES recetas (id),
  kilos      bigint NOT NULL CHECK (kilos >= 0),
  kilos_bajo bigint,
  kilos_alto bigint,
  inicio     date NOT NULL,
  fin        date NOT NULL,
  CHECK (fin >= inicio)
);

CREATE TABLE estimaciones_cosecha (                      -- sugerencia de kilos de la temporada que calcula el job
  temporada    text PRIMARY KEY,
  kilos        bigint NOT NULL,
  kilos_bajo   bigint,
  kilos_alto   bigint,
  alineacion   text CHECK (alineacion IN ('calendario', 'anoNuevoChino')),
  calculado_en timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE cosecha_real_dias (                         -- lo embalado, día a día, desde el ERP
  temporada     text NOT NULL,
  fecha         date NOT NULL,
  variedad      text NOT NULL,
  receta_id     text NOT NULL REFERENCES recetas (id),
  cajas_fisicas bigint NOT NULL CHECK (cajas_fisicas >= 0),
  kilos         bigint NOT NULL CHECK (kilos >= 0),
  PRIMARY KEY (temporada, fecha, variedad, receta_id)
);

-- Asistente de IA y mesas de trabajo

CREATE TABLE ia_conversaciones (
  id             text PRIMARY KEY,
  usuario_id     text NOT NULL REFERENCES usuarios (id) ON DELETE CASCADE,
  titulo         text NOT NULL,
  canal          text NOT NULL DEFAULT 'web' CHECK (canal IN ('web', 'whatsapp')),
  mesa_id        text,                                  -- FK más abajo (referencia circular con mesas)
  creado_en      timestamptz NOT NULL DEFAULT now(),
  actualizado_en timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE mesas (
  id              text PRIMARY KEY,
  usuario_id      text NOT NULL REFERENCES usuarios (id) ON DELETE CASCADE,
  titulo          text NOT NULL,
  favorita        boolean NOT NULL DEFAULT false,
  conversacion_id text REFERENCES ia_conversaciones (id) ON DELETE SET NULL,
  creado_en       timestamptz NOT NULL DEFAULT now(),
  actualizado_en  timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE ia_conversaciones ADD CONSTRAINT ia_conversaciones_mesa_fk FOREIGN KEY (mesa_id) REFERENCES mesas (id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED;

CREATE TABLE mesa_piezas (
  id         text PRIMARY KEY,
  mesa_id    text NOT NULL REFERENCES mesas (id) ON DELETE CASCADE,
  usuario_id text NOT NULL REFERENCES usuarios (id) ON DELETE CASCADE,
  tipo       text NOT NULL CHECK (tipo IN ('tabla', 'grafico', 'indicador', 'nota', 'imagen')),
  titulo     text,
  config     jsonb NOT NULL DEFAULT '{}',
  datos      jsonb,
  pos        integer NOT NULL DEFAULT 0
);

CREATE TABLE ia_mensajes (
  id              text PRIMARY KEY,
  conversacion_id text NOT NULL REFERENCES ia_conversaciones (id) ON DELETE CASCADE,
  usuario_id      text NOT NULL REFERENCES usuarios (id) ON DELETE CASCADE,
  orden           integer NOT NULL,
  rol             text NOT NULL CHECK (rol IN ('user', 'assistant')),
  bloques         jsonb NOT NULL,                       -- texto, herramientas y resultados, tal como los devuelve el proveedor
  proveedor       text,
  creado_en       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (conversacion_id, orden)
);

CREATE TABLE ia_memorias (
  id         text PRIMARY KEY,
  usuario_id text NOT NULL REFERENCES usuarios (id) ON DELETE CASCADE,
  texto      varchar(300) NOT NULL,
  creado_en  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE ia_acciones (                               -- evidencia de lo que propuso la IA y quién lo aprobó
  id              text PRIMARY KEY,
  usuario_id      text NOT NULL REFERENCES usuarios (id) ON DELETE CASCADE,
  conversacion_id text REFERENCES ia_conversaciones (id) ON DELETE SET NULL,
  herramienta     text NOT NULL,
  entrada         jsonb NOT NULL DEFAULT '{}',
  resumen         text,
  estado          text NOT NULL DEFAULT 'pendiente' CHECK (estado IN ('pendiente', 'ejecutando', 'ejecutada', 'rechazada', 'fallida', 'vencida')),
  resultado       jsonb,
  error           text,
  creado_en       timestamptz NOT NULL DEFAULT now(),
  expira_en       timestamptz,
  resuelta_en     timestamptz
);

CREATE TABLE ia_uso (                                    -- consumo diario de IA por persona, para el cupo del plan
  usuario_id   text NOT NULL REFERENCES usuarios (id) ON DELETE CASCADE,
  dia          date NOT NULL,
  equivalentes bigint NOT NULL DEFAULT 0,
  personales   bigint NOT NULL DEFAULT 0,
  turnos       integer NOT NULL DEFAULT 0,
  PRIMARY KEY (usuario_id, dia)
);

CREATE TABLE whatsapp_vinculos (
  telefono        text PRIMARY KEY,                     -- solo dígitos
  usuario_id      text NOT NULL REFERENCES usuarios (id) ON DELETE CASCADE,
  registrado_por  text REFERENCES usuarios (id) ON DELETE SET NULL,
  conversacion_id text REFERENCES ia_conversaciones (id) ON DELETE SET NULL,
  vinculado_en    timestamptz NOT NULL DEFAULT now(),
  ultimo_mensaje  timestamptz
);

-- Índices de las consultas más usadas

CREATE INDEX movimientos_producto_fecha ON movimientos (producto_id, fecha DESC);
CREATE INDEX movimientos_fecha          ON movimientos (fecha DESC);
CREATE INDEX movimientos_pedido         ON movimientos (pedido_id) WHERE pedido_id IS NOT NULL;
CREATE INDEX pedidos_producto           ON pedidos (producto_id, fecha_pedido DESC);
CREATE INDEX conteos_producto           ON conteos (producto_id, fecha DESC);
CREATE INDEX notificaciones_pendientes  ON notificaciones (usuario_id, creado_en DESC) WHERE NOT leida;
CREATE INDEX ia_mensajes_conversacion   ON ia_mensajes (conversacion_id, orden);
CREATE INDEX ia_acciones_usuario        ON ia_acciones (usuario_id, creado_en DESC);
CREATE INDEX auditoria_fecha            ON auditoria (fecha DESC);

-- El semáforo del stock no se guarda: se calcula al leer, igual que en la aplicación

CREATE VIEW estado_stock AS
SELECT p.*,
       CASE WHEN p.stock <= p.stock_critico THEN 'quiebre'
            WHEN p.stock <= p.stock_minimo  THEN 'bajo'
            ELSE 'normal' END AS estado
FROM productos p;

-- Registrar un movimiento y actualizar el stock en una sola transacción, como hace la API.
-- Si la salida deja el stock negativo, falla y no queda nada a medias. Reenviar el mismo id no duplica el movimiento.

CREATE FUNCTION registrar_movimiento(
  p_id text, p_producto text, p_tipo text, p_cantidad bigint, p_usuario text,
  p_fecha timestamptz DEFAULT now(), p_origen text DEFAULT 'app', p_motivo text DEFAULT NULL, p_pedido text DEFAULT NULL
) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE nuevo_stock bigint;
BEGIN
  IF EXISTS (SELECT 1 FROM movimientos WHERE id = p_id) THEN
    SELECT stock INTO nuevo_stock FROM productos WHERE id = p_producto;
    RETURN nuevo_stock;
  END IF;
  INSERT INTO movimientos (id, producto_id, tipo, cantidad, usuario_id, fecha, origen, motivo, pedido_id)
  VALUES (p_id, p_producto, p_tipo, p_cantidad, p_usuario, p_fecha, p_origen, p_motivo, p_pedido);
  UPDATE productos
     SET stock = stock + CASE p_tipo WHEN 'entrada' THEN p_cantidad ELSE -p_cantidad END,
         actualizado_en = now()
   WHERE id = p_producto
   RETURNING stock INTO nuevo_stock;
  IF nuevo_stock IS NULL THEN RAISE EXCEPTION 'El producto % no existe', p_producto; END IF;
  IF p_pedido IS NOT NULL THEN UPDATE pedidos SET recibido = recibido + p_cantidad WHERE id = p_pedido; END IF;
  RETURN nuevo_stock;
END $$;
