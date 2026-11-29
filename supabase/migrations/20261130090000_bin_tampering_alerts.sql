BEGIN;

CREATE TABLE IF NOT EXISTS public.device_alerts (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    bin_id TEXT REFERENCES public.bins(id) ON DELETE SET NULL,
    bin_id_snapshot TEXT NOT NULL,
    alert_type TEXT NOT NULL DEFAULT 'suspected_tampering'
        CHECK (alert_type IN ('suspected_tampering')),
    severity TEXT NOT NULL DEFAULT 'Medium',
    message TEXT NOT NULL,
    prev_level SMALLINT NOT NULL,
    curr_level SMALLINT NOT NULL,
    prev_reading_at TIMESTAMPTZ NOT NULL,
    curr_reading_at TIMESTAMPTZ NOT NULL,
    status TEXT NOT NULL DEFAULT 'Pending'
        CHECK (status IN ('Pending', 'In Progress', 'Resolved')),
    detected_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS device_alerts_bin_type_detected_idx
    ON public.device_alerts (bin_id, alert_type, detected_at DESC);

ALTER TABLE public.device_alerts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.device_alerts FROM anon, authenticated;
GRANT SELECT ON TABLE public.device_alerts TO authenticated;
GRANT UPDATE (status) ON TABLE public.device_alerts TO authenticated;

DROP POLICY IF EXISTS "Administrators read device alerts" ON public.device_alerts;
DROP POLICY IF EXISTS "LGU administrators update device alert status" ON public.device_alerts;

CREATE POLICY "Administrators read device alerts" ON public.device_alerts
    FOR SELECT TO authenticated
    USING (public.has_any_role(ARRAY['lgu admin', 'system administrator']));

CREATE POLICY "LGU administrators update device alert status" ON public.device_alerts
    FOR UPDATE TO authenticated
    USING (public.has_any_role(ARRAY['lgu admin']))
    WITH CHECK (public.has_any_role(ARRAY['lgu admin']));

ALTER TABLE public.lgu_admin_notifications
    ADD COLUMN IF NOT EXISTS device_alert_id BIGINT
    REFERENCES public.device_alerts(id) ON DELETE CASCADE;

ALTER TABLE public.lgu_admin_notifications
    DROP CONSTRAINT IF EXISTS lgu_admin_notifications_single_report_check;
ALTER TABLE public.lgu_admin_notifications
    ADD CONSTRAINT lgu_admin_notifications_single_report_check
    CHECK (
        (report_id IS NOT NULL)::int
        + (incident_report_id IS NOT NULL)::int
        + (device_alert_id IS NOT NULL)::int = 1
    );

CREATE UNIQUE INDEX IF NOT EXISTS lgu_admin_notifications_device_alert_id_idx
    ON public.lgu_admin_notifications (device_alert_id)
    WHERE device_alert_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.sync_lgu_device_alert_notification_status()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        UPDATE public.lgu_admin_notifications
        SET incident_status = NEW.status
        WHERE device_alert_id = NEW.id;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS device_alert_notification_status_sync ON public.device_alerts;
CREATE TRIGGER device_alert_notification_status_sync
    AFTER UPDATE OF status ON public.device_alerts
    FOR EACH ROW EXECUTE FUNCTION public.sync_lgu_device_alert_notification_status();

CREATE OR REPLACE FUNCTION public.detect_bin_tampering()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    c_min_drop CONSTANT INTEGER := 30;              -- percentage points
    c_collection_grace CONSTANT INTERVAL := INTERVAL '2 hours';
    c_cooldown CONSTANT INTERVAL := INTERVAL '3 hours';
    c_timezone CONSTANT TEXT := 'Asia/Manila';

    v_prev RECORD;
    v_barangay TEXT;
    v_alert_id BIGINT;
    v_message TEXT;
BEGIN
    IF NEW.bin_id IS NULL THEN
        RETURN NEW;
    END IF;

    SELECT reading.fill_level, reading.recorded_at
    INTO v_prev
    FROM public.bin_sensor_readings AS reading
    WHERE reading.bin_id = NEW.bin_id
      AND reading.id < NEW.id
    ORDER BY reading.recorded_at DESC, reading.id DESC
    LIMIT 1;

    IF NOT FOUND OR (v_prev.fill_level - NEW.fill_level) < c_min_drop THEN
        RETURN NEW;
    END IF;

    -- Collection logged around this drop: expected, not tampering.
    IF EXISTS (
        SELECT 1
        FROM public.collection_logs AS log
        WHERE log.bin_id = NEW.bin_id
          AND log.collected_at BETWEEN v_prev.recorded_at - c_collection_grace
                                   AND NEW.recorded_at + c_collection_grace
    ) THEN
        RETURN NEW;
    END IF;

    SELECT bin.barangay INTO v_barangay FROM public.bins AS bin WHERE bin.id = NEW.bin_id;

    -- Collection scheduled for this barangay around this time: expected.
    IF EXISTS (
        SELECT 1
        FROM public.notifications AS schedule
        WHERE schedule.type = 'collection'
          AND schedule.date IS NOT NULL
          AND schedule.time IS NOT NULL
          AND schedule.collection_status IN ('Scheduled', 'Done')
          AND (schedule.barangay = v_barangay OR schedule.barangay = 'Global')
          AND ((schedule.date + schedule.time) AT TIME ZONE c_timezone)
              BETWEEN v_prev.recorded_at - c_collection_grace
                  AND NEW.recorded_at + c_collection_grace
    ) THEN
        RETURN NEW;
    END IF;

    -- Cooldown
    IF EXISTS (
        SELECT 1
        FROM public.device_alerts AS alert
        WHERE alert.bin_id = NEW.bin_id
          AND alert.alert_type = 'suspected_tampering'
          AND alert.detected_at > NOW() - c_cooldown
    ) THEN
        RETURN NEW;
    END IF;

    v_message := format(
        'Level dropped from %s%% to %s%% with no collection logged or scheduled, or the bin was emptied outside collection hours',
        v_prev.fill_level, NEW.fill_level
    );

    INSERT INTO public.device_alerts (
        bin_id, bin_id_snapshot, alert_type, severity, message,
        prev_level, curr_level, prev_reading_at, curr_reading_at
    )
    VALUES (
        NEW.bin_id, NEW.bin_id, 'suspected_tampering', 'Medium', v_message,
        v_prev.fill_level, NEW.fill_level, v_prev.recorded_at, NEW.recorded_at
    )
    RETURNING id INTO v_alert_id;

    -- LGU admin: notification
    INSERT INTO public.lgu_admin_notifications (
        device_alert_id, title, message, submitter_name, bin_id, location, incident_status, created_at
    )
    VALUES (
        v_alert_id,
        'Suspected tampering',
        format(
            '%s · Bin %s%s',
            v_message,
            NEW.bin_id,
            CASE WHEN v_barangay IS NOT NULL THEN ' · ' || v_barangay ELSE '' END
        ),
        'BinSense sensor',
        NEW.bin_id,
        v_barangay,
        'Pending',
        NEW.recorded_at
    )
    ON CONFLICT DO NOTHING;

    -- System administrator: system log record only
    INSERT INTO public.system_logs (email, role, action, message, category, timestamp)
    VALUES (
        'system@binsense',
        'system',
        'suspected_tampering',
        format('Bin %s%s: %s', NEW.bin_id,
               CASE WHEN v_barangay IS NOT NULL THEN ' (' || v_barangay || ')' ELSE '' END,
               v_message),
        'alert',
        NEW.recorded_at
    );

    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'Tampering detection failed for reading %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.detect_bin_tampering() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS bin_tampering_detection ON public.bin_sensor_readings;
CREATE TRIGGER bin_tampering_detection
    AFTER INSERT ON public.bin_sensor_readings
    FOR EACH ROW EXECUTE FUNCTION public.detect_bin_tampering();

COMMIT;