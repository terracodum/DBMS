-- ЛР10. Полнотекстовый поиск. Вариант 11 «Автостоянка». PostgreSQL 17.
-- psql -X -v ON_ERROR_STOP=1 -d parking -f lab10_parking_fts.sql
-- Собственный учебный набор услуг вместо Goodreads (это разрешено заданием).
-- 12 документов для поиска и 20000 искусственных документов для EXPLAIN.
-- Рабочие таблицы public не используются; повторный запуск поддерживается.

-- %% Подготовка собственного набора документов
-- FTS использует LC_CTYPE для перевода в нижний регистр. C/POSIX на macOS
-- не подходит для кириллицы; нужна UTF-8-локаль, например ru_RU.UTF-8.
DO $$
BEGIN
    IF NOT (to_tsvector('russian', 'Электрозарядка') @@
            plainto_tsquery('russian', 'электрозарядка')) THEN
        RAISE EXCEPTION 'LC_CTYPE не нормализует кириллицу: нужна UTF-8-локаль БД'
            USING ERRCODE = '22023';
    END IF;
END;
$$;
BEGIN;
CREATE SCHEMA IF NOT EXISTS lab10;
CREATE TABLE IF NOT EXISTS lab10.documents (
    id integer PRIMARY KEY, title text NOT NULL, description text,
    rating numeric(2,1) NOT NULL CHECK (rating BETWEEN 0 AND 5),
    rating_count integer NOT NULL CHECK (rating_count >= 0),
    search_vector tsvector GENERATED ALWAYS AS (
        setweight(to_tsvector('russian', coalesce(title, '')), 'A') ||
        setweight(to_tsvector('russian', coalesce(description, '')), 'B')
    ) STORED
);
-- Те же строки доступны в data/services.jsonl для потокового импорта Python.
INSERT INTO lab10.documents(id, title, description, rating, rating_count) VALUES
    (1, 'Крытая парковка', 'Хранение легкового автомобиля под крышей. Охрана и видеонаблюдение.', 4.8, 120),
    (2, 'Открытая парковка', 'Хранение автомобиля на открытой площадке. Круглосуточная охрана.', 4.2, 80),
    (3, 'Зарядка электромобиля', 'Электрозарядка на крытой стоянке. Быстрая зарядка аккумулятора.', 4.9, 35),
    (4, 'Мойка автомобиля', 'Ручная мойка кузова и уборка салона легкового автомобиля.', 4.6, 210),
    (5, 'Парковка мотоцикла', 'Крытая стоянка для мотоциклов. Сезонное хранение техники.', 4.7, 25),
    (6, 'Грузовая стоянка', 'Открытая площадка для грузовых автомобилей и автобусов.', 4.3, 60),
    (7, 'Долгосрочное хранение', 'Крытая парковка для автомобиля по месячному договору.', 4.5, 95),
    (8, 'Гостевая парковка', 'Краткосрочное хранение автомобиля с почасовой оплатой.', 4.1, 10),
    (9, 'Крытая зона обслуживания', 'Здесь доступна парковка и сезонная подготовка автомобиля.', 4.0, 0),
    (10, 'Оплата договора', 'Безналичная оплата хранения автомобиля. Квитанция и история платежей.', 4.8, 150),
    (11, 'Абонемент на стоянку', 'Парковка на месяц. Скидка постоянным клиентам.', 4.4, 40),
    (12, 'Информация для посетителей', NULL, 0, 0)
ON CONFLICT (id) DO UPDATE SET title = EXCLUDED.title,
    description = EXCLUDED.description, rating = EXCLUDED.rating,
    rating_count = EXCLUDED.rating_count;
COMMIT;
SELECT count(*) AS documents_loaded FROM lab10.documents;
SELECT id, title, search_vector FROM lab10.documents WHERE id IN (1, 3, 12) ORDER BY id;

-- %% tsvector tsquery и конфигурации
SHOW default_text_search_config;
SELECT to_tsvector('english', 'The cars are searching for parking') AS english,
       to_tsvector('simple', 'The cars are searching for parking') AS simple,
       to_tsvector('russian', 'Автомобили на крытой парковке') AS russian;
SELECT to_tsquery('russian', 'крытая & парковка') AS strict,
       plainto_tsquery('russian', 'крытая парковка') AS plain,
       phraseto_tsquery('russian', 'крытая парковка') AS phrase,
       websearch_to_tsquery('russian', '"крытая парковка" OR зарядка -мойка') AS web;
DO $$
BEGIN
    BEGIN
        PERFORM to_tsquery('russian', 'крытая парковка');
        RAISE EXCEPTION 'Ожидалась ошибка синтаксиса tsquery';
    EXCEPTION WHEN syntax_error THEN
        RAISE NOTICE 'OK: to_tsquery требует оператор между словами (42601)';
    END;
END;
$$;

-- %% Сопоставление AND фразы и префикса
SELECT id, title,
       search_vector @@ plainto_tsquery('russian', 'крытая парковка') AS both_words,
       search_vector @@ phraseto_tsquery('russian', 'крытая парковка') AS adjacent_phrase
FROM lab10.documents ORDER BY id;
SELECT id, title FROM lab10.documents
WHERE search_vector @@ websearch_to_tsquery('russian', 'парковка -открытая') ORDER BY id;
SELECT id, title FROM lab10.documents
WHERE search_vector @@ to_tsquery('russian', 'электро:*') ORDER BY id;
-- LIKE ищет подстроку, FTS нормализует формы слов.
SELECT 'Парковки' ILIKE '%парковка%' AS like_match,
       to_tsvector('russian', 'Парковки') @@ plainto_tsquery('russian', 'парковка') AS fts_match;

-- %% Подготовка отдельного корпуса для сравнения планов
BEGIN;
CREATE TABLE IF NOT EXISTS lab10.benchmark_documents (
    id integer PRIMARY KEY, body text NOT NULL,
    search_vector tsvector GENERATED ALWAYS AS (to_tsvector('russian', body)) STORED
);
-- Удаляем только учебный индекс, чтобы повторить измерение без него.
DROP INDEX IF EXISTS lab10.benchmark_fts_gin;
INSERT INTO lab10.benchmark_documents(id, body)
SELECT n, CASE WHEN n % 1000 = 0
    THEN 'Электрозарядка автомобиля на крытой стоянке. '
    ELSE 'Хранение автомобиля на открытой стоянке. ' END ||
    repeat('Охрана территории и обслуживание посетителей. ', 8) || 'Документ ' || n
FROM generate_series(1, 20000) AS n
ON CONFLICT (id) DO UPDATE SET body = EXCLUDED.body;
COMMIT;
ANALYZE lab10.benchmark_documents;
SELECT count(*) AS benchmark_rows FROM lab10.benchmark_documents;
-- Сохраняем точный набор id до индекса для сравнения после индексации.
DROP TABLE IF EXISTS pg_temp.lab10_before_index;
CREATE TEMP TABLE lab10_before_index AS
SELECT id FROM lab10.benchmark_documents
WHERE search_vector @@ plainto_tsquery('russian', 'электрозарядка');

-- %% План без индекса
-- Одинаковый запрос над сохранённым вектором до и после GIN.
EXPLAIN (ANALYZE, BUFFERS)
SELECT id FROM lab10.benchmark_documents
WHERE search_vector @@ plainto_tsquery('russian', 'электрозарядка');

-- %% Индекс GIN и план с индексом
CREATE INDEX benchmark_fts_gin ON lab10.benchmark_documents USING gin(search_vector);
CREATE INDEX IF NOT EXISTS documents_fts_gin ON lab10.documents USING gin(search_vector);
ANALYZE lab10.benchmark_documents;
EXPLAIN (ANALYZE, BUFFERS)
SELECT id FROM lab10.benchmark_documents
WHERE search_vector @@ plainto_tsquery('russian', 'электрозарядка');
-- enable_seqscan не отключается: решение принимает планировщик.
SELECT count(*) AS matches FROM lab10.benchmark_documents
WHERE search_vector @@ plainto_tsquery('russian', 'электрозарядка');

-- %% Ранжирование с весами заголовка и описания
WITH q AS (SELECT plainto_tsquery('russian', 'крытая парковка') AS query)
SELECT id, title,
       round(ts_rank(search_vector, q.query)::numeric, 6) AS rank,
       round(ts_rank_cd(search_vector, q.query)::numeric, 6) AS cover_rank,
       round(ts_rank(search_vector, q.query, 32)::numeric, 6) AS normalized_rank
FROM lab10.documents CROSS JOIN q
WHERE search_vector @@ q.query ORDER BY rank DESC, id;
-- Вес A заголовка выше B описания. Нормализация 32: rank / (rank + 1).

-- %% Пользовательская релевантность и подсветка
-- Рейтинг и популярность учебные. Максимум вычисляется по текущему корпусу.
WITH q AS (SELECT plainto_tsquery('russian', 'парковка') AS query),
maximum AS (SELECT max(rating_count) AS max_count FROM lab10.documents)
SELECT d.id, d.title,
    round((0.50 * ts_rank(d.search_vector, q.query, 32)
        + 0.25 * d.rating / 5.0
        + 0.25 * COALESCE(ln(d.rating_count + 1.0)
                        / NULLIF(ln(maximum.max_count + 1.0), 0), 0))::numeric, 6) AS score,
    ts_headline('russian', coalesce(d.description, d.title), q.query,
                'StartSel=[, StopSel=], MaxWords=18, MinWords=5') AS snippet
FROM lab10.documents d CROSS JOIN q CROSS JOIN maximum
WHERE d.search_vector @@ q.query ORDER BY score DESC, d.id;

-- %% Проверки индекса морфологии NULL и обновления вектора
BEGIN;
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM lab10_before_index) = 20;
    ASSERT NOT EXISTS (
        (SELECT id FROM lab10_before_index EXCEPT
         SELECT id FROM lab10.benchmark_documents
         WHERE search_vector @@ plainto_tsquery('russian', 'электрозарядка'))
        UNION ALL
        (SELECT id FROM lab10.benchmark_documents
         WHERE search_vector @@ plainto_tsquery('russian', 'электрозарядка')
         EXCEPT SELECT id FROM lab10_before_index)
    );
    ASSERT to_tsvector('russian', 'Парковки') @@ plainto_tsquery('russian', 'парковка');
    ASSERT (SELECT search_vector IS NOT NULL FROM lab10.documents WHERE id = 12);
    -- Документ 9 содержит слова с промежутком: AND истинен, фраза ложна.
    ASSERT (SELECT search_vector @@ plainto_tsquery('russian', 'крытая парковка')
            FROM lab10.documents WHERE id = 9);
    ASSERT NOT (SELECT search_vector @@ phraseto_tsquery('russian', 'крытая парковка')
                FROM lab10.documents WHERE id = 9);
    ASSERT NOT EXISTS (SELECT FROM lab10.documents
        WHERE search_vector @@ plainto_tsquery('russian', 'несуществующееслово'));
    -- FTS не исправляет опечатки и не подбирает смысловые синонимы.
    ASSERT NOT (to_tsvector('russian', 'парковка') @@ plainto_tsquery('russian', 'праковка'));
    ASSERT NOT (to_tsvector('russian', 'автомобиль') @@ plainto_tsquery('russian', 'машина'));
END;
$$;
SAVEPOINT vector_update;
UPDATE lab10.documents SET description = 'Уникальный термин аквапаркинг' WHERE id = 12;
DO $$
BEGIN
    ASSERT EXISTS (SELECT FROM lab10.documents WHERE id = 12
        AND search_vector @@ plainto_tsquery('russian', 'аквапаркинг'));
END;
$$;
ROLLBACK TO SAVEPOINT vector_update;
RELEASE SAVEPOINT vector_update;
COMMIT;
SELECT 'ЛР10: все проверки пройдены' AS result;
