-- 03_queries.sql - аналитические запросы
SET search_path = support;

-- ---------------------------------------------------------------------
-- Запрос 1. CTE + агрегация
-- Задача: топ-5 подкатегорий по доле заявок, закрытых с нарушением SLA.
-- Фактическое время решения (closed_at - created_at) сравнивается
-- с нормативом приоритета (priority.resolution_hours).
-- ---------------------------------------------------------------------
WITH closed_tickets AS (                       -- CTE 1: закрытые заявки + норматив
    SELECT t.ticket_id,
           t.subcategory_code,
           EXTRACT(EPOCH FROM (t.closed_at - t.created_at)) / 3600.0 AS actual_hours,
           p.resolution_hours
    FROM ticket t
    JOIN priority p ON p.priority_id = t.priority_id
    WHERE t.status_id = 6
),
per_subcategory AS (                           -- CTE 2: агрегация по подкатегориям
    SELECT subcategory_code,
           COUNT(*)                                          AS total,
           COUNT(*) FILTER (WHERE actual_hours > resolution_hours) AS breached,
           ROUND(AVG(actual_hours)::numeric, 1)              AS avg_hours
    FROM closed_tickets
    GROUP BY subcategory_code
)
SELECT s.name                                         AS subcategory,
       ps.total,
       ps.breached,
       ROUND(100.0 * ps.breached / ps.total, 1)       AS breach_pct,
       ps.avg_hours
FROM per_subcategory ps
JOIN subcategory s ON s.subcategory_code = ps.subcategory_code
WHERE ps.total >= 30                                -- фильтр по агрегату из CTE
ORDER BY breach_pct DESC, ps.total DESC
LIMIT 5;

-- ---------------------------------------------------------------------
-- Запрос 2. INNER JOIN + LEFT JOIN (7 таблиц)
-- Задача: незакрытые заявки с пользователем, приоритетом, статусом,
-- списком исполнителей и числом эскалаций. Заявки без исполнителей
-- (статус «Новая») и без эскалаций сохраняются благодаря LEFT JOIN.
-- ---------------------------------------------------------------------
SELECT t.ticket_id,
       u.full_name                                   AS requester,
       u.department,
       p.name                                        AS priority,
       st.name                                       AS status,
       COALESCE(string_agg(DISTINCT a.full_name, ', '), '- не назначен -') AS assignees,
       COUNT(DISTINCT e.escalation_id)               AS escalations
FROM ticket t
JOIN app_user u  ON u.user_id     = t.user_id         -- INNER JOIN
JOIN priority p  ON p.priority_id = t.priority_id     -- INNER JOIN
JOIN status st   ON st.status_id  = t.status_id       -- INNER JOIN
LEFT JOIN assignment asg ON asg.ticket_id = t.ticket_id        -- LEFT JOIN
LEFT JOIN assignee a     ON a.assignee_id = asg.assignee_id    -- LEFT JOIN
LEFT JOIN escalation e   ON e.ticket_id   = t.ticket_id        -- LEFT JOIN
WHERE t.status_id <> 6
  AND t.priority_id = 1
GROUP BY t.ticket_id, u.full_name, u.department, p.name, st.name
ORDER BY t.created_at DESC
LIMIT 15;

-- ---------------------------------------------------------------------
-- Запрос 3. Оконные функции
-- Задача: динамика заявок по подкатегориям по месяцам.
--   RANK()       - место подкатегории в месяце по числу заявок
--   LAG()        - число заявок в предыдущем месяце
--   SUM() OVER   - накопительный итог по подкатегории
--   AVG() OVER   - скользящее среднее за 3 месяца
-- ---------------------------------------------------------------------
WITH monthly AS (
    SELECT date_trunc('month', t.created_at)::date AS month,
           s.name                                  AS subcategory,
           COUNT(*)                                AS tickets
    FROM ticket t
    JOIN subcategory s ON s.subcategory_code = t.subcategory_code
    GROUP BY 1, 2
)
SELECT *
FROM (                                   -- окна считаются по всем подкатегориям,
    SELECT month,                        -- фильтр применяется уже снаружи
           subcategory,
           tickets,
           RANK()   OVER (PARTITION BY month ORDER BY tickets DESC)                AS rank_in_month,
           LAG(tickets) OVER (PARTITION BY subcategory ORDER BY month)             AS prev_month,
           tickets - LAG(tickets) OVER (PARTITION BY subcategory ORDER BY month)   AS delta,
           SUM(tickets) OVER (PARTITION BY subcategory ORDER BY month)             AS running_total,
           ROUND(AVG(tickets) OVER (PARTITION BY subcategory ORDER BY month
                                    ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 1)  AS moving_avg_3m
    FROM monthly
) w
WHERE subcategory IN ('VPN', 'Wi-Fi', 'Электронная почта')
ORDER BY subcategory, month;
