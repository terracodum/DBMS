-- ЛР9. Курсоры. Вариант 11 «Автостоянка». После ЛР3, PostgreSQL 17.
-- psql -X -v ON_ERROR_STOP=1 -d parking -f lab9_parking_cursors.sql
-- Результат месячной выгрузки хранится в lab9. Тест границ месяца добавляет
-- два платежа в public внутри SAVEPOINT и обязательно откатывает их.

-- %% Задача 1 Выборка договоров через возвращаемый курсор
-- Адаптация order_select из пособия: фильтры по договору, клиенту, сотруднику.
BEGIN;
CREATE SCHEMA IF NOT EXISTS lab9;
CREATE OR REPLACE FUNCTION lab9.contract_cursor(
    p_contract_id integer DEFAULT NULL, p_client_id integer DEFAULT NULL,
    p_employee_id integer DEFAULT NULL, p_portal refcursor DEFAULT 'contracts_cursor'
)
RETURNS refcursor LANGUAGE plpgsql AS $$
BEGIN
    OPEN p_portal SCROLL FOR
        SELECT c.contr_id, c.contr_number, cl.cl_name, e.emp_name,
               c.contr_amount, c.contr_status
        FROM public.contracts c
        JOIN public.clients cl ON cl.cl_id = c.contr_client_id
        JOIN public.employees e ON e.emp_id = c.contr_emp_id
        WHERE (p_contract_id IS NULL OR c.contr_id = p_contract_id)
          AND (p_client_id IS NULL OR c.contr_client_id = p_client_id)
          AND (p_employee_id IS NULL OR c.contr_emp_id = p_employee_id)
        ORDER BY c.contr_id;
    RETURN p_portal;
END;
$$;
COMMIT;

-- %% Учебные операции FETCH MOVE CLOSE
-- Курсор живёт до COMMIT, поэтому SELECT функции и FETCH — в одном BEGIN.
BEGIN;
SELECT lab9.contract_cursor();
FETCH FORWARD 3 FROM contracts_cursor;
MOVE ABSOLUTE 0 IN contracts_cursor;
FETCH NEXT FROM contracts_cursor;
FETCH LAST FROM contracts_cursor;
CLOSE contracts_cursor;
SELECT lab9.contract_cursor(NULL, 1, NULL, 'client_cursor');
FETCH ALL FROM client_cursor;
CLOSE client_cursor;
SELECT lab9.contract_cursor(1, NULL, NULL, 'one_cursor');
FETCH ALL FROM one_cursor;
CLOSE one_cursor;
SELECT lab9.contract_cursor(NULL, NULL, 1, 'employee_cursor');
FETCH ALL FROM employee_cursor;
CLOSE employee_cursor;
COMMIT;

-- %% Задача 2 Расчёт задолженности клиентов явным курсором
-- OPEN/FETCH/EXIT WHEN NOT FOUND/CLOSE. Сначала считаем оплату договора,
-- чтобы JOIN не умножил его сумму на количество квитанций.
BEGIN;
CREATE OR REPLACE FUNCTION lab9.client_debts(p_minimum numeric DEFAULT 0)
RETURNS TABLE(client_id integer, client_name text, debt numeric)
LANGUAGE plpgsql STABLE AS $$
DECLARE cur refcursor; r record;
BEGIN
    IF p_minimum IS NULL OR p_minimum < 0 THEN
        RAISE EXCEPTION 'Порог долга должен быть неотрицательным'
            USING ERRCODE = '22023';
    END IF;
    OPEN cur FOR
        SELECT cl.cl_id, cl.cl_name,
               sum(greatest(c.contr_amount - COALESCE(p.paid, 0), 0)) AS total_debt
        FROM public.clients cl
        JOIN public.contracts c ON c.contr_client_id = cl.cl_id
        LEFT JOIN (
            SELECT pay_contr_id, sum(pay_sum) AS paid
            FROM public.payments GROUP BY pay_contr_id
        ) p ON p.pay_contr_id = c.contr_id
        GROUP BY cl.cl_id, cl.cl_name ORDER BY cl.cl_id;
    LOOP
        FETCH cur INTO r;
        EXIT WHEN NOT FOUND;
        IF r.total_debt > p_minimum THEN
            client_id := r.cl_id;
            client_name := r.cl_name;
            debt := r.total_debt;
            RETURN NEXT;
        END IF;
    END LOOP;
    CLOSE cur;
    RETURN;
END;
$$;
COMMIT;
SELECT * FROM lab9.client_debts();
SELECT * FROM lab9.client_debts(20000);

-- %% Задача 3 Выгрузка платежей за месяц связанным курсором
-- Адаптация ord_febr: месяц параметризован; повторный вызов обновляет срез.
BEGIN;
CREATE TABLE IF NOT EXISTS lab9.monthly_payments (
    pay_id integer PRIMARY KEY, report_month date NOT NULL,
    receipt_no text NOT NULL, contract_id integer NOT NULL,
    paid_at timestamp NOT NULL, amount numeric(10,2) NOT NULL
);
CREATE OR REPLACE PROCEDURE lab9.export_month(p_month date)
LANGUAGE plpgsql AS $$
DECLARE
    first_day date;
    cur CURSOR (d date) FOR
        SELECT pay_id, pay_receipt_no, pay_contr_id, pay_date, pay_sum
        FROM public.payments
        WHERE pay_date >= d AND pay_date < d + INTERVAL '1 month'
        ORDER BY pay_id;
BEGIN
    IF p_month IS NULL THEN
        RAISE EXCEPTION 'Месяц обязателен' USING ERRCODE = '22004';
    END IF;
    first_day := date_trunc('month', p_month)::date;
    DELETE FROM lab9.monthly_payments WHERE report_month = first_day;
    -- FOR сам открывает и закрывает связанный курсор.
    FOR r IN cur(first_day) LOOP
        INSERT INTO lab9.monthly_payments
        VALUES (r.pay_id, first_day, r.pay_receipt_no,
                r.pay_contr_id, r.pay_date, r.pay_sum)
        ON CONFLICT (pay_id) DO UPDATE SET
            report_month = EXCLUDED.report_month, receipt_no = EXCLUDED.receipt_no,
            contract_id = EXCLUDED.contract_id, paid_at = EXCLUDED.paid_at,
            amount = EXCLUDED.amount;
    END LOOP;
END;
$$;
CALL lab9.export_month(DATE '2024-02-01');
COMMIT;
SELECT * FROM lab9.monthly_payments ORDER BY pay_id;

-- %% Проверки фильтров пустых выборок и повторного вызова
BEGIN;
DO $$
DECLARE c refcursor; r record; n integer := 0; expected integer;
BEGIN
    c := lab9.contract_cursor(NULL, 1, 1, 'check_cursor');
    LOOP
        FETCH c INTO r;
        EXIT WHEN NOT FOUND;
        ASSERT EXISTS (SELECT FROM public.contracts
            WHERE contr_id = r.contr_id AND contr_client_id = 1 AND contr_emp_id = 1);
        n := n + 1;
    END LOOP;
    CLOSE c;
    SELECT count(*) INTO expected FROM public.contracts
    WHERE contr_client_id = 1 AND contr_emp_id = 1;
    ASSERT n = expected;
    c := lab9.contract_cursor(-1, NULL, NULL, 'empty_cursor');
    FETCH c INTO r;
    ASSERT NOT FOUND;
    CLOSE c;
    ASSERT NOT EXISTS (SELECT FROM lab9.client_debts(1000000000));
    BEGIN
        PERFORM lab9.client_debts(-1);
        RAISE EXCEPTION 'Ожидался запрет отрицательного порога';
    EXCEPTION WHEN invalid_parameter_value THEN
        RAISE NOTICE 'OK: неверный порог отклонён (22023)';
    END;
    -- Независимый расчёт долга: коррелированный подзапрос без JOIN платежей.
    ASSERT NOT EXISTS (
        WITH expected_debts AS (
            SELECT cl.cl_id AS client_id, cl.cl_name AS client_name,
                sum(greatest(c.contr_amount - COALESCE((
                    SELECT sum(pay_sum) FROM public.payments
                    WHERE pay_contr_id = c.contr_id), 0), 0)) AS debt
            FROM public.clients cl JOIN public.contracts c ON c.contr_client_id = cl.cl_id
            GROUP BY cl.cl_id, cl.cl_name
            HAVING sum(greatest(c.contr_amount - COALESCE((
                SELECT sum(pay_sum) FROM public.payments
                WHERE pay_contr_id = c.contr_id), 0), 0)) > 0
        )
        (SELECT * FROM expected_debts EXCEPT SELECT * FROM lab9.client_debts())
        UNION ALL
        (SELECT * FROM lab9.client_debts() EXCEPT SELECT * FROM expected_debts)
    );
END;
$$;
CALL lab9.export_month(DATE '2024-02-18');
CALL lab9.export_month(DATE '2024-02-01');
DO $$
BEGIN
    ASSERT NOT EXISTS (
        (SELECT pay_id, pay_sum FROM public.payments
         WHERE pay_date >= DATE '2024-02-01' AND pay_date < DATE '2024-03-01'
         EXCEPT SELECT pay_id, amount FROM lab9.monthly_payments
         WHERE report_month = DATE '2024-02-01')
        UNION ALL
        (SELECT pay_id, amount FROM lab9.monthly_payments
         WHERE report_month = DATE '2024-02-01'
         EXCEPT SELECT pay_id, pay_sum FROM public.payments
         WHERE pay_date >= DATE '2024-02-01' AND pay_date < DATE '2024-03-01')
    );
    ASSERT NOT EXISTS (SELECT FROM pg_cursors
        WHERE name IN ('check_cursor', 'empty_cursor', 'contracts_cursor'));
END;
$$;
SAVEPOINT edge_cases;
-- Проверяем обе границы месяца: нижняя включена, верхняя исключена.
INSERT INTO public.payments
VALUES (990001, 'ЛР9-990001', 1, 1, TIMESTAMP '2024-02-01 00:00:00', 1, 'наличные', NULL),
       (990002, 'ЛР9-990002', 1, 1, TIMESTAMP '2024-03-01 00:00:00', 1, 'наличные', NULL);
CALL lab9.export_month(DATE '2024-02-29');
DO $$
BEGIN
    ASSERT EXISTS (SELECT FROM lab9.monthly_payments WHERE pay_id = 990001);
    ASSERT NOT EXISTS (SELECT FROM lab9.monthly_payments WHERE pay_id = 990002);
END;
$$;
CALL lab9.export_month(DATE '1900-12-31');
DO $$
BEGIN
    ASSERT NOT EXISTS (SELECT FROM lab9.monthly_payments WHERE report_month = DATE '1900-12-01');
    BEGIN
        CALL lab9.export_month(NULL);
        RAISE EXCEPTION 'Ожидался запрет NULL';
    EXCEPTION WHEN null_value_not_allowed THEN
        RAISE NOTICE 'OK: пустой месяц отклонён (22004)';
    END;
END;
$$;
ROLLBACK TO SAVEPOINT edge_cases;
RELEASE SAVEPOINT edge_cases;
COMMIT;
SELECT 'ЛР9: все проверки пройдены' AS result;
