-- Restrict the coordinator decision RPC to authenticated sessions.
-- The owner-context switch is required because the grant was issued by agent_gateway_owner.
-- Bridge-only: this does not modify scraper production.
BEGIN;
SET LOCAL ROLE agent_gateway_owner;

REVOKE EXECUTE ON FUNCTION public.agent_review_submitted_task(text, uuid, text, text, uuid)
  FROM service_role;

DO $acl$
BEGIN
  IF has_function_privilege(
       'service_role',
       'public.agent_review_submitted_task(text, uuid, text, text, uuid)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'service_role must not have EXECUTE on agent_review_submitted_task';
  END IF;
  IF NOT has_function_privilege(
       'authenticated',
       'public.agent_review_submitted_task(text, uuid, text, text, uuid)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'authenticated must retain EXECUTE on agent_review_submitted_task';
  END IF;
  IF has_function_privilege(
       'anon',
       'public.agent_review_submitted_task(text, uuid, text, text, uuid)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'anon must not have EXECUTE on agent_review_submitted_task';
  END IF;
END;
$acl$;

COMMIT;
