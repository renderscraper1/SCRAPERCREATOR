-- Minimal disposable schema for the narrowly scoped URL-fallback name repair.
DROP TABLE IF EXISTS public.product_extractions CASCADE;

CREATE TABLE public.product_extractions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  url text NOT NULL UNIQUE,
  domain text,
  name text,
  brand text,
  category text,
  subcategory text,
  ean text,
  ean_verified boolean,
  price numeric,
  status text,
  confidence numeric,
  evidence jsonb NOT NULL DEFAULT '{}'::jsonb,
  fetched_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
