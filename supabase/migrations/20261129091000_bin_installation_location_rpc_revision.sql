-- BinSense: installation labels only; never look up connected Citizens' addresses.
-- Prerequisite: 20261129090000_bin_installation_locations_REVISED.sql.

BEGIN;

-- Current route model has NO per-collector assignee field. Accordingly, the
-- collector route lookup is limited to the latest in-progress dispatch for
-- the Waste Collector role, NOT an individual collector assignment.
CREATE OR REPLACE FUNCTION public.get_collector_route_bin_addresses(p_bin_ids TEXT[])
RETURNS TABLE (bin_id TEXT, location_label TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
    IF auth.uid() IS NULL
       OR NOT public.has_any_role(ARRAY['waste collector']::TEXT[]) THEN
        RAISE EXCEPTION 'Only authenticated Waste Collectors may access route addresses.'
            USING ERRCODE = '42501';
    END IF;

    IF p_bin_ids IS NULL OR cardinality(p_bin_ids) = 0 THEN
        RETURN;
    END IF;
    IF cardinality(p_bin_ids) > 500 THEN
        RAISE EXCEPTION 'Too many route bins were requested.' USING ERRCODE = '22023';
    END IF;

    RETURN QUERY
    WITH current_route AS (
        SELECT dispatch.bin_ids
        FROM public.active_dispatch AS dispatch
        WHERE dispatch.status = 'In Progress'
        ORDER BY dispatch.dispatched_at DESC, dispatch.id DESC
        LIMIT 1
    )
    SELECT DISTINCT bin.id,
           COALESCE(NULLIF(btrim(bin.installation_location_label), ''),
                    'Installation location not specified')
    FROM public.bins AS bin
    INNER JOIN current_route AS route
        ON bin.id = ANY(route.bin_ids)
    WHERE bin.id = ANY(p_bin_ids);
END;
$$;

REVOKE ALL ON FUNCTION public.get_collector_route_bin_addresses(TEXT[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_collector_route_bin_addresses(TEXT[]) TO authenticated;

-- LGU Collection Routes: only full bins, preserving the previous lookup scope.
CREATE OR REPLACE FUNCTION public.get_lgu_collection_bin_addresses(p_bin_ids TEXT[])
RETURNS TABLE (bin_id TEXT, location_label TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
    IF auth.uid() IS NULL
       OR NOT public.has_any_role(ARRAY['lgu admin']::TEXT[]) THEN
        RAISE EXCEPTION 'Only authenticated LGU Administrators may access collection bin addresses.'
            USING ERRCODE = '42501';
    END IF;

    IF p_bin_ids IS NULL OR cardinality(p_bin_ids) = 0 THEN
        RETURN;
    END IF;
    IF cardinality(p_bin_ids) > 500 THEN
        RAISE EXCEPTION 'Too many collection bins were requested.' USING ERRCODE = '22023';
    END IF;

    RETURN QUERY
    SELECT bin.id,
           COALESCE(NULLIF(btrim(bin.installation_location_label), ''),
                    'Installation location not specified')
    FROM public.bins AS bin
    WHERE bin.id = ANY(p_bin_ids)
      AND lower(bin.status) = 'full';
END;
$$;

REVOKE ALL ON FUNCTION public.get_lgu_collection_bin_addresses(TEXT[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_lgu_collection_bin_addresses(TEXT[]) TO authenticated;

-- LGU collection logs may refer to formerly collected bins that are no longer full.
CREATE OR REPLACE FUNCTION public.get_lgu_collection_log_bin_addresses(p_bin_ids TEXT[])
RETURNS TABLE (bin_id TEXT, location_label TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
    IF auth.uid() IS NULL
       OR NOT public.has_any_role(ARRAY['lgu admin']::TEXT[]) THEN
        RAISE EXCEPTION 'Only authenticated LGU Administrators may access collection log addresses.'
            USING ERRCODE = '42501';
    END IF;

    IF p_bin_ids IS NULL OR cardinality(p_bin_ids) = 0 THEN
        RETURN;
    END IF;
    IF cardinality(p_bin_ids) > 500 THEN
        RAISE EXCEPTION 'Too many collection log bins were requested.' USING ERRCODE = '22023';
    END IF;

    RETURN QUERY
    SELECT bin.id,
           COALESCE(NULLIF(btrim(bin.installation_location_label), ''),
                    'Installation location not specified')
    FROM public.bins AS bin
    WHERE bin.id = ANY(p_bin_ids);
END;
$$;

REVOKE ALL ON FUNCTION public.get_lgu_collection_log_bin_addresses(TEXT[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_lgu_collection_log_bin_addresses(TEXT[]) TO authenticated;

-- Waste Collectors see addresses only for bins in their OWN report history.
-- This matches the existing public.reports ownership check by collector email.
CREATE OR REPLACE FUNCTION public.get_collector_report_bin_addresses(p_bin_ids TEXT[])
RETURNS TABLE (bin_id TEXT, location_label TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    caller_email TEXT;
BEGIN
    IF auth.uid() IS NULL
       OR NOT public.has_any_role(ARRAY['waste collector']::TEXT[]) THEN
        RAISE EXCEPTION 'Only authenticated Waste Collectors may access their report bin addresses.'
            USING ERRCODE = '42501';
    END IF;

    IF p_bin_ids IS NULL OR cardinality(p_bin_ids) = 0 THEN
        RETURN;
    END IF;
    IF cardinality(p_bin_ids) > 500 THEN
        RAISE EXCEPTION 'Too many report bins were requested.' USING ERRCODE = '22023';
    END IF;

    -- Use the authenticated JWT email, matching the existing reports RLS policy.
    -- Never accept a collector email as an RPC argument.
    caller_email := lower(btrim(coalesce(auth.jwt() ->> 'email', '')));

    IF caller_email IS NULL OR caller_email = '' THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT DISTINCT bin.id,
           COALESCE(NULLIF(btrim(bin.installation_location_label), ''),
                    'Installation location not specified')
    FROM public.bins AS bin
    WHERE bin.id = ANY(p_bin_ids)
      AND EXISTS (
          SELECT 1
          FROM public.reports AS r
          WHERE r.bin_id = bin.id
            AND lower(btrim(coalesce(r.collector, ''))) = caller_email
      );
END;
$$;

REVOKE ALL ON FUNCTION public.get_collector_report_bin_addresses(TEXT[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_collector_report_bin_addresses(TEXT[]) TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
