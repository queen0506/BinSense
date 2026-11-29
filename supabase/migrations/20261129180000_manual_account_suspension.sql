BEGIN;

ALTER TABLE binsense_private.account_activity
    ADD COLUMN IF NOT EXISTS suspension_reason text;

CREATE OR REPLACE FUNCTION binsense_private.clear_inactivity_suspension_reason()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
    UPDATE binsense_private.account_activity
    SET suspended_for_inactivity = false, suspension_reason = NULL
    WHERE user_id = NEW.id AND (suspended_for_inactivity OR suspension_reason IS NOT NULL);
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.binsense_suspend_account(
    p_user_id uuid, p_reason text, p_explanation text
)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
    target_role text;
    disabled boolean;
    reason_label text;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_system_administrator() OR NOT public.binsense_account_allowed()
        OR p_user_id IS NULL OR p_user_id = auth.uid() THEN
        RAISE EXCEPTION 'This account action is not permitted.' USING ERRCODE = '42501';
    END IF;

    reason_label := CASE p_reason
        WHEN 'inactivity' THEN 'Six months without signing in'
        WHEN 'security' THEN 'Account security concern'
        WHEN 'misuse' THEN 'Misuse of BinSense'
        WHEN 'requested' THEN 'Requested by the account holder'
        WHEN 'other' THEN nullif(btrim(p_explanation), '')
    END;
    IF reason_label IS NULL OR length(reason_label) > 300 THEN
        RAISE EXCEPTION 'Choose a reason. For Other, enter an explanation of up to 300 characters.';
    END IF;

    IF p_reason = 'inactivity' THEN
        -- Existing RPC rechecks eligibility under lock and records the audit entry.
        PERFORM public.binsense_set_inactivity_suspension(p_user_id, true);
        RETURN;
    END IF;

    PERFORM 1 FROM auth.users WHERE id = p_user_id FOR UPDATE;
    SELECT profile.role, profile.is_disabled INTO target_role, disabled
    FROM public.users AS profile
    WHERE profile.id = p_user_id
    FOR UPDATE;

    IF NOT FOUND OR target_role NOT IN ('citizen', 'waste collector', 'lgu admin') THEN
        RAISE EXCEPTION 'Only Citizen, Waste Collector and LGU Admin accounts are eligible.';
    END IF;
    IF disabled IS TRUE THEN
        RAISE EXCEPTION 'This account is already suspended. Refresh User Management and try again.';
    END IF;

    UPDATE public.users SET is_disabled = true WHERE id = p_user_id;
    INSERT INTO binsense_private.account_activity (user_id, welcome_pending, suspension_reason)
    VALUES (p_user_id, false, reason_label)
    ON CONFLICT (user_id) DO UPDATE SET
        welcome_pending = false,
        suspension_reason = EXCLUDED.suspension_reason;

    INSERT INTO public.system_logs (email, role, category, action, message)
    SELECT admin.email, admin.role, 'audit', 'Account suspended',
           'User ID: ' || p_user_id::text || ' | Reason: ' ||
           CASE WHEN p_reason = 'other' THEN 'Other' ELSE reason_label END
    FROM public.users AS admin WHERE admin.id = auth.uid();
END;
$$;

-- Keep the zero-argument RPC usable by existing clients. The same Data API
-- path is already available to suspended users for their own login status.
CREATE OR REPLACE FUNCTION public.binsense_login_activity(p_include_reason boolean)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
    state text;
    reason text;
BEGIN
    state := public.binsense_login_activity();
    IF p_include_reason IS TRUE AND state = 'suspended' THEN
        SELECT suspension_reason INTO reason
        FROM binsense_private.account_activity WHERE user_id = auth.uid();
    END IF;
    RETURN jsonb_build_object('state', state, 'reason', reason);
END;
$$;

REVOKE ALL ON FUNCTION public.binsense_suspend_account(uuid, text, text),
    public.binsense_login_activity(boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.binsense_suspend_account(uuid, text, text),
    public.binsense_login_activity(boolean) TO authenticated;

NOTIFY pgrst, 'reload schema';

COMMIT;
