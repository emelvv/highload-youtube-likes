# Прикладной Helm-чарт

Устанавливаемый чарт: `deploy/likes`. Он содержит gateway, counter-service, reaction-service и постоянно работающий maintenance-worker. Зависимостей umbrella chart нет. Оба окружения используют одни шаблоны; различия заданы в `values-dev.yaml` и `values-prod.yaml`.

Имена и теги `registry.example.com/highload/<сервис>:0.3.0` обозначают предполагаемые образы пока не реализованных приложений, что допускает условие ДЗ3. Перед реальным запуском нужны собранные образы и реальные DNS/issuer/certificates. Конфигурация `config.yaml` задает ожидаемый контракт этих образов; это не объявление, что произвольный готовый Envoy или Go-сервис умеет читать такой файл. Образ gateway предполагает Envoy и обертку управления, которая обеспечивает описанные JWT, readiness и drain endpoints.

## Предварительные условия

- Kubernetes 1.34 и Istio 1.28+ с поддержкой native sidecar; Istiod настроен в `infra/platform/`.
- Namespace `likes` создан платформой с `istio-injection=enabled`. Чарт не создает и не удаляет общий namespace.
- Istio ingress работает в `istio-ingress`, имеет label `istio=ingressgateway` и ServiceAccount `istio-ingressgateway`. Если платформа выбрала другое имя SA, меняется `mesh.ingressServiceAccount`.
- Для HPA работает API `metrics.k8s.io` от metrics-server; Prometheus не заменяет этот API.
- Включены `meshConfig.enablePrometheusMerge=true` и стандартное переписывание HTTP probes. Prometheus опрашивает поды по фактическим `prometheus.io/*` annotations после инъекции; дополнительных ServiceMonitor/PodMonitor в прикладном чарте нет.
- Все external Secrets из таблицы ниже созданы отдельно; их значения не хранятся в Git или Helm values. Подключение к облачным БД идет по private endpoints с TLS и проверкой CA/имени сервера.

## Secrets

| Namespace | Имя | Ожидаемые ключи и назначение |
|---|---|---|
| `istio-ingress` | `likes-edge-tls` | `tls.crt`, `tls.key`: сертификат публичного hostname, читается Istio SDS |
| `likes` | `likes-jwt` | `jwks.json`: доверенные публичные ключи videohost; приватных ключей здесь нет |
| `likes` | `likes-lifecycle-tls` | `tls.crt`, `tls.key`, `client-ca.crt`: server TLS и CA клиентов videohost для настоящего mTLS до gateway app |
| `likes` | `likes-postgres-counter` | `dsn`, `ca.crt`: отдельная read-only DB identity counter-service |
| `likes` | `likes-postgres-reaction` | `dsn`, `ca.crt`: identity с правами Q3–Q5 |
| `likes` | `likes-postgres-maintenance` | `dsn`, `ca.crt`: identity Q6/Q7 и session advisory lock |
| `likes` | `likes-redis` | `endpoint`, `password`, `ca.crt`: primary endpoint managed ElastiCache, cluster mode disabled |

DSN PostgreSQL содержит актуальные DNS всех разрешенных узлов, `sslmode=verify-full` и `target_session_attrs=read-write`. CA смонтирован как `/etc/likes/postgres/ca.crt`, путь передан через `PGSSLROOTCERT`; драйвер обязан учитывать эту настройку. После переключения соединение устанавливается только с writable, fenced primary. Максимальные пулы: counter-service 16, reaction-service 32, maintenance-worker 28 с `minIdleConnections=0`; у gateway подключения к DB нет. При максимуме prod консервативный предел пулов 15×16+6×32+3×28=516, дополнительно нужны подключения операторов и HA. Работать Q6/Q7 разрешено только одному worker-лидеру; standby не открывают полный пул.

Пароль Redis передается через secretKeyRef, endpoint через REDIS_ENDPOINT. Managed primary endpoint отличается от Sentinel в ДЗ2: приложение использует DNS reconnect и TLS, при отказе Redis читает источник истины PostgreSQL. Распределение ключей и API кэша не меняются. Переключение этого способа подключения явно описывается в отчете ДЗ3.

## Входной трафик и mTLS

На одном внешнем TCP/443 используются разные SNI hostname. Публичный `likes.example.invalid` (для dev с префиксом `dev`) заканчивает TLS на Istio Gateway с `SIMPLE`; только `/v1/videos/` передается на app gateway:8080. Gateway проверяет JWT локальными JWKS, `issuer`, `audience`, срок действия и subject; анонимным остается только getCount. Неподписанные X-User-Id из внешнего запроса не становятся пользовательской идентичностью.

Hostname `lifecycle.likes.example.invalid` использует `PASSTHROUGH`: исходный TLS доходит до app gateway:8443. Внутри этого соединения ingress дополнительно устанавливает mesh mTLS (`DestinationRule ISTIO_MUTUAL`) до sidecar workload. Sidecar снимает только внешний mesh слой; настоящий клиентский TLS проверяется приложением по `client-ca.crt`. Gateway также проверяет служебный JWT со scope `lifecycle`. На публичном HTTP listener endpoint `/internal/v1/lifecycle` недоступен. Одного сертификата Istio ingress вместо сертификата клиента videohost недостаточно.

`PeerAuthentication` включает STRICT mTLS между workload. `AuthorizationPolicy` разрешает gateway трафик от SA ingress, а двум backend только трафик от SA gateway. У worker прикладного входящего API нет. Переписанные пробы и merged metrics обслуживаются Istio agent на 15020; открывать прикладной admin:9091 анонимным клиентам не требуется. Кластерный sidecar egress должен разрешать private PostgreSQL/Redis endpoints (mesh outbound `ALLOW_ANY` либо эквивалентные ServiceEntry, созданные платформой).

## Readiness и завершение

Ожидаемый образ каждого компонента реализует admin listener 9091: `/startup`, `/ready`, `/live`, `/metrics`, `/drain`. `/startup` успешен после чтения конфигурации/ключей; `/ready` успешен после готовности необходимого DB pool, локального состояния и HTTP listener. Неисправный Redis не блокирует counter-service, когда доступен SQL fallback. Worker standby возвращает readiness, если способен участвовать в выборе лидера; только лидер исполняет задания.

Pod получает native `istio-proxy` как restartable init container. `holdApplicationUntilProxyStarts=true` и startup готовность прокси не дают приложению обращаться к сети раньше proxy. Native порядок завершения оставляет proxy работающим до остановки основного контейнера, в том числе если worker освобождает advisory lock.

`preStop` вызывает `/drain`: приложение немедленно снимает readiness, 5 с ждет распространения EndpointSlice/маршрутов и возвращает ответ hook. После SIGTERM перестает принимать новую работу и завершает начатую максимум за 30 с. Proxy затем имеет 30 с `terminationDrainDuration`. Общий grace 75 с больше 5+30+30=65 с. Приложение не должно держать hook бесконечно или преждевременно выходить по SIGTERM. Startup и readiness probes независимы от liveness, чтобы временная DB-неготовность не создавала цикл рестартов. Это контракт будущего образа, проверка поведения потребует работающего стенда.

RollingUpdate: `maxUnavailable=0`, `maxSurge=1`, `minReadySeconds=5`; старый pod не удаляется до готовности нового. План емкости учитывает хотя бы один surge/canary pod; обновления компонентов выполняются по одному либо admission нового surge ограничивается свободной емкостью. В prod PDB каждого приложения допускает одну добровольную недоступность; при уже потерянной зоне дальнейшие добровольные эвикции могут блокироваться. PDB не предотвращает сам отказ зоны.

Prod использует hard zone spread `maxSkew=1`, `DoNotSchedule`, `nodeTaintsPolicy=Honor`; `minDomains=3` намеренно отсутствует, чтобы после исключения неисправной зоны поды могли распределиться по двум оставшимся. Между hostname действует soft spread. Dev zone spread отключен. У counter-service HPA измеряет CPU именно контейнера `app`, не средний CPU вместе с sidecar: min12, max15, target70%, stabilization down300 с. CPU/memory sidecar задаются аннотациями 100m/128Mi и добавляются к requests приложения в расчете.

Worker использует отдельное долгоживущее соединение и session advisory lock `1773125515`, выделенный для этого приложения. Получивший lock исполняет до 1 вызова Q6 и 25 Q7 в секунду, остальные ждут. При потере соединения лидер немедленно прекращает задания; после failover сначала снова получает lock на единственном writable primary. Блокировки старого primary недостаточно без fencing платформы. Попытки выбора лидера раз в 5 с являются небольшим отдельным служебным потоком, не скрытым умножением Q6/Q7; их необходимо учитывать в окончательном capacity-тесте DB.

## Локальная проверка

Из корня репозитория, после установки Helm и kubeconform:

```bash
set -o pipefail
CRDS=https://raw.githubusercontent.com/datreeio/CRDs-catalog/main
helm lint deploy/likes -f deploy/values-dev.yaml --namespace likes --kube-version 1.34.0
helm template likes deploy/likes -f deploy/values-dev.yaml --namespace likes --kube-version 1.34.0 |
  kubeconform -strict -kubernetes-version 1.34.0 -schema-location default \
  -schema-location "$CRDS/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
helm lint deploy/likes -f deploy/values-prod.yaml --namespace likes --kube-version 1.34.0
helm template likes deploy/likes -f deploy/values-prod.yaml --namespace likes --kube-version 1.34.0 |
  kubeconform -strict -kubernetes-version 1.34.0 -schema-location default \
  -schema-location "$CRDS/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
```

Кроме стандартных типов Kubernetes чарт рендерит только Istio CRD: `networking.istio.io/v1` Gateway, VirtualService, DestinationRule; `security.istio.io/v1` PeerAuthentication, AuthorizationPolicy. При недоступности схем допустим отдельный запуск `-ignore-missing-schemas` только с явным перечислением этих пропусков в отчете. Проверка не применяет манифесты и не создает облачных ресурсов. Она не исполняет admission Istio, не проверяет существование Secrets/образов, TLS handshake, HPA metrics API и runtime drain. Эти ограничения сохраняются даже при успешном kubeconform.
