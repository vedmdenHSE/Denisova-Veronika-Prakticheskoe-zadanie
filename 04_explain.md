# 04. Анализ производительности (EXPLAIN ANALYZE)

**СУБД:** PostgreSQL 16, данные из `02_seed.sql` (5000 заявок, ~6200 назначений, ~1900 эскалаций).
**Анализируемый запрос:** запрос 2 из `03_queries.sql` — «15 последних незакрытых критических заявок с пользователем, статусом, исполнителями и числом эскалаций» (7 таблиц, INNER + LEFT JOIN, `GROUP BY`, `string_agg`).

Команда: `EXPLAIN (ANALYZE, BUFFERS) <запрос>;`

## 1. План исходного запроса

Время выполнения: **≈ 3,5 мс** (три прогона: 3,40 / 3,80 / 3,51 мс).

Ключевые узлы плана (сокращённо):

```
Limit
 └─ Sort (top-N heapsort)  Sort Key: t.created_at DESC
     └─ GroupAggregate  (rows=466)
         └─ Sort  Sort Key: ticket_id, full_name, ..., a.full_name   (rows=609)
             └─ Hash Left Join (assignee)
                 └─ Hash Join (status) → Nested Loop (priority) → Hash Join (app_user)
                     └─ Hash Right Join (escalation)
                         ├─ Seq Scan on escalation   rows=1873
                         └─ Hash Right Join (assignment)
                             ├─ Seq Scan on assignment  rows=6249   ← читается вся таблица
                             └─ Seq Scan on ticket  Filter: status_id <> 6 AND priority_id = 1
                                                     rows=466, Rows Removed by Filter: 4534
Planning Time: 3.754 ms   Execution Time: 3.747 ms   (Buffers: shared hit=173)
```

### Что видно в плане

1. **Seq Scan по `ticket`**: прочитаны все 5000 строк, 4534 отброшены фильтром. Подходящего индекса нет.
2. **Seq Scan по `assignment` и `escalation`**: прочитаны целиком (6249 и 1873 строки), хотя для итоговых 15 заявок нужны единицы строк.
3. **Агрегация и сортировка выполняются над всеми 466 подходящими заявками**, а в результат попадают только 15 (`LIMIT 15`). Сначала `GroupAggregate` с сортировкой по 609 строкам, затем ещё одна сортировка по `created_at`.
4. Справочники (`priority`, `status`, `assignee`) маленькие, их Seq Scan и Hash Join — нормальное поведение, оптимизировать там нечего.

Главная проблема: запрос обрабатывает ~10% таблицы, чтобы вернуть 15 строк. При росте таблицы заявок время будет расти линейно.

## 2. Варианты оптимизации

| № | Вариант | Идея |
|---|---------|------|
| 1 | Частичный составной индекс | `ticket (priority_id, created_at DESC) WHERE status_id <> 6` — только незакрытые заявки, уже отсортированные по дате |
| 2 | Переписывание запроса | Сначала выбрать 15 нужных заявок (`LIMIT` в CTE), и только потом присоединять `assignment`, `escalation`, пользователей |
| 3 | Индексы по FK | Для `assignment` (PK `(ticket_id, assignee_id)`) и `escalation (ticket_id)` индексы уже есть, поэтому после сокращения числа заявок они используются автоматически |
| 4 | Пересмотр структуры (если нагрузка вырастет) | Материализованное представление «очередь заявок» или хранение текущего исполнителя прямо в `ticket`; партиционирование `ticket` по `created_at` |

Реализованы варианты 1–3, вариант 4 описан как направление развития.

### Индекс

```sql
CREATE INDEX idx_ticket_open_prio_created
    ON support.ticket (priority_id, created_at DESC)
    WHERE status_id <> 6;
ANALYZE support.ticket;
```

### Переписанный запрос

```sql
WITH top_tickets AS (            -- сначала отбираем 15 нужных заявок
    SELECT * FROM ticket
    WHERE status_id <> 6 AND priority_id = 1
    ORDER BY created_at DESC
    LIMIT 15
)
SELECT t.ticket_id, u.full_name AS requester, u.department,
       p.name AS priority, st.name AS status,
       COALESCE(string_agg(DISTINCT a.full_name, ', '), '— не назначен —') AS assignees,
       COUNT(DISTINCT e.escalation_id) AS escalations
FROM top_tickets t
JOIN app_user u  ON u.user_id     = t.user_id
JOIN priority p  ON p.priority_id = t.priority_id
JOIN status st   ON st.status_id  = t.status_id
LEFT JOIN assignment asg ON asg.ticket_id = t.ticket_id
LEFT JOIN assignee a     ON a.assignee_id = asg.assignee_id
LEFT JOIN escalation e   ON e.ticket_id   = t.ticket_id
GROUP BY t.ticket_id, t.created_at, u.full_name, u.department, p.name, st.name
ORDER BY t.created_at DESC;
```

Примечание: `t.created_at` пришлось добавить в `GROUP BY`, потому что для CTE PostgreSQL уже не знает, что `ticket_id` — первичный ключ.

## 3. Результаты (по 3 прогона, `Execution Time`)

| Конфигурация | Время, мс | Ускорение |
|---|---|---|
| A. Исходный запрос, без индекса | 3,40 / 3,80 / 3,51 (≈ 3,57) | — |
| B. Исходный запрос + индекс | 3,52 / 3,10 / 3,33 (≈ 3,32) | ≈ 1,1× (в пределах шума) |
| C. Переписанный запрос, без индекса | 0,90 / 0,89 / 0,88 (≈ 0,89) | ≈ 4× |
| D. Переписанный запрос + индекс | 0,49 / 0,42 / 0,45 (≈ 0,45) | **≈ 8×** |

### План варианта D

```
Limit  (actual time=0.304..0.327 rows=15)
 └─ GroupAggregate
     └─ Incremental Sort
         └─ Nested Loop Left Join
             ├─ Nested Loop Left Join
             │   ├─ Nested Loop → Limit
             │   │      └─ Index Scan using idx_ticket_open_prio_created on ticket   rows=15
             │   │      └─ Index Scan using app_user_pkey
             │   └─ Index Scan using idx_escalation_ticket on escalation
             └─ Nested Loop Left Join
                 ├─ Index Only Scan using assignment_pkey on assignment
                 └─ Index Scan using assignee_pkey on assignee
Execution Time: ≈ 0.45 ms   (Buffers: shared hit=161)
```

## 4. Выводы

- **Один только индекс (вариант B) не помог.** Планировщик по-прежнему делал `Seq Scan` по заявкам: в исходном запросе `ORDER BY ... LIMIT` стоит *после* `GROUP BY`, поэтому порядок строк из индекса не используется, а подходящих заявок ~10% таблицы.
- **Главный выигрыш даёт переписывание** (вариант C): `LIMIT` внутри CTE сокращает работу с 466 заявок до 15, и PostgreSQL заменяет Seq Scan по `assignment` и `escalation` на точечные Index Scan.
- **Индекс начинает работать вместе с переписанным запросом** (вариант D): `Index Scan` по частичному индексу отдаёт ровно 15 нужных строк без чтения остальных 4985 и без сортировки (`Rows Removed by Filter` исчезает).
- **Масштаб.** На 5000 строк разница измеряется долями миллисекунды. Это учебный объём: время исходного запроса растёт вместе с таблицей, а у варианта D остаётся почти постоянным (читаются только 15 заявок). На сотнях тысяч заявок разница стала бы на порядки.
- **Цена индекса:** дополнительное место и небольшое замедление `INSERT`/`UPDATE` заявок. Индекс частичный (только незакрытые заявки), поэтому закрытые, которых большинство, его не раздувают.
