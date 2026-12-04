-- PostgreSQL: минимальная схема и запросы контейнеров.
-- Q1/Q2 вызываются counter-service по связи 4; Q3/Q4/Q5 reaction-service по 5;
-- Q6/Q7 вызываются maintenance-worker по 7. Все функции исполняются на primary.
-- Интерфейс SQL задается функциями ниже: один вызов функции = один сетевой RPC.
-- SQLSTATE P0001 + MESSAGE преобразуются сервисом в Error из OpenAPI.
-- HTTP Error формирует сервис: обязательный request_id берется из трассировки
-- или генерируется UUID, code из контролируемого mapping, message необязателен.
-- P0001 VIDEO_NOT_FOUND ->404, USER_DELETED ->410, BAD_REQUEST ->400;
-- IDEMPOTENCY_CONFLICT/EPOCH_CHANGED/VERSION_UNAVAILABLE/LIFECYCLE_CONFLICT ->409.
-- Временные DB-ошибки ->503, истекший request deadline ->504; другие ->500 INTERNAL.
-- Сырые SQL ошибки и внутренние имена таблиц в HTTP Error не передаются.
-- DDL и функции можно выполнить в отдельной БД; это спецификация хранилища,
-- а не утверждение о развернутом PostgreSQL/достигнутой производительности.
-- Настройки вне DDL: synchronous_commit=on,
-- synchronous_standby_names='FIRST 2 (eu_a2, eu_b1)'. Эти два standby обязательны:
-- eu_a2 в другой AZ основного региона, eu_b1 в DR-регионе. Всего шесть копий,
-- по три AZ в двух EU-регионах >=300 км. Остальные standby асинхронны. ACK после
-- durable flush WAL обоих обязательных standby. При смене состава контроллер
-- требует catch-up/fencing; нельзя автоматически продвигать отставшую копию.
-- Это строже допустимого RPO<=60 с при потере региона из ДЗ1. Backup не заменяет WAL.

CREATE TABLE deployment_state (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    epoch uuid NOT NULL
);
-- При инициализации оператор задает UUID epoch; при DR новый уникальный UUID
-- записывается ДО открытия трафика и после fencing старого региона. При отказе
-- узла/AZ epoch не меняется. Старые Redis keys автоматически перестают подходить.
-- INSERT INTO deployment_state(singleton,epoch) VALUES (true, '<initial UUID>');

CREATE TABLE videos (
    video_id varchar(11) PRIMARY KEY CHECK (video_id ~ '^[A-Za-z0-9_-]{11}$'),
    active boolean NOT NULL,
    entity_version bigint NOT NULL CHECK (entity_version > 0),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE deleted_users (
    user_id uuid PRIMARY KEY,
    entity_version bigint NOT NULL CHECK (entity_version > 0),
    deleted_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE reactions (
    video_id varchar(11) NOT NULL REFERENCES videos(video_id),
    user_id uuid NOT NULL,
    active boolean NOT NULL,
    version_epoch uuid NOT NULL,
    revision bigint NOT NULL CHECK (revision >= 0),
    updated_at timestamptz NOT NULL,
    PRIMARY KEY (video_id, user_id)
);
-- Нужен для Q7 по удаленному пользователю, PK обслуживает удаление по видео.
CREATE INDEX reactions_by_user ON reactions(user_id, video_id);
CREATE TABLE counter_shards (
    video_id varchar(11) NOT NULL REFERENCES videos(video_id),
    shard smallint NOT NULL CHECK (shard BETWEEN 0 AND 63),
    value bigint NOT NULL CHECK (value >= 0),
    PRIMARY KEY (video_id, shard)
);
-- Шарды создаются по первому изменению, а не все заранее для каждого видео.
CREATE TABLE idempotency_receipts (
    user_id uuid NOT NULL,
    operation_id uuid NOT NULL,
    video_id varchar(11) NOT NULL,
    target boolean NOT NULL,
    request_epoch uuid NOT NULL,
    result jsonb NOT NULL,
    expires_at timestamptz NOT NULL,
    PRIMARY KEY (user_id, operation_id)
);
CREATE INDEX receipts_expiry ON idempotency_receipts(expires_at);
CREATE TABLE lifecycle_receipts (
    event_id uuid PRIMARY KEY,
    payload jsonb NOT NULL,
    result jsonb NOT NULL
);
CREATE TABLE cleanup_jobs (
    subject_kind text NOT NULL CHECK (subject_kind IN ('video','user')),
    subject_id text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    completed_at timestamptz,
    PRIMARY KEY (subject_kind,subject_id)
);
CREATE INDEX cleanup_pending ON cleanup_jobs(created_at)
    WHERE completed_at IS NULL;

CREATE FUNCTION reaction_shard(p_user uuid) RETURNS smallint
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT (get_byte(uuid_send(p_user),15) & 63)::smallint
$$;

-- Q1 getVideoStatus. Scenarios: S1. Чистое чтение, один вызов на каждый S1.
-- Удаленный видеоролик дает VIDEO_NOT_FOUND, а не count=0. Этот запрос НЕ
-- снимается кэшем: он является точкой линеаризации проверки существования.
CREATE FUNCTION q1_get_video_status(p_video varchar)
RETURNS TABLE(deployment_epoch uuid) LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM videos WHERE video_id=p_video AND active) THEN
        RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='VIDEO_NOT_FOUND';
    END IF;
    RETURN QUERY SELECT d.epoch FROM deployment_state d WHERE singleton;
END $$;

-- Q2 getCountSnapshot. Scenarios: S1. Только при промахе/непригодном кэше.
-- Один statement snapshot; as_of НЕ MAX(updated_at), иначе неизменяемое
-- популярное видео выглядело бы постоянно устаревшим. Читаются до 64 строк.
CREATE FUNCTION q2_get_count_snapshot(p_video varchar) RETURNS jsonb
LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'video_id', p_video,
        'count', COALESCE((SELECT sum(value) FROM counter_shards WHERE video_id=p_video),0),
        'as_of', statement_timestamp(),
        'degraded', false,
        'deployment_epoch', (SELECT epoch FROM deployment_state WHERE singleton))
$$;

-- Q3 setReaction. Scenarios: S2 (target=true), S3 (target=false).
-- Вся функция выполняется в ОДНОЙ транзакции. isolation READ COMMITTED достаточен:
-- shared advisory user lock защищает от userDeleted, row lock videos от videoDeleted,
-- row lock пары сериализует изменения, unique receipt+advisory lock сериализует
-- одинаковые ключи. Hash collision advisory lock лишь снижает параллелизм.
-- Порядок блокировок: user -> operation -> deployment -> video -> pair -> shard.
-- JWT sub проверяется сервисом; p_user никогда не берется из HTTP body.
CREATE FUNCTION q3_set_reaction(
    p_user uuid, p_video varchar, p_target boolean,
    p_operation uuid, p_request_epoch uuid
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    current_epoch uuid;
    receipt idempotency_receipts%ROWTYPE;
    state reactions%ROWTYPE;
    result_body jsonb;
    delta integer;
    ts timestamptz;
BEGIN
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('user:'||p_user::text,0));
    PERFORM pg_advisory_xact_lock(hashtextextended('operation:'||p_user::text||':'||p_operation::text,0));
    SELECT * INTO receipt FROM idempotency_receipts
      WHERE user_id=p_user AND operation_id=p_operation
        AND expires_at>statement_timestamp();
    IF FOUND THEN
        IF receipt.video_id<>p_video OR receipt.target<>p_target
           OR receipt.request_epoch<>p_request_epoch THEN
            RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='IDEMPOTENCY_CONFLICT';
        END IF;
        RETURN receipt.result; -- исходный receipt, без второго delta/нового события
    END IF;
    SELECT epoch INTO STRICT current_epoch FROM deployment_state
      WHERE singleton FOR SHARE;
    IF p_request_epoch<>current_epoch THEN
        RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='EPOCH_CHANGED';
    END IF;
    PERFORM 1 FROM videos WHERE video_id=p_video AND active FOR SHARE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='VIDEO_NOT_FOUND';
    END IF;
    IF EXISTS (SELECT 1 FROM deleted_users WHERE user_id=p_user) THEN
        RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='USER_DELETED';
    END IF;
    ts:=clock_timestamp();
    INSERT INTO reactions(video_id,user_id,active,version_epoch,revision,updated_at)
      VALUES(p_video,p_user,false,current_epoch,0,ts)
      ON CONFLICT(video_id,user_id) DO NOTHING;
    SELECT * INTO STRICT state FROM reactions
      WHERE video_id=p_video AND user_id=p_user FOR UPDATE;
    IF state.active<>p_target THEN
        delta:=CASE WHEN p_target THEN 1 ELSE -1 END;
        UPDATE reactions SET active=p_target, revision=revision+1,
          version_epoch=current_epoch,updated_at=ts
          WHERE video_id=p_video AND user_id=p_user RETURNING * INTO state;
        IF delta=1 THEN
            INSERT INTO counter_shards(video_id,shard,value)
              VALUES(p_video,reaction_shard(p_user),1)
              ON CONFLICT(video_id,shard) DO UPDATE
              SET value=counter_shards.value+1;
        ELSE
            UPDATE counter_shards SET value=value-1
              WHERE video_id=p_video AND shard=reaction_shard(p_user);
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='INTERNAL';
            END IF;
        END IF;
    END IF;
    result_body:=jsonb_build_object('video_id',p_video,'active',state.active,
      'version',jsonb_build_object('epoch',state.version_epoch,'sequence',state.revision::text),
      'deployment_epoch',current_epoch,'recorded_at',state.updated_at);
    -- Просроченный ключ больше не покрыт гарантией 24 ч; клиент его не повторяет.
    -- Запас 1 с покрывает commit и выдачу успешного ответа (API deadline <=1 с),
    -- чтобы receipt не истек раньше 24 ч после подтверждения на границе API.
    DELETE FROM idempotency_receipts WHERE user_id=p_user AND operation_id=p_operation;
    INSERT INTO idempotency_receipts
      VALUES(p_user,p_operation,p_video,p_target,p_request_epoch,result_body,ts+interval '24 hours 1 second');
    RETURN result_body;
END $$;

-- Q4 getReaction. Scenarios: S4. Один read-only SQL вызов на primary.
-- В пределах epoch revision монотонна; не сравниваем UUID разных поколений.
-- После DR неизвестная требуемая версия дает VERSION_UNAVAILABLE, не старое 200.
CREATE FUNCTION q4_get_reaction(
    p_user uuid,p_video varchar,p_min_epoch uuid DEFAULT NULL,
    p_min_sequence bigint DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    state reactions%ROWTYPE;
    current_epoch uuid;
BEGIN
    IF (p_min_epoch IS NULL)<>(p_min_sequence IS NULL) OR p_min_sequence<0 THEN
        RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='BAD_REQUEST';
    END IF;
    SELECT epoch INTO STRICT current_epoch FROM deployment_state WHERE singleton;
    IF NOT EXISTS (SELECT 1 FROM videos WHERE video_id=p_video AND active) THEN
        RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='VIDEO_NOT_FOUND';
    END IF;
    IF EXISTS (SELECT 1 FROM deleted_users WHERE user_id=p_user) THEN
        RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='USER_DELETED';
    END IF;
    SELECT * INTO state FROM reactions WHERE video_id=p_video AND user_id=p_user;
    IF NOT FOUND THEN
        state.active:=false;state.version_epoch:=current_epoch;
        state.revision:=0;state.updated_at:=statement_timestamp();
    END IF;
    IF p_min_epoch IS NOT NULL AND
       (state.version_epoch<>p_min_epoch OR state.revision<p_min_sequence) THEN
        RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='VERSION_UNAVAILABLE';
    END IF;
    RETURN jsonb_build_object('video_id',p_video,'active',state.active,
      'version',jsonb_build_object('epoch',state.version_epoch,'sequence',state.revision::text),
      'deployment_epoch',current_epoch,'recorded_at',state.updated_at);
END $$;

-- Q5 applyLifecycle. Scenarios: BG. На входе уже проверены mTLS и служебный JWT.
-- Q5 возвращает результат только после commit tombstone и cleanup job.
-- event_id + полное payload, затем entity_version; событие не публикуется повторно.
CREATE FUNCTION q5_apply_lifecycle(
    p_event uuid,p_kind text,p_entity text,p_version bigint
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    body jsonb:=jsonb_build_object('event_id',p_event,'kind',p_kind,
      'entity_id',p_entity,'entity_version',p_version::text);
    receipt lifecycle_receipts%ROWTYPE;
    entity videos%ROWTYPE;
    prior_version bigint;
    outcome text:='applied';
    result_body jsonb;
BEGIN
    IF p_kind NOT IN ('videoCreated','videoDeleted','userDeleted') OR p_version<=0 THEN
        RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='BAD_REQUEST';
    END IF;
    -- Тот же user-lock, что Q3: delete не обгоняет незавершенный setReaction.
    IF p_kind='userDeleted' THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('user:'||p_entity::uuid::text,0));
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('event:'||p_event::text,0));
    SELECT * INTO receipt FROM lifecycle_receipts WHERE event_id=p_event;
    IF FOUND THEN
        IF receipt.payload<>body THEN
            RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='LIFECYCLE_CONFLICT';
        END IF;
        RETURN receipt.result;
    END IF;
    IF p_kind='userDeleted' THEN
        SELECT entity_version INTO prior_version FROM deleted_users
          WHERE user_id=p_entity::uuid;
        IF FOUND AND prior_version>=p_version THEN
            outcome:='ignored_stale';
        ELSE
            INSERT INTO deleted_users(user_id,entity_version) VALUES(p_entity::uuid,p_version)
              ON CONFLICT(user_id) DO UPDATE SET entity_version=EXCLUDED.entity_version;
            INSERT INTO cleanup_jobs(subject_kind,subject_id) VALUES('user',p_entity)
              ON CONFLICT(subject_kind,subject_id) DO NOTHING;
        END IF;
    ELSE
        IF p_entity !~ '^[A-Za-z0-9_-]{11}$' THEN
            RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='BAD_REQUEST';
        END IF;
        PERFORM pg_advisory_xact_lock(hashtextextended('video-event:'||p_entity,0));
        SELECT * INTO entity FROM videos WHERE video_id=p_entity FOR UPDATE;
        IF FOUND AND entity.entity_version>p_version THEN
            outcome:='ignored_stale';
        ELSIF FOUND AND entity.entity_version=p_version THEN
            IF entity.active<>(p_kind='videoCreated') THEN
                RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='LIFECYCLE_CONFLICT';
            END IF;
            outcome:='ignored_stale';
        ELSIF FOUND AND NOT entity.active AND p_kind='videoCreated' THEN
            RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='LIFECYCLE_CONFLICT';
        ELSE
            INSERT INTO videos(video_id,active,entity_version)
              VALUES(p_entity,p_kind='videoCreated',p_version)
              ON CONFLICT(video_id) DO UPDATE SET active=EXCLUDED.active,
                entity_version=EXCLUDED.entity_version,updated_at=clock_timestamp();
            IF p_kind='videoDeleted' THEN
                INSERT INTO cleanup_jobs(subject_kind,subject_id) VALUES('video',p_entity)
                  ON CONFLICT(subject_kind,subject_id) DO NOTHING;
            END IF;
        END IF;
    END IF;
    result_body:=jsonb_build_object('event_id',p_event,'outcome',outcome);
    INSERT INTO lifecycle_receipts VALUES(p_event,body,result_body);
    RETURN result_body;
END $$;

-- Q6 purgeExpiredIdempotency. Scenarios: BG. 1 вызов/с, до 1000 expired receipts.
-- Потеря ответа безопасна: повтор удаляет только записи за пределами 24 ч.
CREATE FUNCTION q6_purge_expired_idempotency(p_limit integer DEFAULT 1000)
RETURNS integer LANGUAGE sql AS $$
    WITH selected AS (
        SELECT user_id,operation_id FROM idempotency_receipts
        WHERE expires_at<=statement_timestamp() ORDER BY expires_at
        LIMIT LEAST(GREATEST(p_limit,1),1000) FOR UPDATE SKIP LOCKED
    ), deleted AS (
        DELETE FROM idempotency_receipts r USING selected s
        WHERE r.user_id=s.user_id AND r.operation_id=s.operation_id RETURNING 1
    ) SELECT count(*)::integer FROM deleted
$$;

-- Q7 cleanupDeletedSubjects. Scenarios: BG. Одна транзакция на chunk <=1000 rows.
-- При прерывании транзакция откатывается; после commit повтор не видит удаленные
-- строки и не применяет delta повторно. Delete user/video tombstones не очищаются.
-- Для нагрузки резервируется 25 вызовов/с = до 25 000 reactions/s. Счетчики других
-- пользователей не пересчитываются целиком; меняются только затронутые shards.
CREATE FUNCTION q7_cleanup_deleted_subjects(p_limit integer DEFAULT 1000)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    job cleanup_jobs%ROWTYPE;
    item record;
    processed integer:=0;
    delta_batch jsonb;
BEGIN
    -- Job не блокируется: несколько workers выбирают разные chunks одного
    -- большого удаления. Владение строками reactions через SKIP LOCKED.
    SELECT * INTO job FROM cleanup_jobs WHERE completed_at IS NULL
      ORDER BY created_at LIMIT 1;
    IF NOT FOUND THEN RETURN 0; END IF;
    WITH selected AS (
        SELECT r.video_id,r.user_id FROM reactions r
        WHERE (job.subject_kind='video' AND r.video_id=job.subject_id)
           OR r.user_id=CASE WHEN job.subject_kind='user'
                THEN job.subject_id::uuid ELSE NULL END
        ORDER BY r.video_id,r.user_id
        LIMIT LEAST(GREATEST(p_limit,1),1000) FOR UPDATE OF r SKIP LOCKED
    ), deleted AS (
        DELETE FROM reactions r USING selected s
        WHERE r.video_id=s.video_id AND r.user_id=s.user_id
        RETURNING r.video_id,r.user_id,r.active
    ), deltas AS (
        SELECT video_id,reaction_shard(user_id) AS shard,
          count(*) AS rows_deleted,count(*) FILTER (WHERE active) AS delta
        FROM deleted GROUP BY video_id,reaction_shard(user_id)
    )
    SELECT COALESCE(jsonb_agg(to_jsonb(deltas) ORDER BY video_id,shard),'[]'::jsonb)
      INTO delta_batch FROM deltas;
    FOR item IN
        SELECT * FROM jsonb_to_recordset(delta_batch) AS d(
          video_id varchar,shard smallint,rows_deleted bigint,delta bigint)
        ORDER BY video_id,shard
    LOOP
        IF item.delta>0 THEN
            UPDATE counter_shards SET value=value-item.delta
              WHERE video_id=item.video_id AND shard=item.shard;
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='INTERNAL';
            END IF;
        END IF;
        processed:=processed+item.rows_deleted;
    END LOOP;
    IF NOT EXISTS (
        SELECT 1 FROM reactions r
        WHERE (job.subject_kind='video' AND r.video_id=job.subject_id)
           OR r.user_id=CASE WHEN job.subject_kind='user'
                THEN job.subject_id::uuid ELSE NULL END
    ) THEN
        IF job.subject_kind='video' THEN
            DELETE FROM counter_shards WHERE video_id=job.subject_id;
        END IF;
        UPDATE cleanup_jobs SET completed_at=clock_timestamp()
          WHERE subject_kind=job.subject_kind AND subject_id=job.subject_id;
    END IF;
    RETURN processed;
END $$;

-- Обслуживающие SQLSTATE для Q1-Q7: 40001,40P01,53300,57P01,57014 и class 08
-- означают временную ошибку/неизвестный исход. Inline попытка одна. Повтор Q3 с
-- тем же key+payload, Q5 с тем же event_id+payload, Q6/Q7 новым вызовом безопасен.
-- 23505/23514 и неожиданные P0001 INTERNAL требуют разбирательства: не заменять
-- их успешным ответом. P0001 VIDEO_NOT_FOUND/USER_DELETED/IDEMPOTENCY_CONFLICT/
-- EPOCH_CHANGED/VERSION_UNAVAILABLE/LIFECYCLE_CONFLICT не повторять неизмененно.
-- Права: counter-service SELECT + EXECUTE Q1/Q2; reaction-service EXECUTE Q3-Q5;
-- maintenance-worker EXECUTE Q6/Q7. Функции по умолчанию invoker; production grants
-- и hardening SECURITY DEFINER при выборе этого режима задаются при реализации.
