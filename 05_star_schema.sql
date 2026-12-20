-- 05_star_schema.sql - аналитическая модель «звезда» (схема dw)
-- Факт: одна строка = одна заявка (accumulating snapshot).
-- Измерения: дата (3 роли), пользователь, категория, приоритет,
--            тип заявки, статус, исполнитель.
-- Запускать после 01_ddl.sql и 02_seed.sql.

DROP SCHEMA IF EXISTS dw CASCADE;
CREATE SCHEMA dw;
SET search_path = dw, support;

-- ---------------------------------------------------------------------
-- Измерения
-- ---------------------------------------------------------------------
CREATE TABLE dim_date (
    date_key     integer  PRIMARY KEY,          -- формат YYYYMMDD
    full_date    date     NOT NULL UNIQUE,
    year         smallint NOT NULL,
    quarter      smallint NOT NULL,
    month        smallint NOT NULL,
    month_name   varchar(10) NOT NULL,
    day_of_month smallint NOT NULL,
    day_of_week  smallint NOT NULL,             -- 1 = понедельник
    is_weekend   boolean  NOT NULL
);

CREATE TABLE dim_user (
    user_key    integer PRIMARY KEY,
    user_id     integer NOT NULL UNIQUE,        -- бизнес-ключ из OLTP
    full_name   varchar(100) NOT NULL,
    department  varchar(100) NOT NULL
);

-- Категория и подкатегория «схлопнуты» в одно измерение (иерархия в одной таблице)
CREATE TABLE dim_category (
    category_key      integer PRIMARY KEY,
    subcategory_code  char(6) NOT NULL UNIQUE,
    subcategory_name  varchar(50) NOT NULL,
    category_code     char(2) NOT NULL,
    category_name     varchar(30) NOT NULL
);

CREATE TABLE dim_priority (
    priority_key      smallint PRIMARY KEY,
    priority_name     varchar(30) NOT NULL,
    response_minutes  integer NOT NULL,
    resolution_hours  integer NOT NULL
);

CREATE TABLE dim_ticket_type (
    type_key   smallint PRIMARY KEY,
    type_name  varchar(30) NOT NULL
);

CREATE TABLE dim_status (
    status_key   smallint PRIMARY KEY,
    status_name  varchar(30) NOT NULL,
    is_final     boolean NOT NULL               -- «Закрыта»
);

CREATE TABLE dim_assignee (
    assignee_key  integer PRIMARY KEY,
    assignee_id   integer NOT NULL UNIQUE,
    full_name     varchar(100) NOT NULL,
    level_name    varchar(30) NOT NULL
);

-- ---------------------------------------------------------------------
-- Таблица фактов
-- ---------------------------------------------------------------------
CREATE TABLE fact_ticket (
    ticket_id              integer PRIMARY KEY,                 -- вырожденное измерение
    created_date_key       integer  NOT NULL REFERENCES dim_date (date_key),
    resolved_date_key      integer  REFERENCES dim_date (date_key),
    closed_date_key        integer  REFERENCES dim_date (date_key),
    user_key               integer  NOT NULL REFERENCES dim_user (user_key),
    category_key           integer  NOT NULL REFERENCES dim_category (category_key),
    priority_key           smallint NOT NULL REFERENCES dim_priority (priority_key),
    type_key               smallint NOT NULL REFERENCES dim_ticket_type (type_key),
    status_key             smallint NOT NULL REFERENCES dim_status (status_key),
    assignee_key           integer  REFERENCES dim_assignee (assignee_key),  -- последний исполнитель
    -- меры
    tickets_cnt            smallint NOT NULL DEFAULT 1,
    resolution_hours       numeric(8,2),       -- closed_at - created_at (только закрытые)
    sla_resolution_hours   integer NOT NULL,   -- норматив
    is_sla_breached        boolean,            -- NULL, пока заявка не закрыта
    first_response_minutes numeric(8,1),       -- до первого комментария
    escalations_cnt        smallint NOT NULL DEFAULT 0,
    comments_cnt           smallint NOT NULL DEFAULT 0
);

CREATE INDEX idx_fact_created  ON fact_ticket (created_date_key);
CREATE INDEX idx_fact_category ON fact_ticket (category_key);
CREATE INDEX idx_fact_priority ON fact_ticket (priority_key);
CREATE INDEX idx_fact_assignee ON fact_ticket (assignee_key);

-- ---------------------------------------------------------------------
-- ETL: наполнение из OLTP-схемы support
-- ---------------------------------------------------------------------
INSERT INTO dim_date
SELECT to_char(d, 'YYYYMMDD')::int, d,
       EXTRACT(year FROM d), EXTRACT(quarter FROM d), EXTRACT(month FROM d),
       (ARRAY['январь','февраль','март','апрель','май','июнь','июль','август',
              'сентябрь','октябрь','ноябрь','декабрь'])[EXTRACT(month FROM d)::int],
       EXTRACT(day FROM d), EXTRACT(isodow FROM d), EXTRACT(isodow FROM d) >= 6
FROM generate_series(date '2026-01-01', date '2026-12-31', interval '1 day') AS g(d);

INSERT INTO dim_user (user_key, user_id, full_name, department)
SELECT user_id, user_id, full_name, department FROM support.app_user;

INSERT INTO dim_category (category_key, subcategory_code, subcategory_name, category_code, category_name)
SELECT row_number() OVER (ORDER BY s.subcategory_code),
       s.subcategory_code, s.name, c.category_code, c.name
FROM support.subcategory s JOIN support.category c USING (category_code);

INSERT INTO dim_priority
SELECT priority_id, name, response_minutes, resolution_hours FROM support.priority;

INSERT INTO dim_ticket_type SELECT type_id, name FROM support.ticket_type;

INSERT INTO dim_status SELECT status_id, name, status_id = 6 FROM support.status;

INSERT INTO dim_assignee (assignee_key, assignee_id, full_name, level_name)
SELECT a.assignee_id, a.assignee_id, a.full_name, l.name
FROM support.assignee a JOIN support.support_level l USING (level_id);

INSERT INTO fact_ticket
SELECT t.ticket_id,
       to_char(t.created_at,  'YYYYMMDD')::int,
       to_char(t.resolved_at, 'YYYYMMDD')::int,
       to_char(t.closed_at,   'YYYYMMDD')::int,
       t.user_id,
       dc.category_key,
       t.priority_id,
       t.type_id,
       t.status_id,
       last_asg.assignee_id,
       1,
       ROUND((EXTRACT(EPOCH FROM (t.closed_at - t.created_at)) / 3600)::numeric, 2),
       p.resolution_hours,
       CASE WHEN t.closed_at IS NULL THEN NULL
            ELSE EXTRACT(EPOCH FROM (t.closed_at - t.created_at)) / 3600 > p.resolution_hours END,
       ROUND((EXTRACT(EPOCH FROM (fc.first_comment - t.created_at)) / 60)::numeric, 1),
       COALESCE(esc.cnt, 0),
       COALESCE(cm.cnt, 0)
FROM support.ticket t
JOIN support.priority p     ON p.priority_id = t.priority_id
JOIN dim_category dc        ON dc.subcategory_code = t.subcategory_code
LEFT JOIN LATERAL (SELECT assignee_id FROM support.assignment a
                   WHERE a.ticket_id = t.ticket_id
                   ORDER BY assigned_at DESC LIMIT 1) last_asg ON true
LEFT JOIN LATERAL (SELECT MIN(created_at) AS first_comment, COUNT(*) AS cnt
                   FROM support.ticket_comment c WHERE c.ticket_id = t.ticket_id) fc
          ON true
LEFT JOIN LATERAL (SELECT COUNT(*) AS cnt FROM support.escalation e
                   WHERE e.ticket_id = t.ticket_id) esc ON true
LEFT JOIN LATERAL (SELECT COUNT(*) AS cnt FROM support.ticket_comment c
                   WHERE c.ticket_id = t.ticket_id) cm ON true;

ANALYZE;

-- ---------------------------------------------------------------------
-- Аналитические запросы по звезде
-- ---------------------------------------------------------------------

-- A. Доля нарушений SLA по приоритетам и кварталам (с итогами ROLLUP)
SELECT COALESCE(d.year::text || ' Q' || d.quarter, 'ИТОГО')  AS period,
       COALESCE(p.priority_name, 'все приоритеты')          AS priority,
       COUNT(*)                                             AS closed_tickets,
       ROUND(100.0 * COUNT(*) FILTER (WHERE f.is_sla_breached) / COUNT(*), 1) AS breach_pct,
       ROUND(AVG(f.resolution_hours), 1)                    AS avg_hours
FROM fact_ticket f
JOIN dim_date d     ON d.date_key     = f.created_date_key
JOIN dim_priority p ON p.priority_key = f.priority_key
WHERE f.status_key = 6
GROUP BY ROLLUP ((d.year, d.quarter), p.priority_name)
ORDER BY d.year, d.quarter, p.priority_name;

-- B. Заявки и среднее время реакции по категориям и линиям поддержки
SELECT c.category_name, a.level_name,
       COUNT(*)                          AS tickets,
       SUM(f.escalations_cnt)            AS escalations,
       ROUND(AVG(f.first_response_minutes), 1) AS avg_first_response_min
FROM fact_ticket f
JOIN dim_category c ON c.category_key = f.category_key
JOIN dim_assignee a ON a.assignee_key = f.assignee_key
GROUP BY c.category_name, a.level_name
ORDER BY c.category_name, a.level_name;

-- C. Нагрузка по дням недели: будни против выходных
SELECT CASE WHEN d.is_weekend THEN 'выходные' ELSE 'будни' END AS day_type,
       COUNT(*) AS tickets,
       ROUND(COUNT(*)::numeric / COUNT(DISTINCT d.date_key), 1) AS tickets_per_day
FROM fact_ticket f
JOIN dim_date d ON d.date_key = f.created_date_key
GROUP BY d.is_weekend;
