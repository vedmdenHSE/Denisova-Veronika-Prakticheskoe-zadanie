# 05. Аналитическая модель «звезда»

Реализация: `05_star_schema.sql` (схема `dw`, наполняется из OLTP-схемы `support`).

## Факт и измерения

**Факт-таблица `fact_ticket`.** Зерно: одна строка = одна заявка (накопительный снимок, строка обновляется по ходу жизненного цикла: создана → решена → закрыта).

| Измерение | Откуда | Примечание |
|---|---|---|
| `dim_date` | генерируется | используется в трёх ролях: дата создания, решения, закрытия |
| `dim_user` | `app_user` | пользователь и его подразделение |
| `dim_category` | `category` + `subcategory` | иерархия «схлопнута» в одну таблицу, это и делает модель звездой, а не снежинкой |
| `dim_priority` | `priority` | вместе с нормативами SLA |
| `dim_ticket_type` | `ticket_type` | инцидент / запрос |
| `dim_status` | `status` | текущий статус заявки |
| `dim_assignee` | `assignee` + `support_level` | последний назначенный исполнитель и его линия |

**Меры:** `tickets_cnt`, `resolution_hours`, `sla_resolution_hours`, `is_sla_breached`, `first_response_minutes`, `escalations_cnt`, `comments_cnt`. Атрибут `ticket_id` хранится как вырожденное измерение.

## Диаграмма

```mermaid
erDiagram
    fact_ticket }o--|| dim_date : "created / resolved / closed"
    fact_ticket }o--|| dim_user : user_key
    fact_ticket }o--|| dim_category : category_key
    fact_ticket }o--|| dim_priority : priority_key
    fact_ticket }o--|| dim_ticket_type : type_key
    fact_ticket }o--|| dim_status : status_key
    fact_ticket }o--o| dim_assignee : assignee_key

    fact_ticket {
        int ticket_id PK
        int created_date_key FK
        int resolved_date_key FK
        int closed_date_key FK
        int user_key FK
        int category_key FK
        smallint priority_key FK
        smallint type_key FK
        smallint status_key FK
        int assignee_key FK
        smallint tickets_cnt
        numeric resolution_hours
        int sla_resolution_hours
        boolean is_sla_breached
        numeric first_response_minutes
        smallint escalations_cnt
        smallint comments_cnt
    }
    dim_date {
        int date_key PK
        date full_date
        smallint year
        smallint quarter
        smallint month
        varchar month_name
        smallint day_of_week
        boolean is_weekend
    }
    dim_user {
        int user_key PK
        int user_id
        varchar full_name
        varchar department
    }
    dim_category {
        int category_key PK
        char subcategory_code
        varchar subcategory_name
        char category_code
        varchar category_name
    }
    dim_priority {
        smallint priority_key PK
        varchar priority_name
        int response_minutes
        int resolution_hours
    }
    dim_ticket_type {
        smallint type_key PK
        varchar type_name
    }
    dim_status {
        smallint status_key PK
        varchar status_name
        boolean is_final
    }
    dim_assignee {
        int assignee_key PK
        int assignee_id
        varchar full_name
        varchar level_name
    }
```

## Почему звезда, а не снежинка

В OLTP-схеме категория и подкатегория лежат в двух таблицах. В хранилище они объединены в `dim_category`: дублирование названия категории допустимо, зато аналитические запросы делают на один JOIN меньше. Остальные измерения плоские и так.

## Аналитические запросы

В конце `05_star_schema.sql` три запроса по звезде:
- **A.** Доля нарушений SLA и среднее время решения по кварталам и приоритетам с итогами (`GROUP BY ROLLUP`).
- **B.** Заявки, эскалации и среднее время первой реакции по категориям и линиям поддержки.
- **C.** Нагрузка в будни и выходные (через `dim_date.is_weekend`).
