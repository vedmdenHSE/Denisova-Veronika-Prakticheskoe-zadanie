-- Система учёта заявок в технической поддержке (PostgreSQL 12+)
-- 01_ddl.sql - схема БД в 3НФ: таблицы, ключи, ограничения, индексы

DROP SCHEMA IF EXISTS support CASCADE;
CREATE SCHEMA support;
SET search_path = support;

-- ---------------------------------------------------------------------
-- Справочники
-- ---------------------------------------------------------------------

-- Пользователи (те, кто обращается в поддержку)
CREATE TABLE app_user (
    user_id     integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    full_name   varchar(100) NOT NULL,
    phone       varchar(18)  NOT NULL,
    email       varchar(50),
    department  varchar(100) NOT NULL,
    CONSTRAINT chk_user_phone CHECK (phone ~ '^\+7 \(\d{3}\) \d{3}-\d{2}-\d{2}$'),
    CONSTRAINT chk_user_email CHECK (email IS NULL OR email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
    CONSTRAINT uq_user_email  UNIQUE (email)
);

-- Категории (1-й уровень иерархии)
CREATE TABLE category (
    category_code char(2)     PRIMARY KEY,
    name          varchar(30) NOT NULL UNIQUE,
    CONSTRAINT chk_category_code CHECK (category_code ~ '^\d{2}$')
);

-- Подкатегории (2-й уровень): код = код категории + 2 цифры + «00»
CREATE TABLE subcategory (
    subcategory_code char(6)     PRIMARY KEY,
    name             varchar(50) NOT NULL,
    category_code    char(2)     NOT NULL REFERENCES category (category_code),
    CONSTRAINT chk_subcategory_code   CHECK (subcategory_code ~ '^\d{6}$'),
    CONSTRAINT chk_subcategory_prefix CHECK (left(subcategory_code, 2) = category_code),
    CONSTRAINT uq_subcategory_name    UNIQUE (category_code, name)
);

-- Приоритеты вместе с нормативами SLA (1 - критический, 4 - низкий)
CREATE TABLE priority (
    priority_id       smallint    PRIMARY KEY,
    name              varchar(30) NOT NULL UNIQUE,
    response_minutes  integer     NOT NULL,  -- время реакции, минуты
    resolution_hours  integer     NOT NULL,  -- время решения, часы
    CONSTRAINT chk_priority_id   CHECK (priority_id BETWEEN 1 AND 4),
    CONSTRAINT chk_priority_resp CHECK (response_minutes > 0),
    CONSTRAINT chk_priority_res  CHECK (resolution_hours > 0)
);

-- Статусы жизненного цикла заявки
CREATE TABLE status (
    status_id    smallint     PRIMARY KEY,
    name         varchar(30)  NOT NULL UNIQUE,
    description  varchar(200) NOT NULL,
    CONSTRAINT chk_status_id CHECK (status_id BETWEEN 1 AND 6)
);

-- Уровни (линии) поддержки
CREATE TABLE support_level (
    level_id     smallint     PRIMARY KEY,
    name         varchar(30)  NOT NULL UNIQUE,
    description  varchar(200) NOT NULL,
    CONSTRAINT chk_level_id CHECK (level_id IN (1, 2))
);

-- Тип заявки (инцидент / запрос на обслуживание)
CREATE TABLE ticket_type (
    type_id  smallint    PRIMARY KEY,
    name     varchar(30) NOT NULL UNIQUE
);

-- Исполнители (специалисты поддержки)
CREATE TABLE assignee (
    assignee_id   integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    full_name     varchar(100) NOT NULL,
    level_id      smallint     NOT NULL REFERENCES support_level (level_id),
    availability  varchar(15)  NOT NULL DEFAULT 'доступен',
    CONSTRAINT chk_assignee_availability
        CHECK (availability IN ('доступен', 'занят', 'отсутствует'))
);

-- ---------------------------------------------------------------------
-- Основные сущности
-- ---------------------------------------------------------------------

-- Заявка
CREATE TABLE ticket (
    ticket_id         integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    created_at        timestamp    NOT NULL DEFAULT now(),
    description       varchar(500) NOT NULL,
    user_id           integer      NOT NULL REFERENCES app_user (user_id),
    subcategory_code  char(6)      NOT NULL REFERENCES subcategory (subcategory_code),
    priority_id       smallint     NOT NULL REFERENCES priority (priority_id),
    type_id           smallint     NOT NULL REFERENCES ticket_type (type_id),
    status_id         smallint     NOT NULL DEFAULT 1 REFERENCES status (status_id),
    level_id          smallint     NOT NULL DEFAULT 1 REFERENCES support_level (level_id),
    resolved_at       timestamp,
    closed_at         timestamp,
    CONSTRAINT chk_ticket_description CHECK (length(btrim(description)) > 0),
    CONSTRAINT chk_ticket_resolved    CHECK (resolved_at IS NULL OR resolved_at >= created_at),
    CONSTRAINT chk_ticket_closed      CHECK (closed_at   IS NULL OR closed_at   >= created_at),
    CONSTRAINT chk_ticket_order       CHECK (closed_at IS NULL OR resolved_at IS NULL OR closed_at >= resolved_at),
    -- закрытая заявка обязана иметь дату закрытия, незакрытая - не иметь
    CONSTRAINT chk_ticket_closed_status CHECK ((status_id = 6) = (closed_at IS NOT NULL))
);

-- Назначение исполнителя на заявку (связь M:N)
CREATE TABLE assignment (
    ticket_id    integer   NOT NULL REFERENCES ticket (ticket_id) ON DELETE CASCADE,
    assignee_id  integer   NOT NULL REFERENCES assignee (assignee_id),
    assigned_at  timestamp NOT NULL DEFAULT now(),
    PRIMARY KEY (ticket_id, assignee_id)
);

-- Комментарии к заявке
CREATE TABLE ticket_comment (
    comment_id  integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    ticket_id   integer   NOT NULL REFERENCES ticket (ticket_id) ON DELETE CASCADE,
    author_id   integer   NOT NULL REFERENCES assignee (assignee_id),
    body        varchar(1000) NOT NULL,
    created_at  timestamp NOT NULL DEFAULT now(),
    CONSTRAINT chk_comment_body CHECK (length(btrim(body)) > 0)
);

-- Эскалации (передача с 1-й линии на 2-ю)
CREATE TABLE escalation (
    escalation_id   integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    ticket_id       integer      NOT NULL REFERENCES ticket (ticket_id) ON DELETE CASCADE,
    reason          varchar(500) NOT NULL,
    to_level_id     smallint     NOT NULL REFERENCES support_level (level_id),
    escalated_by    integer      NOT NULL REFERENCES assignee (assignee_id),
    to_assignee_id  integer      NOT NULL REFERENCES assignee (assignee_id),
    escalated_at    timestamp    NOT NULL DEFAULT now(),
    CONSTRAINT chk_escalation_reason CHECK (length(btrim(reason)) > 0),
    CONSTRAINT chk_escalation_people CHECK (escalated_by <> to_assignee_id)
);

-- История статусов (темпоральная таблица)
CREATE TABLE status_history (
    history_id  integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    ticket_id   integer   NOT NULL REFERENCES ticket (ticket_id) ON DELETE CASCADE,
    status_id   smallint  NOT NULL REFERENCES status (status_id),
    changed_at  timestamp NOT NULL DEFAULT now(),
    changed_by  integer   NOT NULL REFERENCES assignee (assignee_id),
    CONSTRAINT uq_status_history UNIQUE (ticket_id, status_id, changed_at)
);

-- ---------------------------------------------------------------------
-- Индексы по внешним ключам (PostgreSQL не создаёт их автоматически)
-- Индексы для оптимизации запросов добавляются отдельно (см. 04_explain.md)
-- ---------------------------------------------------------------------
CREATE INDEX idx_subcategory_category ON subcategory (category_code);
CREATE INDEX idx_assignee_level       ON assignee (level_id);
CREATE INDEX idx_assignment_assignee  ON assignment (assignee_id);
CREATE INDEX idx_comment_ticket       ON ticket_comment (ticket_id);
CREATE INDEX idx_escalation_ticket    ON escalation (ticket_id);
CREATE INDEX idx_history_ticket       ON status_history (ticket_id);
