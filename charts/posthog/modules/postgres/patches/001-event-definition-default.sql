-- The fresh upstream squash omits migration 1013's database default.
-- Rust writers omit this column, so a Django-only default is insufficient.
BEGIN;
SET LOCAL lock_timeout = '30s';
SET LOCAL statement_timeout = '60s';

DO $repair$
DECLARE
    column_not_null boolean;
    column_type oid;
    default_expression text;
    step integer;
BEGIN
    -- Probe without ACCESS EXCLUSIVE first so future no-op upgrades never block table traffic;
    -- only lock and re-verify before altering when the default is missing.
    FOR step IN 0..1 LOOP
        IF step = 1 THEN
            LOCK TABLE public.posthog_eventdefinition IN ACCESS EXCLUSIVE MODE;
        END IF;

        SELECT a.attnotnull, a.atttypid, pg_catalog.pg_get_expr(d.adbin, d.adrelid)
          INTO column_not_null, column_type, default_expression
          FROM pg_catalog.pg_attribute AS a
          LEFT JOIN pg_catalog.pg_attrdef AS d
            ON d.adrelid = a.attrelid AND d.adnum = a.attnum
         WHERE a.attrelid = 'public.posthog_eventdefinition'::regclass
           AND a.attname = 'enforcement_mode'
           AND a.attnum > 0
           AND NOT a.attisdropped;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Expected posthog_eventdefinition.enforcement_mode after migrations';
        END IF;
        IF NOT column_not_null OR column_type NOT IN ('pg_catalog.varchar'::regtype, 'pg_catalog.text'::regtype) THEN
            RAISE EXCEPTION 'Expected a NOT NULL text enforcement_mode column; refusing schema repair';
        END IF;

        IF default_expression IS NOT NULL THEN
            RAISE NOTICE 'Preserved the existing event-definition database default';
            RETURN;
        END IF;
    END LOOP;

    ALTER TABLE public.posthog_eventdefinition
        ALTER COLUMN enforcement_mode SET DEFAULT 'allow';
    RAISE NOTICE 'Restored the event-definition database default';
END;
$repair$;

COMMIT;
