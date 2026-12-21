# Счётчик лайков YouTube

Емельянов Владимир Михайлович. Тема 21, курс «Высокие нагрузки на практике», НИУ ВШЭ, 2026.

Система показывает публичное число лайков видео и хранит личную реакцию авторизованного зрителя. Главный сценарий S1 получает общий счётчик. S2 устанавливает лайк, S3 снимает его, S4 получает собственную реакцию с проверкой минимальной версии.

## Документы

- [ДЗ4. Управление трафиком, доставка и наблюдаемость](docs/4-operations.md).
- [Требования, сценарии и исходная нагрузка](docs/1-requirements.md).
- [Архитектура, TRACE, CONTRACTS, LOAD, TRAFFIC, BUDGET, SLO и METRICS](docs/2-architecture.md).
- [Входные данные расчёта в JSON](docs/workload.json).
- [ДЗ3. Развёртывание в AWS, C4 Deployment, Helm и расчёты](docs/3-platform.md).

## Архитектура

`videohost → gateway → counter-service / reaction-service → PostgreSQL / Redis`.

Gateway на Envoy проверяет JWT или mTLS и передаёт один запрос одному сервису. Counter-service на Go проверяет существование видео в PostgreSQL, читает Redis, при промахе получает SQL-снимок суммы лайков. Reaction-service на Go изменяет реакцию, один из 64 shards счётчика и receipt идемпотентности одной транзакцией. Maintenance-worker очищает истёкшие receipt и данные удалённых субъектов.

Очередь не требуется: отдельной асинхронной публикации изменения счётчика нет. Кэш хранится не более двух секунд от времени SQL-снимка. Личная реакция всегда читается с primary. PostgreSQL размещён в двух европейских регионах; успешная запись ждёт durable WAL локальной копии другой зоны и резервного региона. При отсутствии надёжного подтверждения возвращается ошибка, учитываемая в SLO доступности.

Схема контейнеров с ответственностью, технологиями, семью пронумерованными связями и точками измерения находится в отчёте. [Векторная схема](docs/container.svg).

## Спецификации

| Интерфейс | Операции | Файл |
|---|---|---|
| gateway, HTTPS | Все пять операций внешнего интерфейса | [OpenAPI](api/gateway.openapi.yaml) |
| counter-service, HTTP/mTLS | getCount | [OpenAPI](api/counter-service.openapi.yaml) |
| reaction-service, HTTP/mTLS | setLike, removeLike, getReaction, applyLifecycle | [OpenAPI](api/reaction-service.openapi.yaml) |
| PostgreSQL | Таблицы, ключи, индексы и запросы Q1–Q7 | [SQL](db/PostgreSQL.sql) |
| Redis | Ключи, CacheGet, CachePut, Lua, TTL и ошибки | [Команды](db/Redis.md) |

Версия реакции задаётся парой `epoch + sequence`. Для чтения результата собственной записи передаются оба query-параметра `min_epoch` и `min_sequence`. `user_id` не принимается из тела пользовательского запроса. Для записи нужны `Idempotency-Key` и известный `deployment_epoch`; повтор сохраняет исходные параметры и возвращает прежний receipt.

## Нагрузка и SLO

126 млн операций в сутки, в среднем 1 458,333 запроса/с, одновременный пик 16 450 запросов/с на 30 минут. Cache hit публичного счётчика принят равным 99%; проверка существования видео кэшем не снимается. Фоновый lifecycle добавляет 0,1 запроса/с в среднем и 2 в пике. Сводные величины не заменяют подробный расчёт по каждой связи в отчёте.

Целевые p99: S1 250 мс, S2/S3 500 мс, S4 300 мс. Доступность за календарный месяц: S1 99,95%, остальные 99,9%. Отчёт содержит также p50/p95, свежесть, сохранность, RTO/RPO, удаление данных, географию и проверки восстановления.

Это проектные цели. Нагрузочный или аварийный эксперимент в этой работе не выдаётся за проведённый. ДЗ2 описывает архитектуру приложения. ДЗ3 добавляет конфигурации инфраструктуры и развёртывания, которые используют предполагаемые имена образов.

## ДЗ4 — эксплуатация

[Маршруты и балансировка Istio](docs/4-operations.md#mapping) реализуют бюджеты вызовов ДЗ2. [Argo CD](deploy/argocd/) доставляет общий чарт и [мониторинг](monitoring/) в dev и prod. Сценарий S2 «Поставить лайк» проверяется по доступности за календарный месяц и p99 за пять минут.

[Полная проверка из корня](docs/4-operations.md#локальная-проверка) включает проверки ДЗ3, строгую валидацию схем и тесты PromQL.

```bash
python3 -m pip install -r scripts/requirements.txt
python3 scripts/check_operations.py
```

## ДЗ3 — платформа

Исходник [C4 Deployment](docs/diagrams/deployment.drawio) показывает prod в двух европейских регионах AWS. В [infra/terraform](infra/terraform/) находятся сети, EKS, NLB и хранилища. [infra/platform](infra/platform/) устанавливает Istio, Prometheus и metrics-server. Прикладной [чарт](deploy/likes/) использует отдельные values dev и prod. Состав и проверка описаны в [отчёте ДЗ3](docs/3-platform.md#проверки).

```bash
python3 -m pip install -r scripts/requirements.txt
bash scripts/check-platform.sh
```

## Проверка артефактов ДЗ2

```bash
python3 tools/recalculate.py
python3 tools/check_submission.py
```

Первая команда использует только стандартную библиотеку Python. Вторая проверяет арифметику, ссылки и полноту структуры; полная проверка OpenAPI и синтаксиса SQL включается при установке зависимостей:

```bash
python3 -m venv .venv
.venv/bin/python -m pip install -r tools/requirements-check.txt
.venv/bin/python tools/check_submission.py
```

Форма сдачи по объявлению курса: [МТС](https://tabs.mts.ru/share/shrmGPnJ3Jhc9L0wBMhio). В форму передаётся ссылка на PR соответствующего задания.
