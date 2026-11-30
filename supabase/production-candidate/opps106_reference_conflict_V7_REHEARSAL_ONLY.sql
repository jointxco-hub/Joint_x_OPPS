-- OPPS106 V7 CONFLICT REGISTER
-- REHEARSAL ONLY - NOT A DEPLOYABLE MIGRATION
-- Production release status: NO-GO
-- Contains schema and function definitions only.
-- Requires security review before promotion.

--
-- PostgreSQL database dump
--

\restrict x7etwgIVwai5SYrfxUHcGmiZHFEsmRiZb25zUfild1i8zxohHTUNjADSvgQmRO5

-- Dumped from database version 17.11
-- Dumped by pg_dump version 17.11

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: payment_reference_conflicts; Type: TABLE; Schema: commerce; Owner: supabase_admin
--

CREATE TABLE commerce.payment_reference_conflicts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    service_order_id uuid NOT NULL,
    accepted_receipt_id uuid,
    provider text DEFAULT 'payfast'::text NOT NULL,
    conflicting_payment_id text NOT NULL,
    reported_amount numeric(12,2) NOT NULL,
    verification_status text DEFAULT 'unverified'::text NOT NULL,
    review_status text DEFAULT 'needs_review'::text NOT NULL,
    occurrence_count integer DEFAULT 1 NOT NULL,
    first_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    last_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT payment_reference_conflicts_check CHECK ((last_seen_at >= first_seen_at)),
    CONSTRAINT payment_reference_conflicts_conflicting_payment_id_check CHECK ((((length(conflicting_payment_id) >= 1) AND (length(conflicting_payment_id) <= 128)) AND (conflicting_payment_id = btrim(conflicting_payment_id)))),
    CONSTRAINT payment_reference_conflicts_occurrence_count_check CHECK ((occurrence_count >= 1)),
    CONSTRAINT payment_reference_conflicts_provider_check CHECK ((provider = 'payfast'::text)),
    CONSTRAINT payment_reference_conflicts_reported_amount_check CHECK ((reported_amount > (0)::numeric)),
    CONSTRAINT payment_reference_conflicts_review_status_check CHECK ((review_status = ANY (ARRAY['needs_review'::text, 'under_investigation'::text, 'resolved'::text]))),
    CONSTRAINT payment_reference_conflicts_verification_status_check CHECK ((verification_status = ANY (ARRAY['unverified'::text, 'verified'::text])))
);


ALTER TABLE commerce.payment_reference_conflicts OWNER TO supabase_admin;

--
-- Name: payment_reference_conflicts payment_reference_conflicts_pkey; Type: CONSTRAINT; Schema: commerce; Owner: supabase_admin
--

ALTER TABLE ONLY commerce.payment_reference_conflicts
    ADD CONSTRAINT payment_reference_conflicts_pkey PRIMARY KEY (id);


--
-- Name: payment_reference_conflicts payment_reference_conflicts_unique; Type: CONSTRAINT; Schema: commerce; Owner: supabase_admin
--

ALTER TABLE ONLY commerce.payment_reference_conflicts
    ADD CONSTRAINT payment_reference_conflicts_unique UNIQUE (provider, conflicting_payment_id, service_order_id);


--
-- Name: payment_reference_conflicts_open; Type: INDEX; Schema: commerce; Owner: supabase_admin
--

CREATE INDEX payment_reference_conflicts_open ON commerce.payment_reference_conflicts USING btree (tenant_id, review_status, first_seen_at DESC);


--
-- Name: payment_reference_conflicts payment_reference_conflicts_accepted_receipt_id_fkey; Type: FK CONSTRAINT; Schema: commerce; Owner: supabase_admin
--

ALTER TABLE ONLY commerce.payment_reference_conflicts
    ADD CONSTRAINT payment_reference_conflicts_accepted_receipt_id_fkey FOREIGN KEY (accepted_receipt_id) REFERENCES commerce.service_order_payments(id);


--
-- Name: payment_reference_conflicts payment_reference_conflicts_service_order_id_fkey; Type: FK CONSTRAINT; Schema: commerce; Owner: supabase_admin
--

ALTER TABLE ONLY commerce.payment_reference_conflicts
    ADD CONSTRAINT payment_reference_conflicts_service_order_id_fkey FOREIGN KEY (service_order_id) REFERENCES commerce.service_orders(id);


--
-- Name: payment_reference_conflicts payment_reference_conflicts_tenant_id_fkey; Type: FK CONSTRAINT; Schema: commerce; Owner: supabase_admin
--

ALTER TABLE ONLY commerce.payment_reference_conflicts
    ADD CONSTRAINT payment_reference_conflicts_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.tenants(id);


--
-- Name: payment_reference_conflicts; Type: ROW SECURITY; Schema: commerce; Owner: supabase_admin
--

ALTER TABLE commerce.payment_reference_conflicts ENABLE ROW LEVEL SECURITY;

--
-- PostgreSQL database dump complete
--

\unrestrict x7etwgIVwai5SYrfxUHcGmiZHFEsmRiZb25zUfild1i8zxohHTUNjADSvgQmRO5


CREATE OR REPLACE FUNCTION commerce.qs_opps106_record_reference_conflict_rehearsal(p_order_id uuid, p_amount numeric, p_payment_id text)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
    v_order commerce.service_orders;
    v_receipt_id uuid;
    v_receipt_count integer;
BEGIN
    IF current_database()<>'opps106_concurrency_v7'
       OR current_user<>'supabase_admin'
       OR p_order_id IS NULL
       OR p_amount IS NULL
       OR p_amount<=0
       OR nullif(btrim(coalesce(p_payment_id,'')),'') IS NULL
       OR EXISTS (
         SELECT 1 FROM qr_payments.issuance_controls WHERE enabled
       )
       OR EXISTS (
         SELECT 1 FROM qr_payments.live_gateway_policy WHERE enabled
       )
    THEN
        RAISE EXCEPTION 'UNSAFE_CONFLICT_HELPER_CALL';
    END IF;

    SELECT *
    INTO v_order
    FROM commerce.service_orders
    WHERE id=p_order_id
    FOR UPDATE;

    IF v_order.id IS NULL
       OR v_order.payment_status<>'paid'
       OR round(p_amount,2) IS DISTINCT FROM
          round(v_order.total_amount,2)
    THEN
        RAISE EXCEPTION 'CONFLICT_ORDER_STATE_INVALID';
    END IF;

    -- Do not classify a known receipt as a new conflict.
    IF EXISTS (
        SELECT 1
        FROM commerce.service_order_payments
        WHERE provider='payfast'
          AND pf_payment_id=btrim(p_payment_id)
    )
    THEN
        RAISE EXCEPTION 'REFERENCE_IS_ALREADY_A_RECEIPT';
    END IF;

    -- This prototype is scoped to orders with exactly
    -- one previously completed PayFast receipt.
    SELECT count(*)
    INTO v_receipt_count
    FROM commerce.service_order_payments
    WHERE service_order_id=p_order_id
      AND provider='payfast'
      AND status='completed';

    IF v_receipt_count<>1 THEN
        RAISE EXCEPTION 'CANONICAL_PAYFAST_RECEIPT_UNCLEAR';
    END IF;

    SELECT id
    INTO v_receipt_id
    FROM commerce.service_order_payments
    WHERE service_order_id=p_order_id
      AND provider='payfast'
      AND status='completed';

    INSERT INTO commerce.payment_reference_conflicts(
        tenant_id,
        service_order_id,
        accepted_receipt_id,
        provider,
        conflicting_payment_id,
        reported_amount,
        verification_status,
        review_status
    )
    VALUES (
        v_order.tenant_id,
        v_order.id,
        v_receipt_id,
        'payfast',
        btrim(p_payment_id),
        round(p_amount,2),
        'unverified',
        'needs_review'
    )
    ON CONFLICT ON CONSTRAINT
        payment_reference_conflicts_unique
    DO UPDATE SET
        occurrence_count=
            commerce.payment_reference_conflicts.occurrence_count+1,
        last_seen_at=clock_timestamp()
    WHERE
        commerce.payment_reference_conflicts.tenant_id=
            EXCLUDED.tenant_id
        AND commerce.payment_reference_conflicts.accepted_receipt_id=
            EXCLUDED.accepted_receipt_id
        AND commerce.payment_reference_conflicts.reported_amount=
            EXCLUDED.reported_amount;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'CONFLICT_RECORD_IDENTITY_MISMATCH';
    END IF;
END
$function$

;