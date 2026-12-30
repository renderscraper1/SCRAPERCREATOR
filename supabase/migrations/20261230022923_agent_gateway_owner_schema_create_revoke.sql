-- Restore the least-privilege boundary after installing P2 gateway RPCs.
-- Gateway functions retain their existing ownership and execute grants; the owner
-- needs USAGE and table/RLS privileges, not CREATE on application schemas.

REVOKE CREATE ON SCHEMA private, public FROM agent_gateway_owner;

DO $least_privilege$
BEGIN
  IF has_schema_privilege('agent_gateway_owner','private','CREATE')
     OR has_schema_privilege('agent_gateway_owner','public','CREATE') THEN
    RAISE EXCEPTION 'agent_gateway_owner must not retain CREATE on private or public schemas';
  END IF;
  IF NOT has_schema_privilege('agent_gateway_owner','private','USAGE')
     OR NOT has_schema_privilege('agent_gateway_owner','public','USAGE') THEN
    RAISE EXCEPTION 'agent_gateway_owner must retain schema USAGE after CREATE revocation';
  END IF;
END;
$least_privilege$;
