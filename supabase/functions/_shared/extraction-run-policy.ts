export type ExtractionRunOrigin = "page_extraction" | "url_fallback";

/**
 * URL fallback is persisted inside the same failed queue attempt. The worker's
 * error handler writes the canonical failed run row, so fallback persistence
 * must not create an additional partial run row for the same attempt.
 */
export function shouldWriteExtractionRun(origin: ExtractionRunOrigin): boolean {
  return origin === "page_extraction";
}
