-- Category hints require credible evidence and are rejected when the
-- category label repeats a source product title or is a generic placeholder.
-- The final quality-filtered definition is in the next migration.
COMMENT ON VIEW public.global_product_attribute_consensus IS
  'Category hints exclude title-like labels and generic placeholders; unresolved categories remain suggestions/conflicts.';
