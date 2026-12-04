# Redis

Контейнер `Redis` хранит производную копию публичного счетчика. Источник истины находится в `PostgreSQL`; потеря Redis не теряет реакции. Отдельных топиков, очередей и событий в этой архитектуре нет: Q3 меняет реакцию и счетчик одной SQL-транзакцией.

## Ключи и значения

```text
counter:{<deployment_epoch>:<video_id>}
```

`deployment_epoch` это UUID из Q1; `video_id` содержит ровно 11 символов `[A-Za-z0-9_-]`. Фигурные скобки являются частью имени ключа. Используется Redis 7 с Sentinel, без Redis Cluster. Один ключ относится к одному видео одного поколения; после DR старый ключ не читается. TTL не более 2 000 мс, отсчитывается от времени SQL snapshot, а не от запоздавшего CachePut. Lua резервирует 100 мс на максимальное попарное расхождение часов: вычисляет срок как `1900 - max(0, age)` мс. С учетом этого запаса физическое время пригодности снимка не превышает 2 секунд.

Значение UTF-8 JSON:

```json
{
  "count": 100,
  "as_of": "2026-12-03T12:00:00.000Z",
  "as_of_ms": 1796299200000,
  "deployment_epoch": "c2fbce8a-1096-41a3-890a-cf43e7c54313"
}
```

`count` целое от 0 до 9 007 199 254 740 991. `as_of` и `as_of_ms` обозначают один SQL snapshot из Q2, второе поле нужно Lua-скрипту для TTL. Это не время последней реакции. `deployment_epoch` должен совпадать с ключом и результатом Q1. Сервис добавляет `video_id` и `degraded` в HTTP-ответ; внутреннее `as_of_ms` наружу не передается. Размер значения в модели трафика ограничен 250 Б, команды CachePut целиком вместе с аргументами укладываются в принятый запас 450 Б.

Сервисы синхронизируют часы; допустимая ошибка сравнения времени не более 100 мс. Слишком старый, поврежденный, отрицательный или относящийся к другому epoch результат трактуется как cache miss. Возраст успешного HTTP-ответа проверяется и после GET; он не превышает 5 с. Выдача старого `degraded` значения, разрешенная исходными требованиями, в этом дизайне не используется: сервис читает Q2, а при недоступности SQL отвечает 503/504. Поле `degraded` успешного ответа всегда false.

## CacheGet, связь 6a, сценарий S1

```redis
GET counter:{<deployment_epoch>:<video_id>}
```

Чтение идемпотентно. Возможные результаты: JSON или nil. Nil, невалидный JSON, несовпадение epoch и истекшая допустимая свежесть переводят запрос в Q2 getCountSnapshot. Перед GET каждый S1 уже выполнил Q1 getVideoStatus: кэш не позволяет прочитать счетчик неизвестного или удаленного видео. Запрос, начавшийся после commit tombstone, получает 404 до обращения к кэшу.

При таймауте, обрыве, `TRYAGAIN`, `LOADING` повторное чтение семантически безопасно, но внутри текущего запроса попытка одна. Сервис сразу использует предусмотренный бюджетом путь Q2; Redis не становится обязательным условием доступности. Sentinel-aware клиент выбирает текущий primary в пределах того же deadline; дополнительных неограниченных попыток нет. `NOAUTH`/`WRONGPASS` и `WRONGTYPE` требуют исправления конфигурации, а не повторов.

## CachePut, связь 6b, сценарий S1, после ответа

Вызов нужен только после успешного Q2. Он идет после ответа пользователю, в отдельном коротком budget. Потеря CachePut влияет на hit ratio, но не на сохранность или правильность реакций. Старый snapshot не вытесняет более новый. Повтор того же payload не продлевает срок его пригодности.

Во время развертывания скрипт устанавливается `SCRIPT LOAD` на Redis primaries; его digest вычисляется как SHA1 точного UTF-8 тела. Это действие развертывания не включается в RPS пользовательского сценария. В рабочем потоке передается digest, а не полный текст скрипта:

```redis
EVALSHA <script_sha1> 1 counter:{<deployment_epoch>:<video_id>} <json_payload> <now_unix_ms>
```

`json_payload` берется только из доверенного SQL snapshot, `now_unix_ms` из часов counter-service. Единственный ключ передается через KEYS; Lua атомарно исполняется на текущем primary Redis.

```lua
local incoming = cjson.decode(ARGV[1])
local now_ms = tonumber(ARGV[2])
if type(incoming.count) ~= 'number' or incoming.count < 0
   or incoming.count ~= math.floor(incoming.count)
   or incoming.count > 9007199254740991
   or type(incoming.as_of_ms) ~= 'number'
   or type(incoming.as_of) ~= 'string'
   or type(incoming.deployment_epoch) ~= 'string' then
  return redis.error_reply('INVALID_CACHE_PAYLOAD')
end
local age = now_ms - incoming.as_of_ms
if age < -100 then
  return redis.error_reply('INVALID_SNAPSHOT_TIME')
end
local ttl = 1900 - math.max(0, age)
if ttl <= 0 then return -1 end
local previous = redis.call('GET', KEYS[1])
if previous then
  local ok, existing = pcall(cjson.decode, previous)
  if ok and type(existing) == 'table'
     and type(existing.as_of_ms) == 'number'
     and existing.as_of_ms > incoming.as_of_ms then
    return 0
  end
end
redis.call('SET', KEYS[1], ARGV[1], 'PX', math.floor(ttl))
return 1
```

Результат `1`: значение установлено; `0`: уже есть более свежий snapshot; `-1`: переданный snapshot просрочен и не записан. Все три результата завершают фоновый вызов без повтора. При потере ответа повтор безопасен: счетчик не инкрементируется, абсолютная пригодность snapshot не продлевается, событие не создается. В принятых бюджетах CachePut также имеет одну попытку. `NOSCRIPT` не включает скрытую загрузку полного скрипта на каждом miss: вызов пропускается, выставляется метрика и агент развертывания восстанавливает скрипт.

## Размещение и диагностика

Redis находится только в двух разрешенных EU-регионах. В каждом регионе собственный primary и две replicas под управлением Sentinel; cache failover допускает потерю кэша. Весь пользовательский путь уже имеет путь чтения Q2. Проектный hit ratio 99% относится к CacheGet, а не к проверке существования Q1. На этапе нагрузочных испытаний его проверяют при TTL 2 с и принятом распределении популярности видео.

Источники метрик: `redis_exporter` (`redis_memory_used_bytes`, `redis_evicted_keys_total`, `redis_connected_clients`, `redis_commands_processed_total`), а также собственные метрики counter-service (`likes_cache_requests_total` с bounded label result=hit/miss/error и `likes_snapshot_age_seconds`). Экспортер показывает давление на память; пригодность данных и фактическую долю попаданий проверяет приложение в точке чтения. Размер команд в модели трафика включает RESP и аргументы, но не TLS; сетевой запас указан в отчете.
