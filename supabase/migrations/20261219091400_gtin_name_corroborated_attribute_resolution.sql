-- The GTIN attribute views carry store-level brand candidates, name-match
-- corroboration counts, source domains, and provenance. Raw store attributes
-- stay unchanged; the final resolution is derived by the consensus view.
COMMENT ON VIEW public.global_product_attribute_consensus IS
  'Verified-GTIN brand/category candidates with multi-store and name-corroborated evidence; raw source attributes remain unchanged.';
