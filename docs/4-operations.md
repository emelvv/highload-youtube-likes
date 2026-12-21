# ДЗ4. Счётчик лайков YouTube

Емельянов Владимир Михайлович · тема 21 · «Высокие нагрузки на практике», НИУ ВШЭ, 2026.

Когда зритель [ставит лайк](1-requirements.md#s2-поставить-лайк), видеохост отправляет `PUT /v1/videos/{video_id}/like`. Входной шлюз Istio завершает TLS и даёт прикладному gateway 500 мс на ответ. Gateway выделяет 440 мс на вызов reaction-service. Из них 350 мс отведено на транзакцию Q3 с подтверждением записи. Если ответ потерян, шлюзы не повторяют запись. Клиент может отдельным запросом с тем же ключом получить исходный результат.

[Маршруты](#mapping) · [Балансировка](#pool) · [Доставка](#доставка-через-argo-cd) · [Сбор](#scrape) · [Цели и алерты](#sli) · [Проверка](#локальная-проверка)

## MAPPING

Основа расчёта — [CONTRACTS](2-architecture.md#4-contracts) и [BUDGET](2-architecture.md#7-budget). В колонке `b / t / n / p` приведены бюджет связи и таймаут попытки в мс, число попыток и пауза в мс. Внешний таймаут охватывает вложенный вызов. Например, у S2 собственная работа gateway и запрос к backend занимают по плану 20 + 440 = 460 мс из 500 мс.

| Связь | Операция и идемпотентность | b / t / n / p | VirtualService → маршрут | timeout | retries |
|---|---|---|---|---|---|
| 1a | getCount, да, чтение | 250 / 250 / 1 / 0 | `likes-public` → `get-count` | 250ms | `attempts: 0` |
| 1b | setLike, да, ключ и квитанция | 500 / 500 / 1 / 0 | `likes-public` → `set-like` | 500ms | `attempts: 0` |
| 1c | removeLike, да, ключ и квитанция | 500 / 500 / 1 / 0 | `likes-public` → `remove-like` | 500ms | `attempts: 0` |
| 1d | getReaction, да, чтение | 300 / 300 / 1 / 0 | `likes-public` → `get-reaction` | 300ms | `attempts: 0` |
| 1e | applyLifecycle, да, UUID и версия | 1000 / 1000 / 1 / 0 | `likes-lifecycle` → `tls[0]`, SNI lifecycle | 1000 мс на концах TLS | 0, без HTTP-повторов в L4 |
| 2 | getCount, да, чтение | 220 / 220 / 1 / 0 | `likes-counter-service` → `get-count` | 220ms | `attempts: 0` |
| 3a | setLike, да, исходный ключ | 440 / 440 / 1 / 0 | `likes-reaction-service` → `set-like` | 440ms | `attempts: 0` |
| 3b | removeLike, да, исходный ключ | 440 / 440 / 1 / 0 | `likes-reaction-service` → `remove-like` | 440ms | `attempts: 0` |
| 3c | getReaction, да, чтение | 260 / 260 / 1 / 0 | `likes-reaction-service` → `get-reaction` | 260ms | `attempts: 0` |
| 3d | applyLifecycle, да, UUID и версия | 900 / 900 / 1 / 0 | `likes-reaction-service` → `apply-lifecycle` | 900ms | `attempts: 0` |

**Вход.** В обоих окружениях [Gateway](../deploy/likes/templates/edge.yaml) `istio-ingress/likes-edge` выбирает поды `istio=ingressgateway` из [платформы ДЗ3](3-platform.md#развёртывание). [Публичный VirtualService](../deploy/likes/templates/istio.yaml) направляет запросы на `likes-gateway.likes.svc.cluster.local:8080`. [Внутренние маршруты](../deploy/likes/templates/backends.yaml) действуют на `mesh` и ведут к соответствующим Service на 8080. [Общий шаблон](../deploy/likes/templates/_helpers.tpl) различает метод и точный путь из [OpenAPI](../api/gateway.openapi.yaml), включая PUT и DELETE по одному адресу.

**Особенность 1e.** Видеохост предъявляет клиентский сертификат самому приложению. Второй SNI на 443 использует `PASSTHROUGH` до `likes-gateway:8443`. У [TLSRoute](https://istio.io/latest/docs/reference/config/networking/virtual-service/#TLSRoute) нет HTTP-полей `name`, `timeout` и `retries`. Поэтому маршрут обозначен индексом и SNI. Секунду отсчитывают клиент и обработчик `lifecycle.requestTimeoutMs`. После проверки сертификата и JWT со scope `lifecycle` gateway отправляет один HTTP POST по 3d с таймаутом 900 мс. Публичный маршрут этот путь не принимает.

**Повторы и доступ.** Одна попытка в [конфигурации клиентов](../deploy/likes/templates/configmap.yaml) означает ноль дополнительных запросов. Явное `retries.attempts: 0` на всех девяти HTTP-маршрутах отключает [стандартные повторы Istio](https://istio.io/latest/docs/reference/config/networking/virtual-service/#HTTPRetry). Поэтому `perTryTimeout`, `retryOn` и `backoff` не задаются. У 429 клиент учитывает Retry-After. Новый запрос после неопределённого исхода S2/S3 обязан сохранить ключ, тело, пользователя и epoch в пределах 24 ч. `PeerAuthentication` требует `STRICT`, DestinationRule задают `ISTIO_MUTUAL`, в том числе для внешнего слоя соединения 1e. AuthorizationPolicy разрешает вход на gateway только сервисному аккаунту ingress, а на backend — только аккаунту gateway. У worker входящих бизнес-вызовов нет.

**Вне mesh.** У PostgreSQL и Redis собственные TLS-соединения. В том же ConfigMap в `postgres.timeoutMs` заданы 4a/Q1 = 60, 4b/Q2 = 100, 5a/Q3 = 350, 5b/Q4 = 200, 5c/Q5 = 800, 7a/Q6 и 7b/Q7 по 1000 мс. У Q3 ожидание блокировки ограничено 50 мс, SQL — 300 мс. В `redis.timeoutMs` заданы 6a/CacheGet = 10 и 6b/CachePut = 50 мс. Все клиенты делают одну попытку. Ошибка чтения кэша ведёт к Q2, сбой записи после ответа пропускается, Q6/Q7 ждут следующего цикла. Это заданный в ДЗ3 контракт конфигурации будущих образов.

## POOL

[DestinationRule likes-counter-service](../deploy/likes/templates/backends.yaml) ограничивает работу каждого вызывающего Envoy. Из [LOAD](2-architecture.md#5-load) и [размещения после отказа зоны](3-platform.md#nodes--размещение) получаем оценку для шести оставшихся gateway. При равномерном распределении `12 000 / 6 × 0,220 = 440` одновременных запросов на gateway, даже если каждый занимает весь бюджет связи 2. Лимит 768 даёт запас примерно 75% на перекос и служебные задержки. Это оценка спроса при пике, без гарантий равномерности.

| Поле в `trafficPolicy` | Значение | Влияние на запросы |
|---|---|---|
| `loadBalancer.simple` | `LEAST_REQUEST` | При равных весах Envoy предпочитает менее занятый из случайно выбранных экземпляров. Медленная реплика получает меньше новых запросов. |
| `connectionPool.tcp.maxConnections` | dev 64, prod 768 | Ограничивает открытые соединения одного прокси к upstream-кластеру. При исчерпании пула запрос ждёт доступного соединения в пределах своего таймаута. |
| `connectionPool.http.http1MaxPendingRequests` и `http2MaxRequests` | dev 16 и 64, prod 64 и 768 | Ограничены ожидание свободного соединения и число активных запросов. При переполнении прокси возвращает 503 без повтора. |
| `outlierDetection.consecutive5xxErrors`, `interval`, `baseEjectionTime`, `maxEjectionPercent` | 5, 5s, 30s, dev 100%, prod 25% | После пяти 5xx подряд экземпляр исключается из выбора. Первое исключение длится около 30 с, повторное дольше. Период проверки 5 с. В prod при 12 репликах лимит соответствует трём. В dev при исключении единственного пода возможен 503. |

Параметры взяты из [dev](../deploy/values-dev.yaml) и [prod](../deploy/values-prod.yaml). [Описание порогов Istio](https://istio.io/latest/docs/reference/config/networking/destination-rule/#OutlierDetection). Канареечного релиза нет. Резерв ДЗ3 оставлен под обновление Deployment.

## Доставка через Argo CD

В каждом кластере работает свой Argo CD в `argocd`. Адрес `https://kubernetes.default.svc` означает его локальный API. В кластере разработки используются [проекты](../deploy/argocd/dev/projects.yaml) и [приложения dev](../deploy/argocd/dev/applications.yaml). В основном и резервном регионах независимо применяются [проекты](../deploy/argocd/prod/projects.yaml) и [приложения prod](../deploy/argocd/prod/applications.yaml). Пространства имён и CRD подготовлены [OpenTofu](../infra/platform/). Сначала регистрируются AppProject, затем Application.

У каждого приложения отдельный проект, один репозиторий `emelvv/highload-youtube-likes` и одно разрешённое пространство имён. Проекты запрещают кластерные ресурсы. Секреты, Namespace и RBAC в списки разрешений не входят.

1. `likes-edge` рендерит [общий чарт](../deploy/likes/) с `scope=edge` в `istio-ingress`. Доступны только Gateway и Telemetry.
2. `likes` использует тот же чарт с `scope=apps` в `likes`. Разрешены Deployment, Service, ServiceAccount, ConfigMap, VirtualService, DestinationRule, AuthorizationPolicy и PeerAuthentication. В prod добавлены PodDisruptionBudget и HorizontalPodAutoscaler. Обе установки берут один файл `../values-<окружение>.yaml` относительно чарта. Имена релизов совпадают с именами Application. Режим `scope=all` нужен только для совокупной локальной проверки.
3. `likes-monitoring` читает [monitoring/](../monitoring/) как каталог и применяет только `scrape/*.yaml` и `rules/*.yaml` в `monitoring`. В Git лежат PodMonitor и PrometheusRule. Обычный файл правил извлекается только для promtool вне каталога доставки.

Все три источника отслеживают `hw4-operations`. В dev автоматическая синхронизация исправляет отклонения и удаляет устаревшие объекты после успешного обновления. Пустая выборка не разрешает массовое удаление. В prod оператор синхронизирует все три приложения с одним проверенным SHA, сначала в резервном регионе, затем в основном. Отдельно проверяет список удалений и при необходимости выбирает prune. Автоматические prune и self-heal отключены, чтобы сохранить экстренные правки до разбора. Порядок при первом запуске — мониторинг, приложения, вход. При откате выбирается предыдущий согласованный SHA.

[HPA](../deploy/likes/templates/hpa.yaml) регулирует от 12 до 15 подов counter-service в prod по целевой загрузке CPU контейнера `app` 70%. При активном HPA [Deployment](../deploy/likes/templates/deployment.yaml) опускает `spec.replicas`. Argo CD игнорирует `/spec/replicas` только у `likes/likes-counter-service` и [сохраняет значение HPA при синхронизации](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/#respect-ignore-differences-configs). В dev остаётся одна реплика под управлением Git.

## SCRAPE

Платформенный Prometheus в [dev](../infra/platform/monitoring-values-dev.yaml) и [prod](../infra/platform/monitoring-values-prod.yaml) выбирает PodMonitor и PrometheusRule с `release=monitoring` в пространстве с меткой `kubernetes.io/metadata.name=monitoring`. [Два PodMonitor](../monitoring/scrape/pods.yaml) ищут целевые поды в `istio-ingress` и `likes`. У всех четырёх прикладных подов обязательны `app.kubernetes.io/part-of=likes` и `app.kubernetes.io/instance=likes`. В таблице `component` означает ещё одну метку `app.kubernetes.io/component`.

| Источник | Вид и имя ресурса | Селектор пода | Порт | Путь | interval |
|---|---|---|---|---|---|
| Входной шлюз Istio, Envoy | PodMonitor `likes-ingress` | `istio=ingressgateway` | `http-envoy-prom`, 15090 | `/stats/prometheus` | 15s |
| Прикладной gateway и его istio-proxy | PodMonitor `likes-merged` | `component=gateway` | `admin` → 15020 | `/stats/prometheus` | 15s |
| Counter-service и его istio-proxy | PodMonitor `likes-merged` | `component=counter-service` | `admin` → 15020 | `/stats/prometheus` | 15s |
| Reaction-service и его istio-proxy | PodMonitor `likes-merged` | `component=reaction-service` | `admin` → 15020 | `/stats/prometheus` | 15s |
| Maintenance-worker и его istio-proxy | PodMonitor `likes-merged` | `component=maintenance-worker` | `admin` → 15020 | `/stats/prometheus` | 15s |

**Доступ и устранение дублей.** При инъекции Istio учитывает аннотации `9091/metrics` и `prometheus.istio.io/merge-metrics=true`. Агент получает метрики приложения по loopback и [объединяет их с метриками прокси](https://istio.io/latest/docs/ops/integrations/prometheus/#option-1-metrics-merging). PodMonitor выбирает единственный объявленный порт `admin`, проверяет, что после инъекции аннотация порта равна 15020, и заменяет `:9091` в адресе цели на `:15020`. На 9091 сетевого запроса от Prometheus нет. При отсутствии инъекции такая цель отбрасывается.

Служебные порты агента 15020 и Envoy 15090 доступны Prometheus по HTTP вне перехвата входящего прикладного трафика. Режим STRICT сохраняется на всех портах приложений. При сетевой изоляции нужен доступ из `monitoring` к этим двум служебным портам. У входного шлюза опрашивается только 15090. У прикладного пода опрашивается только объединённый endpoint. Из обоих values удалено прежнее задание `likes-apps-merged`. ServiceMonitor платформы обслуживают собственные компоненты. У каждой реплики Prometheus независимая TSDB, их выборки не суммируются.

Самый короткий `rate` смотрит на 1 минуту. Интервал 15 с даёт 60 / 15 = 4 измерения при штатном сборе, за 5 минут их 20. Таймаут сбора — 5 с. Временный пропуск может уменьшить число точек. Отдельных очередей и потребителей очередей в [архитектуре](2-architecture.md#2-c4-container) нет, фоновый обработчик Q6/Q7 включён.

## SLI

Выбран S2 «Поставить лайк». Вместо проектных метрик M1 из [METRICS](2-architecture.md#9-metrics-и-источники) использованы [метрики входного шлюза](https://istio.io/latest/docs/reference/config/metrics/) `istio_requests_total` и `istio_request_duration_milliseconds_bucket`. [Telemetry likes-scenario](../deploy/likes/templates/edge.yaml) добавляет к счётчику и гистограмме `scenario="S2"` только при PUT и совпадении `request.url_path` с `^/v1/videos/[A-Za-z0-9_-]{11}/like$`. [Этот атрибут](https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/advanced/attributes#request-attributes) исключает строку запроса. Для остальных операций метка равна `other`. Значения идентификаторов в метки не попадают. Фильтры `scrape_source="likes-ingress"` и `reporter="source"` отсекают метрики прикладных прокси.

| НФТ ДЗ1 | SLO и окно из ДЗ2 | Бюджет ошибок | Ряд за полное окно и файл | Бакет | Алерт | Окна и порог | severity |
|---|---|---|---|---|---|---|---|
| [Доступность S2](1-requirements.md#доступность-и-поведение-при-сбоях), корректный ответ за ≤1000 мс | A-S2, ≥99,9% за календарный месяц | 0,1%, 150 000 из 150 млн за 30 суток, 155 000 из 155 млн за 31 | [`likes:s2_availability:calendar_month`](../monitoring/rules/s2.yaml) | — | `LikesS2AvailabilityFastBurn` | 1 ч и 5 мин, в обоих >14,4×, доля плохих >1,44% | page |
| [Задержка S2](1-requirements.md#требования-к-задержке), p99 ≤500 мс | L-S2-99, ≥99% успешных за ≤500 мс в каждом окне 5 мин | 1%, до 3600 из 360 000 при полном успехе на пике за 5 мин, планово 1,5 млн из 150 млн за 30 суток | [`likes:s2_latency:good_ratio5m`](../monitoring/rules/s2.yaml) | `le=500` мс | `LikesS2LatencyFastBurn` | 5 мин и 1 мин, в обоих >2×, доля медленных >2% | page |

**Доступность.** Знаменатель — запросы S2 за вычетом клиентских ошибок 400, 401, 403, 404, 409 и 410 из контракта. Перегрузка 429, 5xx и разрыв без кода остаются. В числителе — HTTP 200 в бакете до 1000 мс включительно. Успех по HTTP приближает корректность ответа. Ошибку в содержимом квитанции с кодом 200 шлюз не обнаружит. Для этого остаются смысловые проверки из ДЗ2. Сбой до попадания запроса на шлюз тоже не отражается в его счётчике.

[Бюджет](2-architecture.md#8-slo-и-бюджет-ошибок) равен `floor(0,001 × N_eligible)`. При [5 млн операций в сутки](2-architecture.md#5-load) для месяца из D дней это 5000 × D. Выбрана граница месяца по UTC. В группе `likes.s2.calendar` шаг 15 минут. Подзапрос `[15m:15m]` выравнивает интервалы по четвертям часа. Правила сначала считают `increase` каждого исходного ряда, затем суммируют по репликам. Каждому интервалу присваивается `period=YYYYMM` по его началу. Последние 15 минут перед полуночью принадлежат предыдущему дню.

`month_to_date` делит сумму хороших запросов на сумму допустимых с той же меткой периода. Диапазон `[31d]` вмещает самый длинный месяц. Фильтр по `period` не даёт захватить хвост января при подсчёте февраля. В первой четверти часа нового месяца `calendar_month` записывает одну итоговую точку за предыдущий, если доступны все `96 × days_in_month` интервалов и был трафик. При потере целого интервала итог отсутствует. Для чтения закрытых периодов подходит `last_over_time(likes:s2_availability:calendar_month[32d])`. Значения `increase` — оценки по собранным отсчётам. При переключении региона для общей статистики складывают числители и знаменатели за периоды обслуживания из одной реплики на регион. Правила каждого кластера видят только его входной трафик.

**Задержка.** Доля быстрых ответов равна суммарному `rate` бакета 500 мс, делённому на суммарный `rate` бакета `+Inf` только для HTTP 200. Обе нужные границы 500 и 1000 мс входят в [набор Istio](https://istio.io/latest/docs/reference/config/annotations/), поэтому менять бакеты не потребовалось. Учтены обе записи чисел, например `500` и `500.0`. При нулевом знаменателе доля отсутствует. При полном отказе успешных запросов нет, проблему показывает доступность. За 5 минут [пиковый поток](2-architecture.md#5-load) даёт 1200 × 300 = 360 000 запросов. В каждом окне допустимо `floor(0,01 × N_success)` медленных ответов. Месячная сумма не компенсирует нарушение в отдельном окне. Правила считают все окна, для приёмки p99 выделяются штатные периоды по ДЗ1.

**Оповещения.** [Файл правил](../monitoring/rules/s2.yaml) содержит 9 правил записи и два алерта. В группе `likes.s2.burn` каждые 15 с сначала вычисляются доли, затем сравниваются оба окна через `and`. Для доступности 14,4 × 0,001 = 0,0144. При равномерном потоке за час так уйдёт 14,4 / (30 × 24) = 2% месячного бюджета. Для задержки выбрана двойная скорость, то есть меньше 98% успешных запросов уложились в 500 мс. Короткое окно подтверждает продолжающуюся проблему. Превышение только в одном окне и точное равенство порогу оповещения не вызывают. Подпись указывает сценарий, показатель и направление диагностики.

Prometheus Operator выбирает `monitoring/likes-s2` по `ruleSelector` и `ruleNamespaceSelector`, формирует файлы правил для Prometheus и подключает их через механизм перезагрузки конфигурации. В `alertingEndpoints` задан предполагаемый существующий Service `monitoring/alertmanager` с портом `web`, API v2. Второй Alertmanager чарт не устанавливает. Доставка уведомлений дальше определяется внешней конфигурацией Alertmanager.

### Хранение

В prod срок увеличен с 30 до 35 дней. Наибольшее окно — 31 день. [ДЗ3](3-platform.md#requests--ресурсы-подов-одного-кластера) даёт 35 000 рядов и отдельный том 100 ГиБ каждой реплике. Верхняя оценка для этого числа рядов при сборе всех через 15 с и [2 байтах на отсчёт](https://prometheus.io/docs/prometheus/latest/storage/#operational-aspects) даёт `35 000 × 5760 × 35 × 2 = 14 112 000 000` байт, около 13,14 ГиБ. При удвоении числа рядов, двойном запасе на индекс и компакцию и ещё 10 ГиБ на WAL и head получаем `13,143 × 2 × 2 + 10 ≈ 62,57 ГиБ`. Это меньше лимита `85GB` даже при десятичном пересчёте (79,16 ГиБ) и меньше размера PVC. Фактическое число рядов и глубину истории нужно контролировать, при быстром росте раньше сработает ограничение по размеру. В dev оставлены 3 дня и 10 ГиБ. Месячная приёмка проводится в prod.

## Локальная проверка

Из корня репозитория в чистом виртуальном окружении с Python 3.9+, curl, OpenTofu 1.11.5, Helm 3.19.0, kubeconform 0.7.0 и promtool 3.17.0 в PATH выполнить следующие команды.

```bash
python3 -m pip install -r scripts/requirements.txt
python3 scripts/check_operations.py
```

[Скрипт](../scripts/check_operations.py) использует PyYAML 6.0.2. Нужен сетевой доступ к источникам чартов, провайдеров и схем. Результаты рендера пишутся во временную папку. Для сохранения промежуточных файлов можно указать `CHECK_DIR` за пределами репозитория.

1. [Проверки ДЗ3](../scripts/check-platform.sh) выполняют `tofu fmt -check -recursive`, `init -backend=false` и `validate` для обоих корней IaC, проверяют совокупный рендер dev и prod, конфигурацию PostgreSQL и расчёты размещения. [Платформенный скрипт](../scripts/check-platform-helm.sh) запускает `helm lint` и `helm template --include-crds` для пяти релизов в каждом окружении с версиями и именами из [releases.json](../infra/platform/releases.json).
2. Скрипт читает Application, подставляет имя релиза, namespace, values и scope в `helm lint` и `helm template`. Проверяет точное соответствие разрешений AppProject типам объектов, владение репликами, маршруты из OpenAPI, таймауты и выбор целей PodMonitor.
3. `kubeconform -strict -kubernetes-version 1.34.0` проверяет полный рендер платформы, оба релиза приложений, Argo CD и мониторинг без пропуска типов. Исходные схемы Kubernetes взяты из [kubernetes-json-schema](https://github.com/yannh/kubernetes-json-schema/tree/master/v1.34.0-standalone-strict). В предварительной проверке ДЗ3 также используется [каталог Datree](https://github.com/datreeio/CRDs-catalog). Итоговая проверка использует `openAPIV3Schema` из самих чартов Istio 1.32.1 и kube-prometheus-stack 96.2.1, [CRD Argo CD 3.2.3](https://github.com/argoproj/argo-cd/tree/v3.2.3/manifests/crds) и [OpenAPI Kubernetes 1.34.0](https://github.com/kubernetes/kubernetes/blob/v1.34.0/api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json) для определения CRD. Для структур со списком полей запрещены неизвестные свойства, у словарей и открытых полей сохранена исходная семантика.
4. Из `spec` каждого PrometheusRule извлекается файл для `promtool check rules`. [Тесты сигналов](../scripts/tests/s2.test.yaml) и [границ месяца](../scripts/tests/calendar.test.yaml) прогоняются через `promtool test rules`. Для календарного теста готовые 15-минутные значения подаются непосредственно на вход правил агрегации.

**Результат.** Оба корня OpenTofu прошли validate. В итоговой строгой проверке валидны 114 объектов dev и 123 объекта prod, пропусков нет. Все 11 правил и оба набора тестов прошли. Проверялся локальный рендер без создания облачных ресурсов. Запуск приложений, инъекция в живом кластере, выражение CEL на реальном трафике, поведение HPA и отправка уведомлений требуют интеграционного стенда. Имена образов, DNS, сертификаты и внешний Alertmanager остаются параметрами развёртывания.
