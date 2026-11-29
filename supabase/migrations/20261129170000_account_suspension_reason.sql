BEGIN;

ALTER TABLE binsense_private.account_activity
    ADD COLUMN IF NOT EXISTS suspended_for_inactivity boolean NOT NULL DEFAULT false;

-- Clear the reason when a separate access-management action changes account access.
-- The inactivity RPC records the reason after this trigger runs.
CREATE OR REPLACE FUNCTION binsense_private.clear_inactivity_suspension_reason()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
    UPDATE binsense_private.account_activity SET suspended_for_inactivity = false
    WHERE user_id = NEW.id AND suspended_for_inactivity;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS binsense_clear_inactivity_suspension_reason ON public.users;
CREATE TRIGGER binsense_clear_inactivity_suspension_reason
AFTER UPDATE OF is_disabled ON public.users
FOR EACH ROW WHEN (OLD.is_disabled IS DISTINCT FROM NEW.is_disabled)
EXECUTE FUNCTION binsense_private.clear_inactivity_suspension_reason();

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
        IF EXISTS (
            SELECT 1 FROM binsense_private.account_activity
            WHERE user_id = account_id AND suspended_for_inactivity
        ) THEN
            RETURN 'suspended_inactivity';
        END IF;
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
    INSERT INTO binsense_private.account_activity AS activity (user_id, reactivated_at, welcome_pending, suspended_for_inactivity)
    VALUES (p_user_id, CASE WHEN NOT p_suspend THEN now() END, false, p_suspend)
    ON CONFLICT (user_id) DO UPDATE SET
        reactivated_at = coalesce(EXCLUDED.reactivated_at, activity.reactivated_at),
        welcome_pending = false,
        suspended_for_inactivity = EXCLUDED.suspended_for_inactivity;

    INSERT INTO public.system_logs (email, role, category, action, message)
    SELECT admin.email, admin.role, 'audit',
           CASE WHEN p_suspend THEN 'Account suspended' ELSE 'Account reactivated' END,
           'User ID: ' || p_user_id::text
    FROM public.users AS admin WHERE admin.id = auth.uid();
END;
$$;

COMMIT;
