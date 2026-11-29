BEGIN;

CREATE SCHEMA IF NOT EXISTS binsense_private;
REVOKE ALL ON SCHEMA binsense_private FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS binsense_private.account_activity (
    user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    reactivated_at timestamptz,
    welcome_pending boolean NOT NULL DEFAULT false
);

ALTER TABLE binsense_private.account_activity ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION binsense_private.record_returning_sign_in()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
    baseline timestamptz;
BEGIN
    IF NEW.last_sign_in_at IS NULL OR NOT EXISTS (
        SELECT 1 FROM public.users AS profile
        WHERE profile.id = NEW.id
          AND profile.role IN ('citizen', 'waste collector', 'lgu admin')
          AND NOT coalesce(profile.is_disabled, false)
    ) THEN
        RETURN NEW;
    END IF;

    SELECT greatest(
        coalesce(OLD.last_sign_in_at, OLD.created_at),
        (SELECT reactivated_at FROM binsense_private.account_activity WHERE user_id = NEW.id)
    ) INTO baseline;

    IF NEW.last_sign_in_at >= baseline + interval '720 hours' THEN
        INSERT INTO binsense_private.account_activity (user_id, welcome_pending)
        VALUES (NEW.id, true)
        ON CONFLICT (user_id) DO UPDATE SET welcome_pending = true;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS binsense_returning_sign_in ON auth.users;
CREATE TRIGGER binsense_returning_sign_in
AFTER UPDATE OF last_sign_in_at ON auth.users
FOR EACH ROW WHEN (OLD.last_sign_in_at IS DISTINCT FROM NEW.last_sign_in_at)
EXECUTE FUNCTION binsense_private.record_returning_sign_in();

CREATE OR REPLACE FUNCTION public.binsense_account_allowed()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
    SELECT NOT EXISTS (
        SELECT 1 FROM public.users AS profile
        WHERE profile.id = auth.uid() AND profile.is_disabled IS TRUE
    );
$$;

CREATE OR REPLACE FUNCTION public.binsense_login_activity()
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
    account_id uuid := auth.uid();
BEGIN
    IF account_id IS NULL THEN
        RAISE EXCEPTION 'Sign in first.' USING ERRCODE = '42501';
    END IF;
    IF NOT public.binsense_account_allowed() THEN
        RETURN 'suspended';
    END IF;

    UPDATE binsense_private.account_activity SET welcome_pending = false
    WHERE user_id = account_id AND welcome_pending
      AND EXISTS (
          SELECT 1 FROM public.users WHERE id = account_id
          AND role IN ('citizen', 'waste collector', 'lgu admin')
      );
    IF FOUND THEN RETURN 'welcome_back'; END IF;
    RETURN 'active';
END;
$$;

CREATE OR REPLACE FUNCTION binsense_private.inactivity_status(
    p_role text, p_disabled boolean, p_baseline timestamptz
)
RETURNS text
LANGUAGE sql STABLE SET search_path = ''
AS $$
    SELECT CASE
        WHEN p_disabled IS TRUE THEN 'suspended'
        WHEN p_role NOT IN ('citizen', 'waste collector', 'lgu admin') THEN 'active'
        WHEN now() >= (((p_baseline AT TIME ZONE 'Asia/Manila') + interval '6 months') AT TIME ZONE 'Asia/Manila')
            THEN 'up_for_suspension'
        WHEN now() >= p_baseline + interval '720 hours' THEN 'inactive'
        ELSE 'active'
    END;
$$;

CREATE OR REPLACE FUNCTION public.binsense_user_activity(p_role text)
RETURNS TABLE (user_id uuid, status text, last_sign_in_at timestamptz, inactivity_since timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
    IF NOT public.is_system_administrator() OR NOT public.binsense_account_allowed() THEN
        RAISE EXCEPTION 'System Administrator access required.' USING ERRCODE = '42501';
    END IF;

    RETURN QUERY
    SELECT profile.id, binsense_private.inactivity_status(profile.role, profile.is_disabled, activity.baseline),
           account.last_sign_in_at, activity.baseline
    FROM public.users AS profile
    JOIN auth.users AS account ON account.id = profile.id
    LEFT JOIN binsense_private.account_activity AS saved ON saved.user_id = account.id
    CROSS JOIN LATERAL (
        SELECT greatest(coalesce(account.last_sign_in_at, account.created_at), saved.reactivated_at) AS baseline
    ) AS activity
    WHERE lower(profile.role) = lower(p_role);
END;
$$;

CREATE OR REPLACE FUNCTION public.binsense_set_inactivity_suspension(p_user_id uuid, p_suspend boolean)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
    target_role text;
    disabled boolean;
    baseline timestamptz;
    previous_status text;
BEGIN
    IF NOT public.is_system_administrator() OR NOT public.binsense_account_allowed()
        OR p_user_id IS NULL OR p_suspend IS NULL OR p_user_id = auth.uid() THEN
        RAISE EXCEPTION 'This account action is not permitted.' USING ERRCODE = '42501';
    END IF;

    -- Serialize the review with any sign-in that updates this account.
    PERFORM 1 FROM auth.users WHERE id = p_user_id FOR UPDATE;
    SELECT profile.role, profile.is_disabled,
           greatest(coalesce(account.last_sign_in_at, account.created_at), saved.reactivated_at)
    INTO target_role, disabled, baseline
    FROM public.users AS profile
    JOIN auth.users AS account ON account.id = profile.id
    LEFT JOIN binsense_private.account_activity AS saved ON saved.user_id = account.id
    WHERE profile.id = p_user_id
    FOR UPDATE OF profile;

    IF NOT FOUND OR target_role NOT IN ('citizen', 'waste collector', 'lgu admin') THEN
        RAISE EXCEPTION 'Only Citizen, Waste Collector and LGU Admin accounts are eligible.';
    END IF;

    previous_status := binsense_private.inactivity_status(target_role, disabled, baseline);
    IF (p_suspend AND previous_status <> 'up_for_suspension')
        OR (NOT p_suspend AND previous_status <> 'suspended') THEN
        RAISE EXCEPTION 'This account status has changed. Refresh User Management and try again.';
    END IF;

    UPDATE public.users SET is_disabled = p_suspend WHERE id = p_user_id;
    INSERT INTO binsense_private.account_activity AS activity (user_id, reactivated_at, welcome_pending)
    VALUES (p_user_id, CASE WHEN NOT p_suspend THEN now() END, false)
    ON CONFLICT (user_id) DO UPDATE SET
        reactivated_at = coalesce(EXCLUDED.reactivated_at, activity.reactivated_at),
        welcome_pending = false;

    INSERT INTO public.system_logs (email, role, category, action, message)
    SELECT admin.email, admin.role, 'audit',
           CASE WHEN p_suspend THEN 'Account suspended' ELSE 'Account reactivated' END,
           'User ID: ' || p_user_id::text
    FROM public.users AS admin WHERE admin.id = auth.uid();
END;
$$;

CREATE OR REPLACE FUNCTION binsense_private.guard_account_disabled()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
    IF NEW.is_disabled IS DISTINCT FROM OLD.is_disabled
        AND auth.uid() IS NOT NULL AND NOT public.is_system_administrator() THEN
        RAISE EXCEPTION 'Only a System Administrator may change account access.' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS binsense_guard_account_disabled ON public.users;
CREATE TRIGGER binsense_guard_account_disabled BEFORE UPDATE OF is_disabled ON public.users
FOR EACH ROW EXECUTE FUNCTION binsense_private.guard_account_disabled();

-- Data API authorization also covers RPCs that run with elevated privileges.
CREATE OR REPLACE FUNCTION public.binsense_check_account_request()
RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
    IF auth.uid() IS NOT NULL AND NOT public.binsense_account_allowed()
        AND NOT coalesce(
            current_setting('request.path', true) IN ('/rpc/binsense_login_activity', '/rest/v1/rpc/binsense_login_activity')
            AND current_setting('request.method', true) = 'POST', false
        ) THEN
        RAISE EXCEPTION 'Your account is suspended. Contact the BinSense System Administrator.'
            USING ERRCODE = '42501';
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.binsense_account_allowed(), public.binsense_login_activity(),
    public.binsense_user_activity(text), public.binsense_set_inactivity_suspension(uuid, boolean)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.binsense_account_allowed(), public.binsense_login_activity(),
    public.binsense_user_activity(text), public.binsense_set_inactivity_suspension(uuid, boolean)
    TO authenticated;
REVOKE ALL ON FUNCTION public.binsense_check_account_request() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.binsense_check_account_request() TO anon, authenticated, service_role;

DO $$
DECLARE
    existing_hook text;
    relation record;
BEGIN
    FOR existing_hook IN
        SELECT split_part(setting, '=', 2)
        FROM pg_catalog.pg_db_role_setting AS configured
        CROSS JOIN LATERAL unnest(configured.setconfig) AS setting
        WHERE configured.setrole = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'authenticator')
          AND configured.setdatabase IN (0, (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()))
          AND setting LIKE 'pgrst.db_pre_request=%'
    LOOP
        IF existing_hook NOT IN ('', 'public.binsense_check_account_request') THEN
            RAISE EXCEPTION 'An existing Data API request hook must be composed with the BinSense account guard before applying this migration.';
        END IF;
    END LOOP;

    -- Existing RLS-enabled tables also enforce the block for Realtime reads.
    FOR relation IN SELECT tablename FROM pg_catalog.pg_tables
        WHERE schemaname = 'public' AND rowsecurity
    LOOP
        EXECUTE format('DROP POLICY IF EXISTS binsense_require_enabled_account ON public.%I', relation.tablename);
        EXECUTE format(
            'CREATE POLICY binsense_require_enabled_account ON public.%I AS RESTRICTIVE FOR ALL TO authenticated
             USING ((SELECT public.binsense_account_allowed()))
             WITH CHECK ((SELECT public.binsense_account_allowed()))', relation.tablename);
    END LOOP;
END;
$$;

ALTER ROLE authenticator SET pgrst.db_pre_request = 'public.binsense_check_account_request';
NOTIFY pgrst, 'reload config';
NOTIFY pgrst, 'reload schema';

COMMIT;
