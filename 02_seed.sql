-- 02_seed.sql - тестовые данные (справочники + генерация через generate_series)
-- Запускать после 01_ddl.sql. Данные детерминированы (setseed).
SET search_path = support;
SELECT setseed(0.42);

-- ---------------------- Справочники ----------------------------------
INSERT INTO category (category_code, name) VALUES
 ('01','ПО'), ('02','Оборудование'), ('03','Доступ'), ('04','Сеть');

INSERT INTO subcategory (subcategory_code, name, category_code) VALUES
 ('010100','Операционная система','01'),
 ('010200','Прикладное ПО','01'),
 ('010300','Электронная почта','01'),
 ('020100','Компьютеры','02'),
 ('020200','Принтеры и МФУ','02'),
 ('030100','Восстановление пароля','03'),
 ('030200','Предоставление доступа','03'),
 ('040100','Wi-Fi','04'),
 ('040200','VPN','04');

INSERT INTO priority (priority_id, name, response_minutes, resolution_hours) VALUES
 (1,'Критический',  15,  4),
 (2,'Высокий',      30,  8),
 (3,'Средний',     120, 24),
 (4,'Низкий',      480, 72);

INSERT INTO status (status_id, name, description) VALUES
 (1,'Новая','Заявка зарегистрирована, исполнитель не назначен'),
 (2,'Назначена','Исполнитель назначен, работа не начата'),
 (3,'В работе','Заявка находится в обработке'),
 (4,'Эскалирована','Заявка передана на вторую линию'),
 (5,'Решена','Проблема решена, ожидается подтверждение пользователя'),
 (6,'Закрыта','Заявка закрыта, работа завершена');

INSERT INTO support_level (level_id, name, description) VALUES
 (1,'Первая линия','Первичная обработка обращений, типовые решения, консультации'),
 (2,'Вторая линия','Решение сложных технических проблем, требующих компетенций инженеров или разработчиков');

INSERT INTO ticket_type (type_id, name) VALUES (1,'Инцидент'), (2,'Запрос на обслуживание');

-- 6 специалистов первой линии (id 1–6) и 6 второй (id 7–12)
INSERT INTO assignee (full_name, level_id, availability)
SELECT 'Специалист ' || (CASE WHEN g <= 6 THEN 'L1-' ELSE 'L2-' END) || g,
       CASE WHEN g <= 6 THEN 1 ELSE 2 END,
       (ARRAY['доступен','доступен','занят','отсутствует'])[1 + (g % 4)]
FROM generate_series(1, 12) g;

-- ---------------------- Пользователи ---------------------------------
INSERT INTO app_user (full_name, phone, email, department)
SELECT 'Пользователь №' || g,
       format('+7 (9%s) %s-%s-%s', lpad((g % 100)::text,2,'0'),
              lpad((100 + g % 900)::text,3,'0'),
              lpad((g % 100)::text,2,'0'), lpad(((g*7) % 100)::text,2,'0')),
       'user' || g || '@example.com',
       (ARRAY['Бухгалтерия','Продажи','HR','Логистика','ИТ','Маркетинг'])[1 + g % 6]
FROM generate_series(1, 200) g;

-- ---------------------- Заявки (5000 шт.) ----------------------------
-- Распределение статусов: ~12% новые, 12% назначены, 15% в работе,
-- 15% эскалированы, 11% решены, 35% закрыты
INSERT INTO ticket (created_at, description, user_id, subcategory_code,
                    priority_id, type_id, status_id, level_id, resolved_at, closed_at)
SELECT t.created_at,
       'Обращение пользователя, заявка №' || t.g,
       t.user_id, t.sub, t.prio, t.type_id, t.st,
       CASE WHEN t.st IN (4,5,6) THEN 2 ELSE 1 END,
       CASE WHEN t.st IN (5,6) THEN t.created_at + t.hrs * interval '1 hour' END,
       CASE WHEN t.st = 6      THEN t.created_at + (t.hrs + random()*2) * interval '1 hour' END
FROM (
    -- время решения ~ норматив приоритета × (0,3…1,2): часть заявок укладывается в SLA, часть нет
    SELECT b.g, b.created_at, b.user_id, b.sub, b.prio, b.type_id, b.st,
           GREATEST(3, (ARRAY[4, 8, 24, 72])[b.prio] * (0.3 + b.k * 0.9)) AS hrs
    FROM (
        SELECT g,
               timestamp '2026-01-01' + random() * (timestamp '2026-10-25' - timestamp '2026-01-01') AS created_at,
               1 + floor(random()*200)::int AS user_id,
               (ARRAY['010100','010200','010300','020100','020200','030100','030200','040100','040200'])
                   [1 + floor(random()*9)::int] AS sub,
               (ARRAY[1,2,3,3,3,4,4])[1 + floor(random()*7)::int] AS prio,
               CASE WHEN random() < 0.6 THEN 1 ELSE 2 END AS type_id,
               CASE WHEN r < 0.12 THEN 1 WHEN r < 0.24 THEN 2 WHEN r < 0.39 THEN 3
                    WHEN r < 0.54 THEN 4 WHEN r < 0.65 THEN 5 ELSE 6 END AS st,
               random() AS k
        FROM (SELECT g, random() AS r FROM generate_series(1, 5000) g) s
    ) b
) t;

-- ---------------------- Назначения -----------------------------------
-- Исполнитель 1-й линии: все заявки, кроме «Новая»
INSERT INTO assignment (ticket_id, assignee_id, assigned_at)
SELECT ticket_id, 1 + (ticket_id % 6), created_at + interval '20 minutes'
FROM ticket WHERE status_id >= 2;

-- ---------------------- Эскалации (статусы 4, 5, 6 с эскалацией) ------
INSERT INTO escalation (ticket_id, reason, to_level_id, escalated_by, to_assignee_id, escalated_at)
SELECT ticket_id,
       'Требуется вмешательство инженера второй линии',
       2, 1 + (ticket_id % 6), 7 + (ticket_id % 6),
       created_at + interval '2 hours'
FROM ticket
WHERE status_id = 4 OR (status_id IN (5,6) AND ticket_id % 2 = 0);

INSERT INTO assignment (ticket_id, assignee_id, assigned_at)
SELECT ticket_id, to_assignee_id, escalated_at FROM escalation;

-- ---------------------- Комментарии ----------------------------------
INSERT INTO ticket_comment (ticket_id, author_id, body, created_at)
SELECT ticket_id, 1 + (ticket_id % 6), 'Принято в работу, уточняем детали у пользователя',
       created_at + (20 + (ticket_id * 37) % 90) * interval '1 minute'
FROM ticket WHERE status_id >= 3;

INSERT INTO ticket_comment (ticket_id, author_id, body, created_at)
SELECT t.ticket_id, e.to_assignee_id, 'Проблема устранена, описание решения добавлено в карточку',
       t.resolved_at
FROM ticket t JOIN escalation e USING (ticket_id)
WHERE t.status_id IN (5,6);

-- ---------------------- История статусов -----------------------------
INSERT INTO status_history (ticket_id, status_id, changed_at, changed_by)
SELECT ticket_id, 1, created_at, 1 + (ticket_id % 6) FROM ticket;

INSERT INTO status_history (ticket_id, status_id, changed_at, changed_by)
SELECT ticket_id, 2, created_at + interval '20 minutes', 1 + (ticket_id % 6)
FROM ticket WHERE status_id >= 2;

INSERT INTO status_history (ticket_id, status_id, changed_at, changed_by)
SELECT ticket_id, 3, created_at + (20 + (ticket_id * 37) % 90) * interval '1 minute', 1 + (ticket_id % 6)
FROM ticket WHERE status_id >= 3;

INSERT INTO status_history (ticket_id, status_id, changed_at, changed_by)
SELECT e.ticket_id, 4, e.escalated_at, e.escalated_by FROM escalation e;

INSERT INTO status_history (ticket_id, status_id, changed_at, changed_by)
SELECT t.ticket_id, 5, t.resolved_at, COALESCE(e.to_assignee_id, 1 + (t.ticket_id % 6))
FROM ticket t LEFT JOIN escalation e USING (ticket_id)
WHERE t.status_id IN (5,6);

INSERT INTO status_history (ticket_id, status_id, changed_at, changed_by)
SELECT ticket_id, 6, closed_at, 1 + (ticket_id % 6) FROM ticket WHERE status_id = 6;

ANALYZE;
