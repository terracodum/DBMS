-- ЛР8. Транзакции и триггеры. Вариант 11 «Автостоянка».
-- После ЛР3; PostgreSQL 17, суперпользователь (для EVENT TRIGGER).
-- psql -X -v ON_ERROR_STOP=1 -d parking -f lab8_parking_triggers.sql
-- В pgAdmin выполнять целиком. После ошибки: ROLLBACK, затем повторить.
-- public только читается. Объекты индивидуального задания сохраняются в lab8/lab8_demo.

-- %% Подготовка таблиц индивидуального задания
DO $$
BEGIN
    IF NOT (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN
        RAISE EXCEPTION 'ЛР8: для двух событийных триггеров нужен суперпользователь'
            USING ERRCODE = '42501';
    END IF;
END;
$$;
BEGIN;
CREATE SCHEMA IF NOT EXISTS lab8;
CREATE SCHEMA IF NOT EXISTS lab8_demo;
CREATE TABLE IF NOT EXISTS lab8.transaction_demo (
    id integer PRIMARY KEY, description text NOT NULL
);
CREATE TABLE IF NOT EXISTS lab8.clients (LIKE public.clients INCLUDING ALL);
-- Копирование выполняется один раз; повторный запуск сохраняет копию.
INSERT INTO lab8.clients SELECT * FROM public.clients ON CONFLICT DO NOTHING;
CREATE TABLE IF NOT EXISTS lab8.contracts AS
SELECT contr_id, contr_client_id FROM public.contracts;
CREATE TABLE IF NOT EXISTS lab8.client_audit (
    audit_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    happened_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    actor text NOT NULL DEFAULT current_user,
    operation text NOT NULL,
    client_id integer NOT NULL,
    old_row jsonb, new_row jsonb
);
CREATE TABLE IF NOT EXISTS lab8.ddl_audit (
    audit_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    happened_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    actor text NOT NULL DEFAULT current_user,
    event_name text NOT NULL, command_tag text NOT NULL,
    object_identity text NOT NULL
);
COMMIT;

-- %% Явная транзакция с точкой сохранения
-- Первая запись должна сохраниться, вторая — исчезнуть после отката.
BEGIN;
INSERT INTO lab8.transaction_demo VALUES (1, 'Запись до точки сохранения')
ON CONFLICT (id) DO UPDATE SET description = EXCLUDED.description;
SAVEPOINT after_first;
INSERT INTO lab8.transaction_demo VALUES (2, 'Запись после точки сохранения');
SELECT * FROM lab8.transaction_demo ORDER BY id;
ROLLBACK TO SAVEPOINT after_first;
RELEASE SAVEPOINT after_first;
COMMIT;
-- Это уже новая транзакция: проверяем именно результат фиксации.
SELECT * FROM lab8.transaction_demo ORDER BY id;
DO $$
BEGIN
    ASSERT EXISTS (SELECT FROM lab8.transaction_demo WHERE id = 1);
    ASSERT NOT EXISTS (SELECT FROM lab8.transaction_demo WHERE id = 2);
END;
$$;

-- %% Три триггера модификации данных
BEGIN;
-- BEFORE INSERT меняет NEW: удаляет крайние пробелы, запрещает пустое имя.
CREATE OR REPLACE FUNCTION lab8.normalize_client()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.cl_name := btrim(NEW.cl_name);
    IF NEW.cl_name = '' THEN
        RAISE EXCEPTION 'Имя клиента не может быть пустым'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
-- AFTER фиксирует старое и новое состояния, пользователя и операцию.
CREATE OR REPLACE FUNCTION lab8.audit_client()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO lab8.client_audit(operation, client_id, old_row, new_row)
    VALUES (TG_OP, COALESCE(NEW.cl_id, OLD.cl_id), to_jsonb(OLD), to_jsonb(NEW));
    RETURN NULL; -- Для AFTER возвращаемое значение игнорируется.
END;
$$;
-- BEFORE DELETE защищает клиента, на которого оформлен договор из копии таблицы contracts.
CREATE OR REPLACE FUNCTION lab8.protect_client()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT FROM lab8.contracts WHERE contr_client_id = OLD.cl_id) THEN
        RAISE EXCEPTION 'У клиента % есть договоры', OLD.cl_id
            USING ERRCODE = '23503';
    END IF;
    RETURN OLD;
END;
$$;
CREATE OR REPLACE TRIGGER normalize_client
BEFORE INSERT ON lab8.clients FOR EACH ROW
EXECUTE FUNCTION lab8.normalize_client();
CREATE OR REPLACE TRIGGER audit_client
AFTER INSERT OR UPDATE OR DELETE ON lab8.clients FOR EACH ROW
EXECUTE FUNCTION lab8.audit_client();
CREATE OR REPLACE TRIGGER protect_client
BEFORE DELETE ON lab8.clients FOR EACH ROW
EXECUTE FUNCTION lab8.protect_client();
COMMIT;

-- %% Проверка INSERT UPDATE DELETE и ожидаемых ошибок
BEGIN;
SAVEPOINT dml_demo;
INSERT INTO lab8.clients
VALUES (980001, 'Ф', '  Учебный клиент  ', 'ЛР8-980001', '+79000000001',
        NULL, 0, DATE '2026-11-14');
UPDATE lab8.clients SET cl_discount = 5 WHERE cl_id = 980001;
SELECT cl_id, cl_name, cl_discount FROM lab8.clients WHERE cl_id = 980001;
DELETE FROM lab8.clients WHERE cl_id = 980001;
SELECT operation, client_id, old_row ->> 'cl_name' AS old_name,
       new_row ->> 'cl_name' AS new_name
FROM lab8.client_audit WHERE client_id = 980001 ORDER BY audit_id;
DO $$
BEGIN
    ASSERT (SELECT array_agg(operation ORDER BY audit_id)
            FROM lab8.client_audit WHERE client_id = 980001)
           = ARRAY['INSERT', 'UPDATE', 'DELETE'];
    ASSERT (SELECT new_row ->> 'cl_name' FROM lab8.client_audit
            WHERE client_id = 980001 AND operation = 'INSERT') = 'Учебный клиент';
    BEGIN
        INSERT INTO lab8.clients
        VALUES (980002, 'Ф', '   ', 'ЛР8-980002', '+79000000002',
                NULL, 0, DATE '2026-11-14');
        RAISE EXCEPTION 'Ожидался запрет пустого имени';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'OK: пустое имя отклонено (23514)';
    END;
    BEGIN
        DELETE FROM lab8.clients WHERE cl_id =
            (SELECT min(contr_client_id) FROM lab8.contracts);
        RAISE EXCEPTION 'Ожидался запрет удаления клиента с договорами';
    EXCEPTION WHEN foreign_key_violation THEN
        RAISE NOTICE 'OK: клиент с договорами защищён (23503)';
    END;
    ASSERT NOT EXISTS (SELECT FROM lab8.clients WHERE cl_id IN (980001, 980002));
END;
$$;
ROLLBACK TO SAVEPOINT dml_demo;
RELEASE SAVEPOINT dml_demo;
COMMIT;
-- Журнал транзакционный: откат отменил и демонстрационные записи аудита.
SELECT count(*) AS demo_audit_after_rollback
FROM lab8.client_audit WHERE client_id IN (980001, 980002);

-- %% Два событийных триггера
BEGIN;
CREATE OR REPLACE FUNCTION lab8.audit_ddl_end()
RETURNS event_trigger LANGUAGE plpgsql AS $$
DECLARE obj record;
BEGIN
    FOR obj IN SELECT * FROM pg_event_trigger_ddl_commands() LOOP
        IF obj.schema_name = 'lab8_demo' THEN
            INSERT INTO lab8.ddl_audit(event_name, command_tag, object_identity)
            VALUES (TG_EVENT, obj.command_tag, obj.object_identity);
        END IF;
    END LOOP;
END;
$$;
CREATE OR REPLACE FUNCTION lab8.audit_sql_drop()
RETURNS event_trigger LANGUAGE plpgsql AS $$
DECLARE obj record;
BEGIN
    FOR obj IN SELECT * FROM pg_event_trigger_dropped_objects() LOOP
        IF obj.schema_name = 'lab8_demo' AND obj.original THEN
            INSERT INTO lab8.ddl_audit(event_name, command_tag, object_identity)
            VALUES (TG_EVENT, TG_TAG, obj.object_identity);
        END IF;
    END LOOP;
END;
$$;
-- EVENT TRIGGER не поддерживает OR REPLACE. Удаляем только свои определения.
DROP EVENT TRIGGER IF EXISTS lab8_ddl_end;
DROP EVENT TRIGGER IF EXISTS lab8_sql_drop;
CREATE EVENT TRIGGER lab8_ddl_end ON ddl_command_end
EXECUTE FUNCTION lab8.audit_ddl_end();
CREATE EVENT TRIGGER lab8_sql_drop ON sql_drop
EXECUTE FUNCTION lab8.audit_sql_drop();
COMMIT;

-- %% Проверка DDL и области действия
BEGIN;
SAVEPOINT ddl_demo;
CREATE TABLE lab8_demo.service_note (id integer PRIMARY KEY);
ALTER TABLE lab8_demo.service_note ADD COLUMN note text;
DROP TABLE lab8_demo.service_note;
-- Соседняя схема не должна попадать в журнал.
CREATE TEMP TABLE lab8_untracked (id integer);
DROP TABLE lab8_untracked;
SELECT event_name, command_tag, object_identity
FROM lab8.ddl_audit ORDER BY audit_id;
DO $$
BEGIN
    ASSERT EXISTS (SELECT FROM lab8.ddl_audit
        WHERE event_name = 'ddl_command_end' AND command_tag = 'CREATE TABLE'
          AND object_identity = 'lab8_demo.service_note');
    ASSERT EXISTS (SELECT FROM lab8.ddl_audit
        WHERE event_name = 'ddl_command_end' AND command_tag = 'ALTER TABLE'
          AND object_identity = 'lab8_demo.service_note');
    ASSERT EXISTS (SELECT FROM lab8.ddl_audit
        WHERE event_name = 'sql_drop' AND command_tag = 'DROP TABLE'
          AND object_identity = 'lab8_demo.service_note');
    ASSERT NOT EXISTS (SELECT FROM lab8.ddl_audit
        WHERE object_identity LIKE '%lab8_untracked%');
END;
$$;
ROLLBACK TO SAVEPOINT ddl_demo;
RELEASE SAVEPOINT ddl_demo;
COMMIT;

-- %% Итоговый состав объектов
SELECT tgname, pg_get_triggerdef(oid) AS definition
FROM pg_trigger WHERE tgrelid = 'lab8.clients'::regclass AND NOT tgisinternal
ORDER BY tgname;
SELECT evtname, evtevent FROM pg_event_trigger
WHERE evtname IN ('lab8_ddl_end', 'lab8_sql_drop') ORDER BY evtname;
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM pg_trigger
        WHERE tgrelid = 'lab8.clients'::regclass AND NOT tgisinternal) = 3;
    ASSERT (SELECT count(*) FROM pg_event_trigger
        WHERE evtname IN ('lab8_ddl_end', 'lab8_sql_drop')) = 2;
    RAISE NOTICE 'ЛР8: все проверки пройдены';
END;
$$;
